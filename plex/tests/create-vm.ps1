# Run with Windows PowerShell 5.1. All disks, programs and registry entries are stand-ins.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$root = Join-Path ([IO.Path]::GetTempPath()) ("plex test " + [guid]::NewGuid())
$null = New-Item -ItemType Directory -Path $root
$scriptPath = (Resolve-Path "$PSScriptRoot\..\create-vm.ps1").Path
$ast = [Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$null)
$functions = $ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] }
foreach ($fn in $functions) {
    if ($fn.Name -in 'Get-MediaSize','Assert-Hardware','Get-LocalPath','ConvertTo-Base64') {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
}

function Check($Condition, $Message) {
    if (-not $Condition) { throw $Message }
}

function Expect-Error([scriptblock]$Action, [string]$Reason) {
    try { & $Action }
    catch {
        if ($_.Exception.Message -match $Reason) { return }
        throw
    }
    throw "Expected an error about $Reason"
}

function Get-Item($LiteralPath) {
    switch ($LiteralPath) {
        'HKLM:\SOFTWARE\VMware, Inc.\VMware Workstation' { return $registry.New }
        'HKLM:\SOFTWARE\WOW6432Node\VMware, Inc.\VMware Workstation' { return $registry.Old }
        default { Microsoft.PowerShell.Management\Get-Item -LiteralPath $LiteralPath }
    }
}

function Get-ItemPropertyValue($LiteralPath, $Name) {
    $key = Get-Item -LiteralPath $LiteralPath
    if ($key -and -not $key.Values.ContainsKey($Name)) { throw "Property $Name does not exist at path $LiteralPath" }
    if ($key) { $key.GetValue($Name) }
}

function Get-CimInstance($Name) {
    if ($Name -eq 'Win32_ComputerSystem') { return $computer }
    if ($Name -eq 'Win32_PhysicalMemory') { return $memory }
    if ($Name -eq 'Win32_Processor') { return $processor }
    throw $Name
}
function Get-Volume { return $volume }
function Get-Partition {
    [CmdletBinding()]
    param($DriveLetter)
    if ($DriveLetter -eq "$root\volume") {
        if ($ErrorActionPreference -ne 'Ignore') { throw "No MSFT_Partition objects found for $DriveLetter" }
        return
    }
    [pscustomobject]@{ DriveLetter = $DriveLetter }
}
function Get-Disk {
    process {
        if ($_.DriveLetter -eq "$root\backup") { return @{ BusType = 'USB' } }
        return @{ BusType = 'NVMe' }
    }
}
function Get-NetIPAddress { @{ IPAddress = '192.0.2.1'; PrefixLength = 24; InterfaceIndex = 1 } }
function Get-NetNeighbor {}
function Test-Connection { return $fake.Busy }
function Invoke-WebRequest($Url) { $fake.Probe = $Url; @{ Content = 'machineIdentifier="test"' } }
function Start-Sleep { if (-not $fake.Results.Count) { throw 'Unexpected wait' } }
function curl.exe { throw 'Unexpected interactive download' }

function Invoke-Program($Program, $Arguments) {
    $last = $Arguments[-1]
    switch (Split-Path $Program -Leaf) {
        'ssh-keygen.exe' {
            if ($last -eq "$root\other-key") { return 'ssh-ed25519 BBBB' }
            if ($Arguments[0] -eq '-y') { return 'ssh-ed25519 AAAA' }
            [IO.File]::WriteAllText($last, 'stand-in')
            [IO.File]::WriteAllText("$last.pub", 'ssh-ed25519 AAAA test')
        }
        'curl.exe' {
            if ($last.EndsWith('SHA256SUMS')) { return "$checksum *$imageName" }
            $fake.Downloads++
            [IO.File]::WriteAllText($Arguments[-2], 'image')
        }
        'vmware-vdiskmanager.exe' {
            $fake.Disks += $Arguments[0]
            if ($Arguments[0] -eq '-x' -and $fake.Fail -eq '-x') {
                [IO.File]::WriteAllText("$last-dfgshkgrw-tmp", 'partial')
                $null = [IO.Directory]::CreateDirectory("$last-dfgshkgrw-tmp.lck")
                throw 'Interrupted disk'
            }
            [IO.File]::WriteAllText($last, ($Arguments -join ' '))
            if ($fake.Fail -eq $Arguments[0]) { throw 'Interrupted disk' }
        }
        'vmrun.exe' {
            if ($Arguments[2] -eq 'list') {
                $fake.Lists++
                if ($fake.Fail -eq 'list') { throw 'Cannot list VMs' }
                # Emit the same bytes as vmrun, even in an OEM console.
                $bytes = [Text.Encoding]::UTF8.GetBytes("Total running VMs: 1`n$($fake.Running)`n")
                $data = [Convert]::ToBase64String($bytes)
                $code = "`$bytes = [Convert]::FromBase64String('$data'); [Console]::OpenStandardOutput().Write(`$bytes, 0, `$bytes.Length)"
                return Invoke-TestProgram 'powershell.exe' @('-NoProfile', '-NonInteractive', '-Command', $code)
            }
            Check ($Arguments[2] -eq 'start') 'Unexpected vmrun operation'
            $fake.Starts++
            $fake.Running = $Arguments[3]
        }
        'ssh.exe' {
            if ($last -eq 'sudo systemd-run --collect --unit plex-setup-again /var/lib/cloud/scripts/per-boot/plex-setup') {
                $fake.Retries++
                if ($fake.Fail -eq 'lost reply') { throw 'ssh.exe failed with code 255: Connection lost' }
                if ($fake.Fail -eq 'service') { throw 'ssh.exe failed with code 1: Cannot start unit' }
                return 'Running as unit: plex-setup-again.service'
            }
            Check ($last.Contains('ActiveState --value cloud-final.service') -and
                $last.Contains('date +%s.%N') -and
                $last.Contains('stat -c %.9Y /var/lib/plex-setup-result') -and $last.EndsWith('cat /var/lib/plex-setup-result')) 'Missing setup times'
            $fake.Waits++
            if (-not $fake.Results.Count) { return "active`n130.500000000`n80.000000000`nok" }
            $asked = $fake.Asked
            $fake.Asked += 5
            $reply = $fake.Results.Dequeue()
            if ($reply -eq 'disconnect') { throw 'ssh.exe failed with code 255: Connection lost' }
            $cloud = 'active'
            if ($reply -like 'activating *') { $cloud, $reply = $reply -split ' ', 2 }
            return "$cloud`n$asked.500000000`n$reply"
        }
        default { throw "Unexpected program $Program" }
    }
}

function Set-SetupResults([string[]]$Replies) {
    $fake.Asked = 130
    $fake.Results = [Collections.Queue]::new($Replies)
}

$computer = @{ HypervisorPresent = $true; TotalPhysicalMemory = 12GB - 229MB; NumberOfLogicalProcessors = 4 }
$memory = @([pscustomobject]@{ Capacity = 8GB }, [pscustomobject]@{ Capacity = 4GB })
$processor = @{ VirtualizationFirmwareEnabled = $false }
$volume = @{ UniqueId = 'one'; SizeRemaining = 300GB; Used = 0 }
$fake = @{ Downloads = 0; Disks = @(); Starts = 0; Waits = 0; Lists = 0; Running = ''; Busy = $false; Fail = '' }
$fake.Retries = 0
$fake.Results = [Collections.Queue]::new()
$oldEnv = $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:USERPROFILE
try {
    $env:ProgramFiles = "$root\64"
    ${env:ProgramFiles(x86)} = "$root\32"
    $env:ProgramData = $root
    $env:USERPROFILE = $root
    $null = [IO.Directory]::CreateDirectory("$root\VMware")
    [IO.File]::WriteAllText("$root\VMware\vmnetnat.conf", 'ip = 192.0.2.2')
    $registry = @{}
    foreach ($name in 'new','old') {
        $key = [pscustomobject]@{ Values = @{ InstallPath = "$root\$name" } }
        $key | Add-Member ScriptMethod GetValue { param($Name) $this.Values[$Name] }
        $registry[$name] = $key
    }
    . "$PSScriptRoot\..\workstation.ps1"
    Check ($workstationPage -like 'https://support.broadcom.com/*') 'Workstation download address'
    Check ($null -eq (Find-Workstation)) 'Found an absent installation'
    Expect-Error { & $scriptPath -SystemDirectory "$root\empty" -CheckOnly } 'Install VMware Workstation Pro for Windows from https://support.broadcom.com/'
    foreach ($dir in '32\VMware\VMware Workstation','64\VMware\VMware Workstation','old','new') {
        $null = [IO.Directory]::CreateDirectory("$root\$dir")
        [IO.File]::WriteAllText("$root\$dir\vmrun.exe", '')
        if ($dir -like '32\*') { Check ($null -eq (Find-Workstation)) 'Accepted vmrun alone' }
        if ($dir -eq 'new') { Check ((Find-Workstation) -eq "$root\old") 'Stale registry key' }
        [IO.File]::WriteAllText("$root\$dir\vmware-vdiskmanager.exe", '')
        Check ((Find-Workstation) -eq "$root\$dir") "Lookup order for $dir"
    }
    $registry.New.Values.Remove('InstallPath')
    Check ((Find-Workstation) -eq "$root\old") 'Licence key without InstallPath before a complete installation'
    $registry.New.Values.InstallPath = "$root\new"
    $registry.Old.Values.Remove('InstallPath')
    Check ((Find-Workstation) -eq "$root\new") 'Licence key without InstallPath after a complete installation'
    $testDrives = @(
        [pscustomobject]@{ Name = "$root\one"; AvailableFreeSpace = 200GB; IsReady = $true; DriveType = 'Fixed' }
        [pscustomobject]@{ Name = "$root\two"; AvailableFreeSpace = 300GB; IsReady = $true; DriveType = 'Fixed' }
        [pscustomobject]@{ Name = "$root\usb"; AvailableFreeSpace = 900GB; IsReady = $true; DriveType = 'Removable' }
        [pscustomobject]@{ Name = "$root\backup"; AvailableFreeSpace = 800GB; IsReady = $true; DriveType = 'Fixed' }
        [pscustomobject]@{ Name = "$root\volume"; AvailableFreeSpace = 950GB; IsReady = $true; DriveType = 'Fixed' }
    )
    $one = "$root\one\VirtualMachines\plex"
    $two = "$root\two\VirtualMachines\plex"
    $missing = 90..65 | ForEach-Object { "$([char]$_):\" } | Where-Object { -not (Test-Path $_) } | Select-Object -First 1
    Expect-Error { Get-LocalPath $missing } 'Drive .*does not exist'
    Check ((Get-MediaSize $volume $volume 100 0) -eq 150) 'Shared drive size'
    $other = @{ UniqueId = 'two'; SizeRemaining = 650GB; Used = 0 }
    Check ((Get-MediaSize $volume $other 100 0) -eq 550) 'Default cap'
    Check ((Get-MediaSize $volume $other 100 600) -eq 600) 'Explicit size changed'
    Expect-Error { Get-MediaSize $volume $volume 100 153 } '3 GB more'
    Expect-Error { Get-MediaSize $volume $volume 207 0 } '7 GB more.*lower -SystemGB.*6 GB'
    Expect-Error { Get-MediaSize $volume $other 260 0 } '10 GB more.*lower -SystemGB.*6 GB'
    Expect-Error { Get-MediaSize $volume $other 100 601 } '1 GB more.*-MediaGB.*-SystemGB.*6 GB'
    $partial = @{ UniqueId = 'one'; SizeRemaining = 199GB; Used = 1GB }
    Check ((Get-MediaSize $partial $partial 101 0) -eq 50) 'Counted a completed disk twice'
    Assert-Hardware 8192 4
    Expect-Error { Assert-Hardware 8193 4 } '12289 MB.*-MemoryMB'
    $memory = @($memory[0])
    $computer.TotalPhysicalMemory = 8GB - 229MB
    Assert-Hardware 4096 4
    Expect-Error { Assert-Hardware 8192 4 } '12288 MB.*-MemoryMB'
    $memory += [pscustomobject]@{ Capacity = 4GB }
    $computer.TotalPhysicalMemory = 12GB - 229MB
    $computer.HypervisorPresent = $false
    Expect-Error { Assert-Hardware 8192 4 } 'BIOS'
    $processor.VirtualizationFirmwareEnabled = $true
    Assert-Hardware 8192 4

    # Leave native execution out of the temporary copy so it calls the stand-in above.
    $native = ($functions | Where-Object Name -eq 'Invoke-Program').Extent
    . ([scriptblock]::Create($native.Text.Replace('function Invoke-Program', 'function Invoke-TestProgram')))
    $run = "$root\create-vm.ps1"
    $copy = $ast.Extent.Text.Remove($native.StartOffset, $native.Text.Length)
    $copy = $copy.Replace('[IO.DriveInfo]::GetDrives()', '$testDrives')
    Check ($copy.Contains('$testDrives') -and -not $copy.Contains('::GetDrives()')) 'Real drive lookup in test'
    [IO.File]::WriteAllText($run, $copy)
    Copy-Item -LiteralPath "$PSScriptRoot\..\user-data.yaml" -Destination $root
    Copy-Item -LiteralPath "$PSScriptRoot\..\workstation.ps1" -Destination $root
    $imageName = 'ubuntu-24.04-server-cloudimg-amd64.vmdk'
    [IO.File]::WriteAllText("$root\image", 'image')
    $checksum = (Get-FileHash -LiteralPath "$root\image").Hash.ToLowerInvariant()
    $params = @{ KeyPath = "$root\.ssh\homelab_plex"; PassThru = $true }
    Check ((& $run @params -CheckOnly).Vmx -eq "$two\plex.vmx") 'Largest fixed drive excluding a USB hard disk and an encrypted volume'
    & {
        $testDrives = @($testDrives[3])
        Expect-Error { & $run @params -CheckOnly } 'USB.*-SystemDirectory'
        Check ((& $run @params -CheckOnly -SystemDirectory "$root\backup").Vmx -eq "$root\backup\plex.vmx") 'Explicit USB folder'
    }
    $computer.NumberOfLogicalProcessors = 2
    Expect-Error { & $run @params -CheckOnly } '2 logical processors.*-Processors'
    $null = & $run @params -Processors 2 -CheckOnly
    $computer.NumberOfLogicalProcessors = 4
    $null = [IO.Directory]::CreateDirectory("$root\orphan\VirtualMachines\plex")
    [IO.File]::WriteAllText("$root\orphan\VirtualMachines\plex\media.vmdk", 'mine')
    $testDrives[0].Name = "$root\orphan"
    Expect-Error { & $run @params -CheckOnly } 'without a matching'
    $testDrives[0].Name = "$root\one"
    $shared = "$root\shared"
    $plan = @(& $run @params -MediaDirectory $shared -CheckOnly)
    Check ($plan.Count -eq 1 -and $plan[0].Vmx -eq "$shared\plex.vmx") 'Media folder alone'
    $messages = @(& $run -KeyPath $params.KeyPath -SystemDirectory $shared -CheckOnly 6>&1)
    Check ("$($messages[1])" -match '150 GB' -and "$($messages[-1])" -eq 'All checks passed. Nothing was created.') "CheckOnly output: $messages"
    Expect-Error { & $run @params -SystemDirectory $shared -MediaGB 151 } '1 GB more'
    Expect-Error { & $run @params -SystemDirectory $shared -MemoryMB 9000 } 'memory'
    Check ($fake.Downloads -eq 0) 'Downloaded before checking the PC'
    Check (-not (Test-Path $shared) -and -not (Test-Path $params.KeyPath)) 'CheckOnly wrote files'
    $result = @(& $run @params -SystemDirectory $shared -PrivateHost 15)
    Check ($result.Count -eq 1 -and $fake.Starts -eq 1 -and $fake.Waits -eq 1) 'PassThru output or first start'
    $vm = $result[0]
    Check ($vm.Vmx -eq "$shared\plex.vmx" -and $vm.Address -eq '192.0.2.15' -and $vm.User -eq 'plexadmin' -and
        $vm.Key -eq $params.KeyPath -and $vm.KnownHosts -eq "$shared\known_hosts" -and
        $vm.PlexUrl -eq 'http://192.0.2.15:32400/web') 'Connection details'
    $fake.Busy = $true
    $volume.SizeRemaining = 1GB
    $null = [IO.Directory]::CreateDirectory("$shared\system.vmdk.lck")
    [IO.File]::WriteAllText("$shared\vmware-0.log", 'test')
    [IO.File]::WriteAllText($vm.KnownHosts, 'test')
    Expect-Error { & $run @params -MediaDirectory $shared -MediaGB 100 } 'size differs'
    Expect-Error { & $run @params -SystemDirectory $shared -MemoryMB 4096 } '8192 MB.*-MemoryMB'
    Expect-Error { & $run @params -SystemDirectory $shared -Processors 2 -CheckOnly } '4 processors.*-Processors'
    $null = & $run @params -SystemDirectory $shared -MemoryMB 8192 -Processors 4 -CheckOnly
    Expect-Error { & $run @params -SystemDirectory $shared -PrivateHost 10 -CheckOnly } 'Check VMnet8'
    $again = & $run @params -MediaDirectory $shared
    Check ($again.Address -eq $vm.Address -and $fake.Starts -eq 1 -and $fake.Waits -eq 2) 'Running VM'
    $fake.Running = "$root\elsewhere\plex.vmx"
    Expect-Error { & $run @params -SystemDirectory $shared } 'already in use'
    $fake.Busy = $false
    $null = & $run @params -SystemDirectory $shared -CheckOnly
    Check ($fake.Starts -eq 1 -and $fake.Waits -eq 2) 'CheckOnly started a VM'
    # The previous boot's result is still on disk when SSH starts answering.
    $failure = 'failed: installing system packages (exit 100)'
    Set-SetupResults @("activating 95.000000000`n$failure", "activating 134.000000000`nrunning", "138.000000000`nok")
    $null = & $run @params -SystemDirectory $shared
    Check ($fake.Results.Count -eq 0 -and $fake.Retries -eq 0) 'Did not wait for the per-boot script'
    Check ($fake.Starts -eq 2 -and $fake.Disks.Count -eq 3 -and $fake.Downloads -eq 1) 'Stopped VM'
    $oldFailure = "130.100000000`n$failure"
    $newFailure = "130.900000000`n$failure"
    Set-SetupResults @($oldFailure, $oldFailure, 'disconnect', "140.000000000`nrunning", "150.000000000`nok")
    $null = & $run @params -SystemDirectory $shared
    Check ($fake.Results.Count -eq 0 -and $fake.Retries -eq 1 -and $fake.Starts -eq 2) 'Retry on a running VM'
    # While the PC sleeps, the VM's clock stands still, and then it jumps ahead.
    Set-SetupResults @("50.000000000`n$failure", "140.000000000`nrunning", "150.000000000`nok")
    $null = & $run @params -SystemDirectory $shared
    Check ($fake.Results.Count -eq 0 -and $fake.Retries -eq 2) 'Retry after the PC slept'
    $fake.Retries = 1
    Set-SetupResults @($oldFailure, $oldFailure, $newFailure)
    Expect-Error { & $run @params -SystemDirectory $shared } 'Setup inside the VM failed: installing system packages'
    Check ($fake.Results.Count -eq 0 -and $fake.Retries -eq 2) 'Same failure from a new attempt'
    Set-SetupResults @("130.000000000`nrunning", $newFailure)
    Expect-Error { & $run @params -SystemDirectory $shared } 'Setup inside the VM failed: installing system packages'
    Check ($fake.Retries -eq 2) 'Retried a failure after observing setup in progress'
    $fake.Running = ''
    Set-SetupResults @($oldFailure)
    Expect-Error { & $run @params -SystemDirectory $shared } 'Setup inside the VM failed: installing system packages'
    Check ($fake.Retries -eq 2 -and $fake.Starts -eq 3) 'Missed a fast failure on this boot'
    $fake.Fail = 'lost reply'
    Set-SetupResults @($oldFailure, $newFailure)
    Expect-Error { & $run @params -SystemDirectory $shared } 'Setup inside the VM failed: installing system packages'
    Check ($fake.Retries -eq 3) 'Repeated a retry after losing the SSH reply'
    $fake.Fail = 'service'
    Set-SetupResults @($oldFailure)
    Expect-Error { & $run @params -SystemDirectory $shared } 'Cannot start unit'
    $fake.Fail = ''
    [IO.File]::WriteAllText("$shared\plex.vmx.before-private-network", 'keep')
    [IO.File]::WriteAllText($vm.Vmx, [IO.File]::ReadAllText($vm.Vmx).Replace("$shared\media.vmdk", '.\media.vmdk'))
    $null = & $run @params -SystemDirectory $shared -CheckOnly
    Check ([IO.File]::ReadAllText("$shared\plex.vmx.before-private-network") -eq 'keep') 'Changed backup'
    $volume.SizeRemaining = 300GB
    $split = @{ SystemDirectory = $two; MediaDirectory = $one }
    $null = [IO.Directory]::CreateDirectory($split.SystemDirectory)
    $old = "$two\$imageName"
    Copy-Item -LiteralPath "$root\image" -Destination $old
    $testDrives[0].AvailableFreeSpace = 500GB
    Check ((& $run @params -CheckOnly).Vmx -eq "$two\plex.vmx") 'Previous download before free space'
    $fake.Fail = '-c'
    Expect-Error { & $run @params @split } 'Interrupted disk'
    $saved = Get-FileHash -LiteralPath "$two\system.vmdk"
    $fake.Fail = ''
    $messages = @(& $run @params @split 6>&1)
    $builds = @(Get-ChildItem -LiteralPath $one,$two -Directory -Filter '.plex-build-*')
    Check ($builds.Count -eq 2) 'Removed an unfinished build'
    foreach ($build in $builds) {
        Check (@($messages -match "can delete.*$([regex]::Escape($build.FullName))").Count -eq 1) 'Split build notice'
    }
    Check ($fake.Downloads -eq 1 -and (Get-FileHash -LiteralPath $old).Hash -eq $checksum) 'Previous image'
    Check ($fake.Disks.Count -eq 7 -and (Get-FileHash -LiteralPath $saved.Path).Hash -eq $saved.Hash) 'Rebuilt a completed disk'
    $messages = @(& $run -SystemDirectory $two -CheckOnly 6>&1)
    Check ("$($messages[1])" -eq "Media disk   $one\media.vmdk") 'Media path from VMX'
    Check ((& $run @params -MediaDirectory "$one\." -CheckOnly).Vmx -eq "$two\plex.vmx") 'Media folder only for split VM'
    Expect-Error { & $run @params -MediaDirectory "$root\wrong" -CheckOnly } '-MediaDirectory'
    Expect-Error { & $run @params -SystemDirectory $two -MediaDirectory $shared } '-MediaDirectory'
    Expect-Error { & $run @params -SystemDirectory $two -SystemGB 90 } 'size differs'

    # The older VM gained its private adapter after installation. Its metadata has no network or sizes.
    $vmx = "$two\plex.vmx"
    $config = [IO.File]::ReadAllText($vmx).Replace("$two\system.vmdk", 'system.vmdk')
    $header = "instance-id: plex-$([guid]::NewGuid())`nlocal-hostname: plex`n"
    $encoded = ConvertTo-Base64 $header
    $legacy = $config -replace 'guestinfo.metadata = "[^"]+"', "guestinfo.metadata = `"$encoded`""
    [IO.File]::WriteAllText($vmx, $legacy)
    [IO.File]::WriteAllText("$two\plex.vmx.before-private-network", 'backup')
    [IO.File]::WriteAllText("$one\my notes", 'keep')
    $null = [IO.Directory]::CreateDirectory("$two\unknown.lck")
    $fake.Busy = $true
    $volume.SizeRemaining = 1GB
    $starts, $waits, $lists = $fake.Starts, $fake.Waits, $fake.Lists
    $fake.Probe = ''
    & {
        function Get-ChildItem { throw 'Listed files beside an existing VM' }
        $messages = @(& $run -CheckOnly 6>&1)
        Check ("$($messages[0])" -eq "Existing VM  $vmx" -and "$($messages[1])" -eq "Media disk   $one\media.vmdk") 'Split VM discovery'
        Check ((& $run @params @split -CheckOnly).Address -eq '192.0.2.10') 'Original folders'
        Check ((& $run @params -PrivateHost 14 -CheckOnly).Address -eq '192.0.2.14') 'Legacy private host'
        Check ($fake.Lists -eq $lists -and $fake.Waits -eq $waits -and -not $fake.Probe) 'CheckOnly contacted the VM'
        $messages = @(& $run 6>&1)
        Check ("$($messages[-1])" -eq 'Plex is running at http://192.0.2.10:32400/web') 'Plex address'
    }
    Check ($fake.Starts -eq $starts -and $fake.Lists -eq $lists + 1 -and $fake.Waits -eq $waits + 1 -and
        $fake.Probe -eq 'http://192.0.2.10:32400/identity') 'Running legacy VM'
    Check ($fake.Disks.Count -eq 7 -and $fake.Downloads -eq 1 -and [IO.File]::ReadAllText($vmx) -ceq $legacy -and
        [IO.File]::ReadAllText("$one\my notes") -eq 'keep' -and
        [IO.File]::ReadAllText("$two\plex.vmx.before-private-network") -eq 'backup') 'Changed files on resume'
    $fake.Busy = $false
    $volume.SizeRemaining = 300GB

    # Treat only the original two-line metadata as legacy, never a damaged newer configuration.
    $badId = ConvertTo-Base64 ($header -replace '[a-f0-9-]{36}', ('-' * 36))
    [IO.File]::WriteAllText($vmx, $legacy.Replace($encoded, $badId))
    Expect-Error { & $run @params -CheckOnly } 'Cannot verify'
    [IO.File]::WriteAllText($vmx, $legacy.Replace($encoded, (ConvertTo-Base64 ($header + 'network:'))))
    Expect-Error { & $run @params -CheckOnly } 'Cannot verify'
    [IO.File]::WriteAllText($vmx, $legacy.Replace('ethernet1.connectionType = "nat"', 'ethernet1.connectionType = "bridged"'))
    Expect-Error { & $run @params -CheckOnly } 'Cannot verify'
    [IO.File]::WriteAllText($vmx, $legacy.Replace("$one\media.vmdk", "$one\my notes"))
    Expect-Error { & $run @params -CheckOnly } 'Cannot verify'
    [IO.File]::WriteAllText($vmx, $legacy.Replace("$one\media.vmdk", "$root\missing\media.vmdk"))
    Expect-Error { & $run @params -CheckOnly } 'Cannot verify'
    $cloud = ConvertTo-Base64 "#cloud-config`nusers:`n  - name: plexadmin`n    ssh_authorized_keys: [`"ssh-ed25519 AAAA`"]"
    [IO.File]::WriteAllText($vmx, ($legacy -replace 'guestinfo.userdata = "[^"]+"', "guestinfo.userdata = `"$cloud`""))
    Expect-Error { & $run @params -CheckOnly } 'Cannot verify'
    [IO.File]::WriteAllText($vmx, $legacy)
    Expect-Error { & $run @params -MediaDirectory $two -CheckOnly } '-MediaDirectory'
    Expect-Error { & $run -KeyPath "$root\missing" -CheckOnly } 'private key'
    [IO.File]::WriteAllText("$root\other-key", 'stand-in')
    Expect-Error { & $run -KeyPath "$root\other-key" -CheckOnly } 'Cannot verify'
    $testDrives[1].AvailableFreeSpace = 700GB
    [IO.File]::WriteAllText("$one\plex.vmx", 'displayName = "plex"')
    Expect-Error { & $run @params -CheckOnly } 'Cannot verify'

    $null = [IO.Directory]::CreateDirectory("$root\new")
    [IO.File]::WriteAllText("$root\new\plex.vmx.before-private-network", 'mine')
    Expect-Error { & $run @params -SystemDirectory "$root\new" } 'Unexpected file'
    Expect-Error { & $run @params -SystemDirectory "$root\empty" -MediaDirectory "$root\new" } 'Unexpected file'
    $stage = "$root\unfinished\VirtualMachines\plex\.plex-build-$([guid]::NewGuid().ToString('N'))"
    $null = [IO.Directory]::CreateDirectory($stage)
    $testDrives[0].Name = "$root\blank"
    $testDrives[1].Name = "$root\unfinished"
    $testDrives[1].AvailableFreeSpace = 300GB
    Check ((& $run @params -CheckOnly).Vmx -eq "$root\unfinished\VirtualMachines\plex\plex.vmx") 'Unfinished build'
    [IO.File]::WriteAllText("$stage\mine", 'keep')
    Expect-Error { & $run @params } 'Unexpected file'
    $null = [IO.Directory]::CreateDirectory("$root\foreign")
    [IO.File]::WriteAllText("$root\foreign\media.vmdk", 'mine')
    Expect-Error { & $run @params -MediaDirectory "$root\foreign" } 'without a matching'
    [IO.File]::WriteAllText("$root\foreign\plex.vmx", 'displayName = "plex"')
    Expect-Error { & $run @params -SystemDirectory "$root\foreign" } 'Cannot verify'
    Check ([IO.File]::ReadAllText("$root\foreign\media.vmdk") -eq 'mine') 'Touched an unrelated disk'
    $partialDir = "$root\partial"
    $null = [IO.Directory]::CreateDirectory($partialDir)
    [IO.File]::WriteAllText("$partialDir\$imageName", 'partial')
    $fake.Fail = '-r'
    Expect-Error { & $run @params -SystemDirectory $partialDir } 'Interrupted disk'
    $fake.Fail = ''
    $null = & $run @params -SystemDirectory $partialDir
    Check ($fake.Downloads -eq 2) 'Did not reuse the verified download'
    Check ([IO.File]::ReadAllText("$partialDir\$imageName") -eq 'partial') 'Overwrote a partial image'
    $testDrives[1].Name = "$root\changed"
    $changed = "$root\changed\VirtualMachines\plex"
    $fake.Fail = '-c'
    Expect-Error { & $run @params -SystemDirectory $changed -SystemGB 80 } 'Interrupted disk'
    Check ((& $run @params -CheckOnly).Vmx -eq "$changed\plex.vmx") 'Completed disk before free space'
    $messages = @(& $run -CheckOnly 6>&1)
    Check ("$($messages[0])" -match '80 GB') 'Lost completed disk size'
    Expect-Error { & $run @params -SystemGB 90 } 'size differs'
    $disk = "$changed\system.vmdk"
    [IO.File]::WriteAllText($disk, [IO.File]::ReadAllText($disk).Replace('80GB', '81GB'))
    Expect-Error { & $run @params } 'without a matching'
    [IO.File]::AppendAllText($disk, 'changed')
    Expect-Error { & $run @params } 'without a matching'

    $accent = "$root\Jos$([char]0xe9)"
    $fake.Fail = '-x'
    Expect-Error { & $run @params -SystemDirectory $accent } 'Interrupted disk'
    $build = (Get-ChildItem -LiteralPath $accent -Directory -Filter '.plex-build-*').FullName
    $temporary = "$build\system.vmdk-dfgshkgrw-tmp"
    $messages = @(& $run -SystemDirectory $accent -CheckOnly 6>&1)
    Check (-not ($messages -match 'can delete')) 'Advised deleting a build before publishing plex.vmx'
    $fake.Fail = ''
    $messages = @(& $run -SystemDirectory $accent -Processors 2 -MemoryMB 4096 6>&1)
    Check (@($messages -match "can delete.*$([regex]::Escape($build))").Count -eq 1) 'Shared build notice'
    Check ([IO.File]::ReadAllText($temporary) -eq 'partial' -and (Test-Path -LiteralPath "$temporary.lck" -PathType Container)) 'Touched a stopped resize'
    $encoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [Text.Encoding]::GetEncoding(437)
        $fake.Busy = $true
        $starts = $fake.Starts
        $messages = @(& $run -SystemDirectory $accent 6>&1)
        Check ($fake.Starts -eq $starts -and [Console]::OutputEncoding.CodePage -eq 437) 'UTF-8 vmrun list in an OEM console'
        Check (@($messages -match 'Hardware +2 processors, 4096 MB').Count -eq 1) 'Lost saved hardware defaults'
        $fake.Fail = 'list'
        Expect-Error { & $run @params -SystemDirectory $accent } 'Cannot list VMs'
        Check ([Console]::OutputEncoding.CodePage -eq 437) 'Console encoding after failed vmrun list'
    }
    finally { [Console]::OutputEncoding = $encoding }
    'VM checks passed.'
}
finally {
    $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:USERPROFILE = $oldEnv
    if ((Split-Path $root -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        (Split-Path $root -Leaf) -match '^plex test [a-f0-9-]{36}$') {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
