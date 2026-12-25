<#
.SYNOPSIS
Creates the Plex virtual machine in VMware Workstation and waits for its setup.

.DESCRIPTION
Run again to continue setup. For a VM outside VirtualMachines\plex, give
-SystemDirectory. The VM configuration gives the location of the media disk.

.PARAMETER PrivateHost
The last number of the VM's address inside this PC. VMware hands out 128 and up
by itself, and uses 1 and 2.

.PARAMETER CheckOnly
Checks this PC without creating or starting anything.

.PARAMETER PassThru
Returns the VM and connection details as one object.

.EXAMPLE
.\create-vm.ps1 -CheckOnly
#>
[CmdletBinding()]
param(
    [string]$SystemDirectory,
    [string]$MediaDirectory,
    [string]$KeyPath = "$env:USERPROFILE\.ssh\homelab_plex",
    [ValidateRange(1, 2147483647)] [int]$SystemGB,
    [ValidateRange(1, 2147483647)] [int]$MediaGB,
    [ValidateRange(1, 2147483647)] [int]$Processors = 4,
    [ValidateRange(1, 2147483647)] [int]$MemoryMB = 8192,
    [ValidateRange(3, 127)] [int]$PrivateHost = 10,
    [switch]$CheckOnly,
    [switch]$PassThru
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\workstation.ps1"
$imageSite = 'https://cloud-images.ubuntu.com/releases/noble/release'
$imageName = 'ubuntu-24.04-server-cloudimg-amd64.vmdk'
$buildPattern = '^\.plex-build-[a-f0-9]{32}$'

function Get-DefaultDirectory($Drives = [IO.DriveInfo]::GetDrives()) {
    $fixed = $Drives | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady }
    $folders = foreach ($drive in $fixed) { Join-Path $drive.Name 'VirtualMachines\plex' }
    foreach ($folder in @($MediaDirectory) + $folders) {
        if ($folder -and (Test-Path -LiteralPath "$folder\plex.vmx" -PathType Leaf)) { return $folder }
    }
    if ($MediaDirectory) { return $MediaDirectory }
    if (-not $fixed) { throw 'No fixed drive with a drive letter was found.' }
    # A media disk can be on an earlier drive than its VM.
    foreach ($folder in $folders) {
        if (-not (Test-Path -LiteralPath $folder -PathType Container)) { continue }
        foreach ($item in Get-ChildItem -LiteralPath $folder -Force) {
            if ($item.Name -in $imageName, 'system.vmdk', 'media.vmdk' -or $item.Name -match $buildPattern) { return $folder }
        }
    }
    # USB hard disks can report themselves as fixed. Only exclude them for a new VM.
    foreach ($drive in $fixed | Sort-Object AvailableFreeSpace -Descending) {
        $letter = $drive.Name.TrimEnd(':\')
        # Not every fixed drive is a partition. An encrypted volume or a RAM disk is not.
        $disk = Get-Partition -DriveLetter $letter -ErrorAction Ignore | Get-Disk
        if ($disk -and $disk.BusType -ne 'USB') { return Join-Path $drive.Name 'VirtualMachines\plex' }
    }
    throw 'No fixed drive other than USB was found. Choose a folder with -SystemDirectory.'
}

function Get-LocalPath([string]$Path) {
    if ($Path -match '^([a-z]:)' -and -not (Test-Path -LiteralPath "$($Matches[1])\" -PathType Container)) {
        throw "Drive $($Matches[1]) does not exist. Choose a folder on an available drive."
    }
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if ($full -notmatch '^[a-z]:\\') { throw "Choose a local path on this PC for $Path." }
    if ($full.Length -gt 3) { return $full.TrimEnd('\') }
    return $full
}

function Assert-Hardware([int]$VmMemoryMB, [int]$VmProcessors) {
    $pc = Get-CimInstance Win32_ComputerSystem
    if (-not $pc.HypervisorPresent -and -not (@(Get-CimInstance Win32_Processor)[0].VirtualizationFirmwareEnabled)) {
        throw 'Virtualization is off. Enable Intel VT-x or AMD-V (SVM) in the BIOS and restart Windows.'
    }
    if ($VmProcessors -gt $pc.NumberOfLogicalProcessors) {
        throw "This PC has $($pc.NumberOfLogicalProcessors) logical processors. The VM needs $VmProcessors. Lower -Processors for a new VM."
    }
    # Windows leaves memory reserved by firmware out of TotalPhysicalMemory.
    $installed = (Get-CimInstance Win32_PhysicalMemory | Measure-Object Capacity -Sum).Sum
    if ($installed -lt ($VmMemoryMB * 1MB + 4GB)) {
        throw "This PC needs at least $($VmMemoryMB + 4096) MB of memory ($VmMemoryMB MB for the VM and 4 GB for Windows). Lower -MemoryMB for a new VM."
    }
}

function Invoke-Program([string]$Program, [string[]]$Arguments) {
    # Programs may write progress to the error stream, so judge by exit code.
    $ErrorActionPreference = 'Continue'
    $output = & $Program @Arguments 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        throw "$(Split-Path $Program -Leaf) failed with code ${LASTEXITCODE}: $($output.Trim())"
    }
    return $output.Trim()
}

function Get-DiskVolume([string]$Disk) {
    # A folder can lead to another drive. Ask Windows about its nearest existing parent.
    $Directory = Split-Path -Parent $Disk
    while (-not (Test-Path -LiteralPath $Directory -PathType Container)) {
        $parent = Split-Path -Parent $Directory
        if (-not $parent) { throw "Cannot find the drive for $Directory." }
        $Directory = $parent
    }
    $volume = Get-Volume -FilePath $Directory
    if (-not $volume) { throw "Cannot read the free space on $Directory." }
    # A verified disk from a previous attempt already occupies part of its final size.
    return @{
        UniqueId = $volume.UniqueId
        SizeRemaining = $volume.SizeRemaining
        Used = if (Test-Path -LiteralPath $Disk) { (Get-Item -LiteralPath $Disk).Length } else { 0 }
    }
}

function Get-MediaSize($System, $Media, [int]$SystemSize, [int]$Requested) {
    $free = $Media.SizeRemaining + $Media.Used
    $hint = 'You can lower -SystemGB. The system uses about 6 GB today.'
    if ($System.UniqueId -eq $Media.UniqueId) {
        $free = [long]$free + $System.Used - $SystemSize * 1GB
    } else {
        $missing = $SystemSize + 50 - [math]::Floor(($System.SizeRemaining + $System.Used) / 1GB)
        if ($missing -gt 0) { throw "The system drive needs $missing GB more to leave 50 GB free. $hint" }
        $hint = 'Lower -MediaGB here. A lower -SystemGB only helps the system drive (about 6 GB used).'
    }
    $available = [math]::Floor($free / 1GB) - 50
    $minimum = if ($Requested) { $Requested } else { 50 }
    if ($available -lt $minimum) {
        throw "The media drive needs $($minimum - $available) GB more for a $minimum GB media disk and 50 GB free. $hint"
    }
    if ($Requested) { return $Requested }
    return [math]::Min(550, [int]$available)
}

function Get-PublicKey {
    if (-not (Test-Path -LiteralPath $KeyPath -PathType Leaf)) {
        if ((Test-Path -LiteralPath "$KeyPath.pub") -or $resume) {
            throw "The private key $KeyPath is missing. Restore it or choose the right -KeyPath."
        }
        return
    }
    # After an interruption the private key may be all we have. It contains the public half.
    $key = Invoke-Program 'ssh-keygen.exe' @('-y', '-P', '""', '-f', $KeyPath)
    $pattern = '^[\w@.-]+ [A-Za-z0-9+/=]+'
    $key = [regex]::Match($key, $pattern).Value
    if (-not $key) { throw "Cannot read the public key from $KeyPath." }
    if (Test-Path -LiteralPath "$KeyPath.pub") {
        $public = [IO.File]::ReadAllText("$KeyPath.pub")
        if ($key -cne [regex]::Match($public, $pattern).Value) {
            throw "$KeyPath.pub does not belong to $KeyPath. Restore the right one or choose another -KeyPath."
        }
    }
    return $key
}

function New-LoginKey {
    $null = [IO.Directory]::CreateDirectory((Split-Path $KeyPath))
    $temp = "$KeyPath.$([guid]::NewGuid())"
    # Windows PowerShell drops empty arguments, so the empty passphrase is '""'.
    $null = Invoke-Program 'ssh-keygen.exe' @('-q', '-t', 'ed25519', '-N', '""', '-C', 'homelab-plex', '-f', $temp)
    [IO.File]::Move($temp, $KeyPath)
    [IO.File]::Move("$temp.pub", "$KeyPath.pub")
    return Get-PublicKey
}

function Get-Image([string]$Work) {
    $sums = Invoke-Program 'curl.exe' @('--fail', '--silent', '--show-error', '--location', "$imageSite/SHA256SUMS")
    $match = [regex]::Match($sums, "(?m)^([0-9a-f]{64}) +\*?$([regex]::Escape($imageName))\s*$")
    if (-not $match.Success) { throw "No checksum was found for $imageName." }
    $expected = $match.Groups[1].Value

    # Check downloads from this and earlier versions. Never overwrite a partial image.
    foreach ($folder in @($SystemDirectory) + $systemBuilds) {
        $old = Join-Path $folder $imageName
        if ((Test-Path -LiteralPath $old) -and (Get-FileHash -LiteralPath $old).Hash -eq $expected) {
            return $old
        }
    }
    Write-Host 'Downloading Ubuntu (about 550 MB)'
    $image = Join-Path $Work $imageName
    $options = @('--fail', '--location', '--retry', '3', '--output', $image, "$imageSite/$imageName")
    if ([Console]::IsErrorRedirected) {
        $null = Invoke-Program 'curl.exe' (@('--silent', '--show-error') + $options)
    } else {
        # Leave curl's progress bar attached to the terminal.
        & curl.exe --progress-bar @options
        if ($LASTEXITCODE -ne 0) { throw "Ubuntu download failed (curl exit code $LASTEXITCODE)." }
    }
    if ((Get-FileHash -LiteralPath $image).Hash -ne $expected) {
        throw 'The Ubuntu image does not match its published checksum.'
    }
    return $image
}

# An interrupted build may leave a private staging folder. Never write in it again.
function Get-BuildFolders([string]$Directory) {
    if (-not (Test-Path -LiteralPath $Directory)) { return }
    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) { throw "$Directory is not a folder." }
    # Workstation leaves both the temporary disk and its lock if resizing stops.
    $temporary = 'system.vmdk-dfgshkgrw-tmp'
    foreach ($file in Get-ChildItem -Force -LiteralPath $Directory) {
        if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Unexpected link $($file.FullName)." }
        if (-not $file.PSIsContainer -and $file.FullName -in $systemDisk, $mediaDisk, $oldImage) { continue }
        if (-not $file.PSIsContainer -or $file.Name -notmatch $buildPattern) {
            throw "Unexpected file $($file.FullName). Nothing was changed."
        }
        foreach ($part in Get-ChildItem -Force -LiteralPath $file.FullName) {
            if (-not ($part.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                if ($part.PSIsContainer -and $part.Name -in 'system.vmdk.lck', 'media.vmdk.lck', "$imageName.lck", "$temporary.lck") { continue }
                if (-not $part.PSIsContainer -and $part.Name -in $imageName, 'system.vmdk', 'media.vmdk', 'system.ready', 'media.ready', 'plex.vmx', $temporary) { continue }
            }
            throw "Unexpected file $($part.FullName). Nothing was changed."
        }
        $file.FullName
    }
}

function Get-CompletedSize([string]$Disk, $Builds) {
    if (-not (Test-Path -LiteralPath $Disk)) { return }
    # A disk name alone proves neither ownership nor a completed conversion.
    $name = [IO.Path]::GetFileNameWithoutExtension($Disk)
    foreach ($dir in $Builds) {
        $record = Join-Path $dir "$name.ready"
        if ((Test-Path -LiteralPath $record) -and [IO.File]::ReadAllText($record) -match '^(\d+) ([0-9a-f]{64})$') {
            if ((Get-FileHash -LiteralPath $Disk).Hash -eq $Matches[2]) { return [int]$Matches[1] }
        }
    }
    throw "Found $Disk without a matching plex.vmx or completed build. Nothing was changed."
}

function Publish-Disk([string]$Work, [string]$Disk, [int]$Size) {
    $name = [IO.Path]::GetFileNameWithoutExtension($Disk)
    $source = Join-Path $Work "$name.vmdk"
    $hash = (Get-FileHash -LiteralPath $source).Hash
    [IO.File]::WriteAllText("$Work\$name.ready", "$Size $hash")
    # Move within one volume. File.Move fails if anyone has taken the name.
    [IO.File]::Move($source, $Disk)
}

function New-PlexVm {
    $stage = '.plex-build-' + [guid]::NewGuid().ToString('N')
    $work = Join-Path $SystemDirectory $stage
    $mediaWork = Join-Path $MediaDirectory $stage
    $folders = @($work, $mediaWork) | Select-Object -Unique
    $null = New-Item -ItemType Directory -Path $folders

    if (-not $completedSystem) {
        $source = Get-Image $work
        Write-Host 'Creating the system disk'
        $null = Invoke-Program $diskManager @('-r', $source, '-t', '0', "$work\system.vmdk")
        if ($source -eq "$work\$imageName") { [IO.File]::Delete($source) }
        $null = Invoke-Program $diskManager @('-x', "${SystemGB}GB", "$work\system.vmdk")
        Publish-Disk $work $systemDisk $SystemGB
    }
    if (-not $completedMedia) {
        Write-Host 'Creating the media disk'
        $null = Invoke-Program $diskManager @('-c', '-s', "${MediaGB}GB", '-a', 'lsilogic', '-t', '0', "$mediaWork\media.vmdk")
        Publish-Disk $mediaWork $mediaDisk $MediaGB
    }

    Write-VmConfiguration "$work\plex.vmx"
    [IO.File]::Move("$work\plex.vmx", $vmx)
    foreach ($folder in $systemBuilds + $mediaBuilds | Select-Object -Unique) {
        if ($folder) { Write-Host "You can delete the unfinished build folder $folder" }
    }
    # Only this build's temporary files are ours to remove.
    if (-not $completedSystem) { [IO.File]::Delete("$work\system.ready") }
    if (-not $completedMedia) { [IO.File]::Delete("$mediaWork\media.ready") }
    foreach ($folder in $folders) { [IO.Directory]::Delete($folder) }
}

function ConvertTo-Base64([string]$Text) {
    [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text.Replace("`r`n", "`n")))
}

function New-MacAddress {
    # VMware's range for addresses that are set by hand.
    $bytes = 1..3 | ForEach-Object { Get-Random -Maximum 256 }
    return '00:50:56:{0:x2}:{1:x2}:{2:x2}' -f ($bytes[0] -band 0x3F), $bytes[1], $bytes[2]
}

function Write-VmConfiguration([string]$Destination) {
    $userData = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'user-data.yaml'))
    $userData = $userData.Replace('__SSH_PUBLIC_KEY__', $publicKey)
    $homeMac = New-MacAddress
    $privateMac = New-MacAddress
    # The private route keeps working if the home router gives the VM no address.
    $metaData = @"
instance-id: plex-$([guid]::NewGuid())
local-hostname: plex
# Disk sizes in GB: $SystemGB $MediaGB
network:
  version: 2
  ethernets:
    home:
      match: { macaddress: "$homeMac" }
      dhcp4: true
      dhcp6: true
      optional: true
    private:
      match: { macaddress: "$privateMac" }
      addresses: ["$privateAddress/24"]
      routes: [{ to: default, via: "$privateGateway", metric: 500 }]
      nameservers: { addresses: ["$privateGateway"] }
"@

    $lines = @(
        '.encoding = "UTF-8"'
        'config.version = "8"'
        'virtualHW.version = "21"'
        'displayName = "plex"'
        'guestOS = "ubuntu-64"'
        "numvcpus = `"$Processors`""
        "cpuid.coresPerSocket = `"$Processors`""
        "memsize = `"$MemoryMB`""
        'pciBridge0.present = "TRUE"'
        'pciBridge4.present = "TRUE"'
        'pciBridge4.virtualDev = "pcieRootPort"'
        'pciBridge4.functions = "8"'
        'pciBridge5.present = "TRUE"'
        'pciBridge5.virtualDev = "pcieRootPort"'
        'pciBridge5.functions = "8"'
        'vmci0.present = "TRUE"'
        'scsi0.present = "TRUE"'
        'scsi0.virtualDev = "pvscsi"'
        'scsi0:0.present = "TRUE"'
        "scsi0:0.fileName = `"$systemDisk`""
        'scsi0:1.present = "TRUE"'
        "scsi0:1.fileName = `"$mediaDisk`""
        # Bridging gives the VM its own address for TVs.
        'ethernet0.present = "TRUE"'
        'ethernet0.connectionType = "bridged"'
        'ethernet0.virtualDev = "vmxnet3"'
        'ethernet0.addressType = "static"'
        "ethernet0.address = `"$homeMac`""
        'ethernet1.present = "TRUE"'
        'ethernet1.connectionType = "nat"'
        'ethernet1.virtualDev = "vmxnet3"'
        'ethernet1.addressType = "static"'
        "ethernet1.address = `"$privateMac`""
        # The cloud image writes its startup messages to a serial port.
        'serial0.present = "TRUE"'
        'serial0.fileType = "file"'
        "serial0.fileName = `"$(Join-Path $SystemDirectory 'console.log')`""
        # Without this, VMware asks what to do with an old console.log and waits.
        'answer.msg.serial.file.open = "Append"'
        'floppy0.present = "FALSE"'
        'guestinfo.metadata.encoding = "base64"'
        "guestinfo.metadata = `"$(ConvertTo-Base64 $metaData)`""
        'guestinfo.userdata.encoding = "base64"'
        "guestinfo.userdata = `"$(ConvertTo-Base64 $userData)`""
    )
    [IO.File]::WriteAllText($Destination, ($lines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding $false))
}

function Wait-Plex([string]$Url, [int]$Minutes) {
    $deadline = (Get-Date).AddMinutes($Minutes)
    while ((Get-Date) -lt $deadline) {
        try {
            $answer = Invoke-WebRequest "$Url/identity" -UseBasicParsing -TimeoutSec 5
            if ($answer.Content -match 'machineIdentifier="\w+"') { return }
        }
        catch { Write-Verbose $_.Exception.Message }
        Start-Sleep -Seconds 3
    }
    throw "Plex is installed, but this PC cannot reach $Url."
}

function Wait-Setup([string]$Address, [int]$Minutes, [bool]$Started) {
    $policy = if (Test-Path -LiteralPath $knownHosts) { 'yes' } else { 'accept-new' }
    # The space before the quoted path keeps it one argument in Windows PowerShell 5.1.
    $ssh = @('-n', '-i', $KeyPath, '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5',
        '-o', "StrictHostKeyChecking=$policy", '-o', 'UpdateHostKeys=no',
        '-o', ('UserKnownHostsFile \"{0}\"' -f $knownHosts),
        '-o', 'LogLevel=ERROR', "plexadmin@$Address")
    # SSH can answer before cloud-init replaces the last boot's failure, so ask whether
    # it is done too. The time of the boot does not help: it moves when the PC sleeps.
    $status = 'systemctl show -p ActiveState --value cloud-final.service && date +%s.%N && ' +
        'LC_ALL=C stat -c %.9Y /var/lib/plex-setup-result && cat /var/lib/plex-setup-result'
    # The service survives a lost SSH connection. Collect failed units too so
    # the next invocation can use the same name.
    $retry = 'sudo systemd-run --collect --unit plex-setup-again /var/lib/cloud/scripts/per-boot/plex-setup'
    $since = $null
    $canRetry = -not $Started
    $deadline = (Get-Date).AddMinutes($Minutes)
    while ((Get-Date) -lt $deadline) {
        try {
            $cloud, $asked, $written, $result = (Invoke-Program 'ssh.exe' ($ssh + $status)) -split '\r?\n'
        }
        catch {
            Write-Verbose $_.Exception.Message
            Start-Sleep -Seconds 5
            continue
        }
        if ($result -eq 'ok') { return }
        if ($null -eq $since) { $since = [decimal]$asked }
        if ($result -like 'failed*' -and $cloud -notin 'inactive', 'activating') {
            if ($Started -or [decimal]$written -gt $since) { throw "Setup inside the VM $result" }
            if ($canRetry) {
                Write-Host 'Restarting setup inside the VM'
                try {
                    $null = Invoke-Program 'ssh.exe' ($ssh + $retry)
                    $canRetry = $false
                }
                catch {
                    # SSH may have lost the reply. Check the result before trying again.
                    if ($_.Exception.Message -notlike 'ssh.exe failed with code 255:*') { throw }
                    Write-Verbose $_.Exception.Message
                }
            }
        }
        Start-Sleep -Seconds 5
    }
    throw "Setup inside the VM did not finish within $Minutes minutes."
}

function Assert-DiskSizes([int]$System, [int]$Media) {
    if (($System -and $SystemGB -and $System -ne $SystemGB) -or ($Media -and $MediaGB -and $Media -ne $MediaGB)) {
        throw 'The requested disk size differs from an existing disk. No disks were resized.'
    }
}

function Read-PlexVm {
    $settings = @{}
    foreach ($line in [IO.File]::ReadLines($vmx)) {
        if ($line -match '^\s*([\w.:-]+)\s*=\s*"([^"]*)"\s*$') {
            $settings.Add($Matches[1], $Matches[2])
        }
    }
    $refuse = "Cannot verify that $vmx was made by this script with these disks and key. Nothing was changed."
    try {
        $system = [IO.Path]::GetFullPath([IO.Path]::Combine($SystemDirectory, $settings['scsi0:0.fileName']))
        $media = [IO.Path]::GetFullPath([IO.Path]::Combine($SystemDirectory, $settings['scsi0:1.fileName']))
        if ($system -ne $systemDisk -or $media -notmatch '^[a-z]:\\' -or [IO.Path]::GetFileName($media) -ne 'media.vmdk') { throw $refuse }
        foreach ($path in $vmx, $system, $media) {
            if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]'Directory, ReparsePoint') { throw $refuse }
        }
        $meta = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($settings['guestinfo.metadata']))
        $user = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($settings['guestinfo.userdata']))
    }
    catch { throw $refuse }
    if ($settings['displayName'] -ne 'plex' -or $settings['guestOS'] -ne 'ubuntu-64' -or
        $settings['memsize'] -notmatch '^[1-9]\d*$' -or $settings['numvcpus'] -notmatch '^[1-9]\d*$' -or
        $settings['scsi0:0.present'] -ne 'TRUE' -or $settings['scsi0:1.present'] -ne 'TRUE' -or
        $settings['guestinfo.metadata.encoding'] -ne 'base64' -or $settings['guestinfo.userdata.encoding'] -ne 'base64' -or
        $settings['ethernet1.present'] -ne 'TRUE' -or $settings['ethernet1.connectionType'] -ne 'nat' -or
        $user -notmatch '^#cloud-config\n' -or -not $user.Contains('/var/lib/cloud/scripts/per-boot/plex-setup') -or
        -not $user.Contains('/var/lib/plex-setup-result') -or -not $user.Contains('name: plexadmin') -or
        $meta -notmatch '^instance-id: plex-[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}\nlocal-hostname: plex\n') { throw $refuse }
    # VMs fitted with a private adapter after installation have just the two lines above.
    $address = $null
    if ($meta -ne $Matches[0]) {
        if ($meta -notmatch '(?m)^\s+addresses: \["(\d+\.\d+\.\d+\.\d+)/24"\]$') { throw $refuse }
        $address = $Matches[1]
    }
    if ($MediaDirectory -and $MediaDirectory -ne [IO.Path]::GetDirectoryName($media)) {
        throw "The VM uses $media. Check -MediaDirectory. Nothing was changed."
    }
    if ($meta -match '(?m)^# Disk sizes in GB: (\d+) (\d+)$') { Assert-DiskSizes $Matches[1] $Matches[2] }
    if (-not $user.Contains('"' + (Get-PublicKey) + '"')) { throw $refuse }
    return @{ MediaDisk = $media; Address = $address; Memory = [int]$settings.memsize; Processors = [int]$settings.numvcpus }
}

function Assert-AddressFree {
    # A VM can ignore the ping, but not the question that Windows sends before it.
    if ((Test-Connection -ComputerName $privateAddress -Count 1 -Quiet) -or
        (Get-NetNeighbor -InterfaceIndex $private.InterfaceIndex -IPAddress $privateAddress -State Reachable -ErrorAction Ignore)) {
        throw "$privateAddress is already in use. Choose another -PrivateHost for a new VM."
    }
}

function Start-PlexVm {
    if ($resume) {
        # vmrun writes paths as UTF-8 regardless of the console code page.
        $encoding = [Console]::OutputEncoding
        try {
            [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
            $list = Invoke-Program $vmrun @('-T', 'ws', 'list')
        }
        finally { [Console]::OutputEncoding = $encoding }
        if (($list -split '\r?\n').Trim() -contains $vmx) { return $false }
        Assert-AddressFree
    }
    Write-Host 'Starting the VM'
    $null = Invoke-Program $vmrun @('-T', 'ws', 'start', $vmx, 'nogui')
    return $true
}

if ($MediaDirectory) { $MediaDirectory = Get-LocalPath $MediaDirectory }
if (-not $SystemDirectory) { $SystemDirectory = Get-DefaultDirectory }
$SystemDirectory = Get-LocalPath $SystemDirectory
$KeyPath = Get-LocalPath $KeyPath
$systemDisk = Join-Path $SystemDirectory 'system.vmdk'
$vmx = Join-Path $SystemDirectory 'plex.vmx'
$knownHosts = Join-Path $SystemDirectory 'known_hosts'
$resume = Test-Path -LiteralPath $vmx -PathType Leaf

if ($resume) {
    $saved = Read-PlexVm
    if ($PSBoundParameters.ContainsKey('MemoryMB') -and $MemoryMB -ne $saved.Memory) {
        throw "The VM uses $($saved.Memory) MB of memory. Check -MemoryMB."
    }
    if ($PSBoundParameters.ContainsKey('Processors') -and $Processors -ne $saved.Processors) {
        throw "The VM uses $($saved.Processors) processors. Check -Processors."
    }
    $MemoryMB = $saved.Memory
    $Processors = $saved.Processors
} else {
    if (-not $MediaDirectory) { $MediaDirectory = $SystemDirectory }
    $mediaDisk = Join-Path $MediaDirectory 'media.vmdk'
    $oldImage = Join-Path $SystemDirectory $imageName
    $systemBuilds = @(Get-BuildFolders $SystemDirectory)
    $mediaBuilds = if ($MediaDirectory -eq $SystemDirectory) { $systemBuilds } else { Get-BuildFolders $MediaDirectory }
    $completedSystem = Get-CompletedSize $systemDisk $systemBuilds
    $completedMedia = Get-CompletedSize $mediaDisk $mediaBuilds
    $publicKey = Get-PublicKey
}
$vmware = Find-Workstation
if (-not $vmware) { throw "Install VMware Workstation Pro for Windows from $workstationPage" }
$vmrun = Join-Path $vmware 'vmrun.exe'
Assert-Hardware $MemoryMB $Processors

$private = Get-NetIPAddress -InterfaceAlias '*VMnet8*' -AddressFamily IPv4 -ErrorAction Ignore | Select-Object -First 1
if (-not $private) { throw "VMware's private network (VMnet8) was not found. Restore it in the Virtual Network Editor." }
if ($private.PrefixLength -ne 24) { throw "VMnet8 has to use the subnet mask 255.255.255.0. Change it in the Virtual Network Editor." }
$privateNetwork = $private.IPAddress -replace '\.\d+$', ''
$privateAddress = "$privateNetwork.$PrivateHost"
# VMware's router on that network. The Virtual Network Editor can change its address.
$natSettings = "$env:ProgramData\VMware\vmnetnat.conf"
$privateGateway = [regex]::Match([IO.File]::ReadAllText($natSettings), '(?m)^\s*ip\s*=\s*([\d.]+)').Groups[1].Value
if (-not $privateGateway.StartsWith("$privateNetwork.")) { throw "$natSettings has no router address for VMnet8." }
if ($resume -and $saved.Address) {
    if (-not $saved.Address.StartsWith("$privateNetwork.") -or
        ($PSBoundParameters.ContainsKey('PrivateHost') -and $saved.Address -ne $privateAddress)) {
        throw "The VM uses $($saved.Address). Check VMnet8 and -PrivateHost."
    }
    $privateAddress = $saved.Address
}
if ($privateAddress -eq $privateGateway -or $privateAddress -eq $private.IPAddress) {
    throw "$privateAddress is reserved by VMware."
}

if ($resume) {
    Write-Host "Existing VM  $vmx"
    Write-Host "Media disk   $($saved.MediaDisk)"
} else {
    Assert-DiskSizes $completedSystem $completedMedia
    if ($completedSystem) { $SystemGB = $completedSystem }
    elseif (-not $SystemGB) { $SystemGB = 100 }
    if ($completedMedia) { $MediaGB = $completedMedia }
    $MediaGB = Get-MediaSize (Get-DiskVolume $systemDisk) (Get-DiskVolume $mediaDisk) $SystemGB $MediaGB
    Assert-AddressFree
    Write-Host "System disk  $systemDisk ($SystemGB GB)"
    Write-Host "Media disk   $mediaDisk ($MediaGB GB)"
}
Write-Host "Hardware     $Processors processors, $MemoryMB MB memory"
Write-Host "Address      $privateAddress, inside this PC"
Write-Host "Login key    $KeyPath"
$url = "http://${privateAddress}:32400"

if ($CheckOnly) {
    Write-Host 'All checks passed. Nothing was created.'
} else {
    if (-not $resume) {
        if (-not $publicKey) { $publicKey = New-LoginKey }
        $diskManager = Join-Path $vmware 'vmware-vdiskmanager.exe'
        New-PlexVm
    }
    $started = Start-PlexVm
    Write-Host 'Waiting for Plex setup'
    Wait-Setup $privateAddress 40 $started
    Wait-Plex $url 3
    Write-Host "Plex is running at $url/web"
}
if ($PassThru) {
    [pscustomobject]@{
        Vmx = $vmx
        Address = $privateAddress
        User = 'plexadmin'
        Key = $KeyPath
        KnownHosts = $knownHosts
        PlexUrl = "$url/web"
    }
}
