<#
.SYNOPSIS
Sets up the whole home lab on this PC: Plex, the media apps and the dashboard.

.DESCRIPTION
Works through a list of steps. A step that is already done is skipped, so you can stop
at any time and run it again, also to install a newer version of the project. It asks
before it installs a program, and waits when only you can do something, such as signing in.

.PARAMETER SystemDirectory
Where the virtual machine goes. Without it, on the drive with the most free space.

.PARAMETER MediaDirectory
Where films and shows go. Without it, next to the virtual machine.

.PARAMETER SystemGB
The most that the virtual machine's own disk may use. 100 without it.

.PARAMETER MediaGB
The most that films and shows may use. 550 without it, or what fits.

.PARAMETER PrivateHost
The last number of the virtual machine's address inside this PC.

.PARAMETER Books
Also installs a library for free books. Once it is there, updates include it.

.PARAMETER CheckOnly
Lists what is done and what is missing, and changes nothing.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File setup.ps1
#>
[CmdletBinding()]
param(
    [string]$SystemDirectory,
    [string]$MediaDirectory,
    [int]$SystemGB,
    [int]$MediaGB,
    [int]$PrivateHost,
    [switch]$Books,
    [switch]$CheckOnly
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# Git brings its own ssh and scp, which treat Windows paths differently.
$env:Path = "$env:SystemRoot\System32\OpenSSH;$env:Path"
$settings = Join-Path $env:USERPROFILE '.homelab'
$settingsFile = Join-Path $settings 'dashboard.json'
$appFile = Join-Path $settings 'apps\plex.json'
$booksFile = Join-Path $settings 'apps\books.json'
$tailscale = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
$cargo = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
$createVm = @{}
foreach ($name in 'SystemDirectory', 'MediaDirectory', 'SystemGB', 'MediaGB', 'PrivateHost') {
    if ($PSBoundParameters.ContainsKey($name)) { $createVm[$name] = $PSBoundParameters[$name] }
}
# Prints only the sentence. PowerShell would add where in this file it happened.
function Stop-Setup([string]$Message) {
    Write-Host "`n$Message" -ForegroundColor Red
    exit 1
}

$workstation = Join-Path $PSScriptRoot 'plex\workstation.ps1'
if (-not (Test-Path -LiteralPath $workstation)) {
    Stop-Setup 'The other files of the project are not next to this script. If you downloaded a ZIP file, extract all of it first.'
}
. $workstation

function Read-Json([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try { return [IO.File]::ReadAllText($Path) | ConvertFrom-Json }
    catch { throw "$Path has a mistake in it: $($_.Exception.Message)" }
}

function Write-Json([string]$Path, $Value) {
    $null = New-Item -ItemType Directory -Force -Path (Split-Path $Path)
    [IO.File]::WriteAllText($Path, (ConvertTo-Json $Value -Depth 5), (New-Object Text.UTF8Encoding $false))
}

# Follows names into an object, and returns nothing if one of them is not there.
function Get-Value($Object, [string[]]$Names) {
    foreach ($name in $Names) {
        if ($null -eq $Object -or -not $Object.PSObject.Properties[$name]) { return }
        $Object = $Object.PSObject.Properties[$name].Value
    }
    return $Object
}

function Confirm-Step([string]$Question) {
    return (Read-Host "$Question [Y/n]") -notmatch '^\s*n'
}

# Opens a page and waits for what the person does there.
function Wait-Person([string]$Message, [string]$Url, [scriptblock]$Test) {
    while ($true) {
        Write-Host $Message
        Write-Host "  $Url"
        Start-Process $Url
        for ($i = 0; $i -lt 100; $i++) {
            if (& $Test) { return }
            Start-Sleep -Seconds 3
        }
        $null = Read-Host 'Not done yet. Press Enter to open the page again, or Ctrl+C to stop and carry on later'
    }
}

function Install-Program([string]$Id, [string]$Name, [string]$Path, [string]$Page, [string[]]$Options = @()) {
    if (-not (Get-Command winget.exe -ErrorAction Ignore)) { throw "Install $Name from $Page. Then run this again." }
    if (-not (Confirm-Step "Install $Name, and accept its licence?")) { throw "$Name is needed. Nothing was installed." }
    & winget.exe install --id $Id --exact --source winget --accept-package-agreements --accept-source-agreements @Options
    # winget also reports an error when the program is there already.
    if (-not (Test-Path -LiteralPath $Path)) { throw "$Name was not installed. Install it from $Page. Then run this again." }
}

# The app's file for the dashboard holds everything needed to reach the VM. Its values go
# into commands, so they are checked first.
function Get-Vm {
    $vm = Get-Value (Read-Json $appFile) 'vm'
    if (-not $vm) { return }
    $values = @{}
    foreach ($rule in @{ file = '^[a-z]:\\[^"]+\.vmx$'; address = '^\d{1,3}(\.\d{1,3}){3}$'; user = '^[a-z][a-z0-9_-]*$'
            key = '^[a-z]:\\[^"]+$'; known_hosts = '^[a-z]:\\[^"]+$' }.GetEnumerator()) {
        $value = [Environment]::ExpandEnvironmentVariables([string](Get-Value $vm $rule.Key))
        if ($value -notmatch $rule.Value) { throw "`"$($rule.Key)`" in $appFile is missing or wrong." }
        $values[$rule.Key] = $value
    }
    return $values
}

function Get-SshOptions($Vm) {
    # The space before the quoted path keeps it one argument in Windows PowerShell 5.1.
    return @('-i', $Vm.key, '-o', ('UserKnownHostsFile \"{0}\"' -f $Vm.known_hosts), '-o', 'StrictHostKeyChecking=yes',
        '-o', 'ConnectTimeout=10', '-o', 'ServerAliveInterval=15', '-o', 'LogLevel=ERROR')
}

# Runs a command on the VM. It can ask questions here, so its output must not go through
# a pipe: PowerShell would hold back a question until the end of its line.
function Invoke-Vm([string]$Command) {
    $vm = Get-Vm
    $options = Get-SshOptions $vm
    & ssh.exe -t @options "$($vm.user)@$($vm.address)" $Command
    if ($LASTEXITCODE -eq 255) { throw 'The connection to the VM broke. Run this again to carry on.' }
    if ($LASTEXITCODE -ne 0) { throw 'This step did not finish. The reason is above. Run this again to carry on.' }
}

# Returns the exit code of a command on the VM, and what it printed.
function Read-Vm([string]$Command) {
    $ErrorActionPreference = 'Continue'
    $vm = Get-Vm
    if (-not $vm) { return @{ Code = 255; Text = '' } }
    $options = Get-SshOptions $vm
    # Without -n, ssh waits for the keyboard once an interactive step has used it.
    $output = & ssh.exe -n -o BatchMode=yes @options "$($vm.user)@$($vm.address)" $Command 2>$null
    return @{ Code = $LASTEXITCODE; Text = ($output | Out-String).Trim() }
}

# Yes or no, from a command that ends with 0 or 1 on the VM. Anything else is no answer.
function Test-Vm([string]$Command) {
    $answer = Read-Vm $Command
    if ($answer.Code -notin 0, 1) { throw "The VM gives no clear answer. Run this again in a minute.`n$($answer.Text)" }
    return $answer.Code -eq 0
}

function Read-Web([string]$Url) {
    try { return [string](Invoke-WebRequest $Url -UseBasicParsing -TimeoutSec 5).Content }
    catch { return '' }
}

function Read-Tailscale([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    if (-not (Test-Path -LiteralPath $tailscale)) { return }
    $output = & $tailscale @Arguments 2>$null | Out-String
    if ($LASTEXITCODE -ne 0) { return }
    # It says "null" when nothing was ever set.
    $value = $output | ConvertFrom-Json
    if ($null -eq $value) { return [pscustomobject]@{} }
    return $value
}

function Install-VMware {
    Write-Host 'VMware Workstation Pro is free, but only you can download it. On the page that opens:'
    Write-Host '  1. Create a Broadcom account, or sign in.'
    Write-Host '  2. Choose the newest VMware Workstation Pro for Windows, and accept the terms.'
    Write-Host '  3. Run the file. If it asks for a restart, restart, and then run this script again.'
    Wait-Person 'Install VMware Workstation from:' $workstationPage { [bool](Find-Workstation) }
}

function New-Vm {
    $script = Join-Path $PSScriptRoot 'plex\create-vm.ps1'
    $old = Get-Vm
    if ($old) {
        $createVm['SystemDirectory'] = Split-Path $old.file
        $createVm['KeyPath'] = $old.key
    } else {
        & $script @createVm -CheckOnly
        do { $drive = Read-Host 'Press Enter to use this, or type the letter of another drive' }
        until ($drive -match '^\s*([a-z]?):?\s*$' -and (-not $Matches[1] -or (Test-Path "$($Matches[1]):\")))
        if ($Matches[1]) {
            $createVm.Remove('MediaDirectory')
            $createVm['SystemDirectory'] = "$($Matches[1]):\VirtualMachines\plex"
        }
    }
    $vm = & $script @createVm -PassThru
    if (-not $old) {
        Add-App $appFile ([ordered]@{ file = $vm.Vmx; address = $vm.Address; user = $vm.User; key = $vm.Key; known_hosts = $vm.KnownHosts })
    }
}

# Gives the dashboard one of the project's apps, on this PC's VM.
function Add-App([string]$File, $Vm) {
    $app = Read-Json (Join-Path $PSScriptRoot "dashboard\apps\$(Split-Path $File -Leaf)")
    $app.vm = $Vm
    Write-Json $File $app
}

function Test-PlexClaimed { (Read-Web "http://$((Get-Vm).address):32400/identity") -match 'claimed="(1|true)"' }

function Get-TimeZoneName {
    $null = [Windows.Globalization.Calendar, Windows.Globalization, ContentType = WindowsRuntime]
    return [Windows.Globalization.Calendar]::new().GetTimeZone()
}

# The scripts and settings that go to the VM. Everything else there is the person's own.
function Get-Scripts([string]$Folder) { Get-ChildItem (Join-Path $PSScriptRoot "$Folder\*") -Include '*.sh', 'compose.yaml' }

# At its end, a folder's setup writes down which files it ran with. It also has to run again
# if a container that the others need is gone. For the media apps that is the VPN, which is
# their network.
function Test-Installed([string]$Folder, [string[]]$Services) {
    # Windows PowerShell drops double quotes from a command's arguments, so there are none.
    $running = ($Services | ForEach-Object { "sudo docker compose ps -q --status running $_ | grep -q ." }) -join ' && '
    $done = Read-Vm "cd $Folder && cat config/.setup-done && $running"
    if ($done.Code -ne 0) { return $false }
    $done = $done.Text -split '\r?\n'
    foreach ($file in Get-Scripts $Folder) {
        $bytes = [Text.Encoding]::UTF8.GetBytes([IO.File]::ReadAllText($file.FullName).Replace("`r", ''))
        $hash = -join ([Security.Cryptography.SHA256]::Create().ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') })
        if ($done -notcontains "$hash  $($file.Name)") { return $false }
    }
    return $true
}

function Install-Folder([string]$Folder, [string]$Argument) {
    $vm = Get-Vm
    $options = Get-SshOptions $vm
    $files = Get-Scripts $Folder
    if ((Read-Vm "mkdir -p $Folder").Code -ne 0) { throw 'The VM does not answer. Run this again to carry on.' }
    & scp.exe @options $files.FullName "$($vm.user)@$($vm.address):$Folder/"
    if ($LASTEXITCODE -ne 0) { throw "The $Folder scripts could not be copied to the VM. Run this again to carry on." }
    Invoke-Vm "cd $Folder && sed -i 's/\r$//' $($files.Name) && bash setup.sh '$Argument'"
}

# Someone may have an app of their own in a file with this name.
function Test-BooksFile {
    # A person may have put another page first.
    $pages = @(Get-Value (Read-Json $booksFile) 'parts') | ForEach-Object { Get-Value $_ 'open' }
    return @($pages) -contains '/app/find-books'
}

function Test-Books {
    if (-not (Test-BooksFile) -or -not (Test-Installed 'books' 'books', 'gate')) { return $false }
    return (Read-Vm 'cat books/config/.owner').Text -eq (Get-TailscaleName).owner
}

function Install-Books {
    if ((Test-Path -LiteralPath $booksFile) -and -not (Test-BooksFile)) {
        throw "$booksFile is an app of your own. Give that file another name and run this again."
    }
    $owner = (Get-TailscaleName).owner
    if ($owner -notmatch '^[\w.@+-]+$') { throw "The Tailscale sign-in name $owner cannot be used here." }
    Install-Folder 'books' $owner
    # A person may have changed the card since.
    if (-not (Test-Path -LiteralPath $booksFile)) { Add-App $booksFile (Get-Value (Read-Json $appFile) 'vm') }
    # The dashboard looks for new apps every few seconds.
    $until = (Get-Date).AddSeconds(20)
    while ((Read-Web "http://localhost:$(Get-Port)/api/state") -notmatch '"id":"books"' -and (Get-Date) -lt $until) {
        Start-Sleep -Seconds 1
    }
}

# After a start, the apps need a moment before they answer.
function Test-Logins {
    for ($i = 0; $i -lt 12; $i++) {
        $check = Read-Vm 'media/check-logins.sh'
        if ($check.Code -eq 0) { return $true }
        if ($check.Code -eq 1) { return $false }
        Start-Sleep -Seconds 5
    }
    throw "An app does not answer, so its login could not be checked. Run this again in a minute.`n$($check.Text)"
}

# Until there is a real key, a placeholder keeps the apps running. A VPN with a real key that
# does not connect needs time or a look, not a new token.
function Test-Vpn {
    if (Test-Vm 'test -e media/config/.vpn-placeholder') { return $false }
    for ($i = 0; $i -lt 24; $i++) {
        $status = Read-Vm 'media/status.sh'
        if ($status.Code -eq 0 -and $status.Text -match '"vpn":"healthy"') { return $true }
        Start-Sleep -Seconds 5
    }
    if ($status.Code -ne 0 -or $status.Text -notmatch '"vpn":"(unhealthy|starting)"') {
        throw 'The VM does not say whether the VPN works. Run this again in a minute.'
    }
    Write-Host 'NordVPN does not connect. Your internet connection or your NordVPN plan may be the reason.'
    if (-not $CheckOnly -and (Read-Host 'Do you want to enter a new token? [y/N]') -match '^\s*y') { return $false }
    throw 'Run this again when NordVPN can connect.'
}

function Connect-Vpn {
    Write-Host 'On the page that opens now, choose NordVPN > Advanced settings > Get access token.'
    Write-Host 'NordVPN sends you a code by email. Then generate a 30-day token and copy it.'
    Write-Host 'First you choose a country here. Paste the token when you are asked for it. It stays hidden.'
    Start-Process 'https://my.nordaccount.com/dashboard/nordvpn/'
    Invoke-Vm 'media/set-vpn.sh'
}

function Connect-Seerr {
    $url = "http://$((Get-Vm).address):5055"
    # Seerr reports 4 until someone has signed in.
    Wait-Person 'Sign in to Seerr with Plex. When it asks for a server, stop there and leave the page open.' $url {
        try { (Get-Value (Read-Web "$url/api/v1/settings/public" | ConvertFrom-Json) 'mediaServerType') -eq 1 } catch { $false }
    }
    Invoke-Vm 'media/connect-seerr.sh'
    Write-Host 'Seerr is connected. You can close its page.'
}

function Get-Port {
    $port = Get-Value (Read-Json $settingsFile) 'port'
    if ($port) { return $port }
    return 8787
}

# The dashboard shows the release notes it was built with. It lets in only the owner in its
# settings, under the name in its settings.
function Test-Dashboard {
    $json = Read-Json $settingsFile
    foreach ($pair in (Get-TailscaleName).GetEnumerator()) {
        if ((Get-Value $json $pair.Key) -ne $pair.Value) { return $false }
    }
    $here = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'CHANGELOG.md')).Replace("`r", '')
    return (Read-Web "http://localhost:$(Get-Port)/releases.md").Replace("`r", '') -eq $here
}

function Get-TailscaleName {
    $status = Read-Tailscale 'status', '--json'
    if ((Get-Value $status 'BackendState') -ne 'Running') { return }
    $owner = Get-Value $status 'User', ([string](Get-Value $status 'Self', 'UserID')), 'LoginName'
    $pc = [string](Get-Value $status 'Self', 'DNSName')
    if (-not $owner -or -not $pc) {
        throw 'Tailscale gives this PC no name. Turn on MagicDNS at https://login.tailscale.com/admin/dns and run this again.'
    }
    return @{ owner = $owner; app_host = $pc.TrimEnd('.') }
}

function Install-Dashboard {
    if (-not (Test-Path -LiteralPath $cargo)) {
        Install-Program 'Rustlang.Rustup' 'Rust, which builds the dashboard' $cargo 'https://rustup.rs' @('--override', '-y --default-toolchain none --profile minimal')
    }
    $json = Read-Json $settingsFile
    if (-not $json) { $json = [pscustomobject]@{} }
    foreach ($pair in (Get-TailscaleName).GetEnumerator()) {
        $saved = Get-Value $json $pair.Key
        if ($saved -eq $pair.Value) { continue }
        if ($saved -and -not (Confirm-Step "$settingsFile has $saved, but Tailscale says $($pair.Value). Change it?")) { continue }
        $json | Add-Member -Force $pair.Key $pair.Value
    }
    Write-Json $settingsFile $json
    Push-Location (Join-Path $PSScriptRoot 'dashboard')
    try {
        & $cargo build --release
        if ($LASTEXITCODE -ne 0) { throw 'The dashboard could not be built. The reason is above. Run this again to carry on.' }
        & .\start-with-windows.ps1
    }
    finally { Pop-Location }
}

# What to pass on: the dashboard behind the usual port for https, and each app behind its
# own. The dashboard gives an app no link if another program has its port. That program
# must not be opened to the phone instead.
function Get-Ports([string]$Name) {
    $ports = [ordered]@{ '443' = Get-Port }
    $parts = @{}
    $state = Read-Web "http://localhost:$(Get-Port)/api/state"
    if ($state) {
        foreach ($app in ($state | ConvertFrom-Json).apps) {
            if ($app.id -in 'plex', 'books') { foreach ($part in $app.parts) { $parts[$part.name] = $part.link } }
        }
    }
    $known = @(Get-Value (Read-Json $appFile) 'parts')
    if (-not $known) { throw "$appFile lists no apps." }
    if (Test-BooksFile) { $known += @(Get-Value (Read-Json $booksFile) 'parts') }
    foreach ($part in $known) {
        if ([string]$parts[$part.name] -notmatch "^https://$([regex]::Escape($Name)):$($part.port)(/|$)") {
            throw "The dashboard does not pass on $($part.name). Another program on this PC may use port $($part.port). Restart the PC and run this again."
        }
        $ports["$($part.port)"] = $part.port
    }
    return $ports
}

# Returns the ports that are not passed on yet.
function Get-MissingPorts {
    $name = Get-TailscaleName
    if (-not $name) { throw 'Tailscale does not answer. Open it, sign in, and run this again.' }
    $name = $name.app_host
    $served = Read-Tailscale 'serve', 'status', '--json'
    if (-not $served) { throw 'Tailscale does not say what it passes on. Run this again in a minute.' }
    $missing = [ordered]@{}
    foreach ($pair in (Get-Ports $name).GetEnumerator()) {
        $site = Get-Value $served 'Web', "${name}:$($pair.Key)", 'Handlers'
        if ((Get-Value $site '/', 'Proxy') -eq "http://127.0.0.1:$($pair.Value)") { continue }
        if ($site) { throw "Tailscale already uses port $($pair.Key) for something else. See: tailscale serve status" }
        $missing[$pair.Key] = $pair.Value
    }
    return $missing
}

function Open-Phone {
    Write-Host 'Your PC gets an https:// address that only devices on your Tailscale network can open.'
    Write-Host 'Its name goes into a public list of certificates. If a link appears below, open it and allow HTTPS.'
    foreach ($pair in (Get-MissingPorts).GetEnumerator()) {
        & $tailscale serve --bg "--https=$($pair.Key)" "http://127.0.0.1:$($pair.Value)"
        if ((Get-MissingPorts).Contains($pair.Key)) {
            throw "Tailscale did not pass on port $($pair.Key). Turn on HTTPS certificates at https://login.tailscale.com/admin/dns and run this again."
        }
    }
}

# A step's test answers yes or no. If it cannot tell, it stops the script, because doing a
# step again can replace a login or a VPN that works.
$steps = @(
    @{ Name = 'VMware Workstation'; Done = { [bool](Find-Workstation) }; Do = { Install-VMware } }
    @{ Name = 'Tailscale'; Done = { Test-Path -LiteralPath $tailscale }
        Do = { Install-Program 'Tailscale.Tailscale' 'Tailscale' $tailscale 'https://tailscale.com/download' } }
    @{ Name = 'Tailscale sign-in'; Done = { [bool](Get-TailscaleName) }; Do = { & $tailscale up } }
    @{ Name = 'Virtual machine with Plex'; Done = { (Read-Vm 'cat /var/lib/plex-setup-result').Text -eq 'ok' }; Do = { New-Vm } }
    @{ Name = 'Media apps'; Done = { Test-Installed 'media' 'vpn' }; Do = { Install-Folder 'media' (Get-TimeZoneName) } }
    @{ Name = 'One login for the media apps'; Done = { Test-Logins }; Do = { Invoke-Vm 'media/set-logins.sh' } }
    @{ Name = 'Plex sign-in'; Done = { Test-PlexClaimed }
        Do = { Wait-Person 'Sign in to Plex and give the server a name. Skip adding libraries.' "http://$((Get-Vm).address):32400/web" { Test-PlexClaimed } } }
    @{ Name = 'Plex libraries'; Done = { (Read-Vm 'media/add-libraries.sh --check').Code -eq 0 }; Do = { Invoke-Vm 'media/add-libraries.sh' } }
    @{ Name = 'NordVPN'; Done = { Test-Vpn }; Do = { Connect-Vpn } }
    @{ Name = 'Test of the VPN lock'; Done = { Test-Vm 'cd media && sha256sum --status -c config/.vpn-tested' }
        Do = { Invoke-Vm 'media/check-vpn.sh --drop' } }
    @{ Name = 'Seerr'; Done = { Test-Vm 'media/connect-seerr.sh --check' }; Do = { Connect-Seerr } }
    @{ Name = 'Dashboard'; Done = { Test-Dashboard }; Do = { Install-Dashboard } }
    if ($Books -or (Test-BooksFile)) { @{ Name = 'Books'; Done = { Test-Books }; Do = { Install-Books } } }
    @{ Name = 'Access from your phone'; Done = { (Get-MissingPorts).Count -eq 0 }; Do = { Open-Phone } }
)

# Another script can load the functions above without running anything.
if ($MyInvocation.InvocationName -eq '.') { return }

# Not every version of Windows has this.
$control = Get-Command Get-MpComputerStatus -ErrorAction Ignore
if ($control -and (Get-Value (Get-MpComputerStatus -ErrorAction Ignore) 'SmartAppControlState') -eq 'On') {
    Stop-Setup 'Smart App Control is on. It can block the dashboard, which this script builds on your PC. The README says more.'
}

try {
    foreach ($step in $steps) {
        # Without the step before it, a test cannot tell anything, so the first one that is
        # missing ends the list.
        if (& $step.Done) { Write-Host "done     $($step.Name)"; continue }
        if ($CheckOnly) { Write-Host "missing  $($step.Name)`nRun this without -CheckOnly to carry on from there."; return }
        Write-Host "`n$($step.Name)"
        & $step.Do
        if (-not (& $step.Done)) { throw "$($step.Name): this did not finish. Run this again to carry on." }
    }
}
catch { Stop-Setup $_.Exception.Message }
if ($CheckOnly) { Write-Host 'Everything is set up.'; return }

Write-Host @"

Your home lab is ready: http://localhost:$(Get-Port)

Two things are left for you:
  - Choose where Prowlarr searches: http://$((Get-Vm).address):9696
  - On your phone, install Tailscale and sign in with the same account. Then open
    https://$((Get-TailscaleName).app_host)

The PC has to stay awake for the home lab to work. See Settings > System > Power.
"@
