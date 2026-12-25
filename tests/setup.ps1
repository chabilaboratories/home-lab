# Tests what setup.ps1 decides, with stand-ins for Tailscale, the dashboard and the VM.
#
#   powershell -ExecutionPolicy Bypass -File tests\setup.ps1
. (Join-Path $PSScriptRoot '..\setup.ps1')

$failed = 0
function Check($ok, $what) {
    if ($ok) { Write-Host "ok    $what" } else { Write-Host "WRONG $what"; $script:failed++ }
}
function Try-It([scriptblock]$b) { try { & $b } catch { "stopped: $($_.Exception.Message.Split("`n")[0])" } }

# Access from your phone
function Get-TailscaleName { @{ owner = 'a@example.com'; app_host = 'pc.example.ts.net' } }
function Get-Port { 8787 }
$script:served = [pscustomobject]@{}
function Read-Tailscale { $script:served }
$script:appParts = @(@{ name = 'Plex'; port = 32400 }, @{ name = 'Seerr'; port = 5055 })
function Read-Json { [pscustomobject]@{ parts = $script:appParts | % { [pscustomobject]$_ } } }
$good = '{"apps":[{"id":"plex","parts":[{"name":"Plex","link":"https://pc.example.ts.net:32400/web/index.html"},{"name":"Seerr","link":"https://pc.example.ts.net:5055"}]}]}'
$script:web = $good; function Read-Web { $script:web }
Check (((Try-It { Get-MissingPorts }).Keys -join ',') -eq '443,32400,5055') 'nothing passed on yet: all three missing'
$script:served = '{"Web":{"pc.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8787"}}},"pc.example.ts.net:32400":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:32400"}}},"pc.example.ts.net:5055":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:5055"}}}}}' | ConvertFrom-Json
Check ((Try-It { (Get-MissingPorts).Count }) -eq 0) 'all passed on: done'
$script:web = '{"apps":[]}'; Check ((Try-It { Get-MissingPorts }) -like 'stopped: The dashboard does not pass on Plex*') 'empty app list'
$script:web = '{"apps":[{"id":"plex","error":"x","parts":[]}]}'; Check ((Try-It { Get-MissingPorts }) -like 'stopped: The dashboard does not pass on Plex*') 'broken app file'
$script:web = $good.Replace('pc.example', 'old.example'); Check ((Try-It { Get-MissingPorts }) -like 'stopped*') 'links with an old name'
$script:web = $good.Replace('"https://pc.example.ts.net:5055"', 'null'); Check ((Try-It { Get-MissingPorts }) -like 'stopped*Seerr*5055*') 'port in use by another program'
$script:web = ''; Check ((Try-It { Get-MissingPorts }) -like 'stopped*') 'dashboard is off'
$script:web = $good; $script:served = '{"Web":{"pc.example.ts.net:5055":{"Handlers":{"/files":{"Path":"C:\\\\x"}}}}}' | ConvertFrom-Json
Check ((Try-It { Get-MissingPorts }) -like 'stopped: Tailscale already uses port 5055*') 'port used for something else'
# Books is there only on some PCs, and a person can have an app of that name
$booksFile = 'books.json'
$script:web = $good.Replace(']}]}', ']},{"id":"books","parts":[{"name":"Find books","link":"https://pc.example.ts.net:8083/app/find-books"},{"name":"Library","link":"https://pc.example.ts.net:8083/app/"}]}]}')
$script:card = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\dashboard\apps\books.json')) | ConvertFrom-Json
function Read-Json($File) {
    if ($File -eq $booksFile) { return $script:card }
    [pscustomobject]@{ parts = $script:appParts | ForEach-Object { [pscustomobject]$_ } }
}
$script:served = [pscustomobject]@{}
Check (((Try-It { Get-MissingPorts }).Keys -join ',') -eq '443,32400,5055,8083') 'with Books: four missing'
Check (Test-BooksFile) 'the card of this project is recognised'
[array]::Reverse($script:card.parts)
Check (Test-BooksFile) 'also with the library first'
# An update leaves the card as it is, because a person may have changed it
$script:added = 0
function Install-Folder {}
function Add-App { $script:added++ }
$booksFile = $PSCommandPath; Try-It { Install-Books }
Check ($script:added -eq 0) 'an update keeps the card'
$booksFile = "$PSCommandPath.missing"; Try-It { Install-Books }
Check ($script:added -eq 1) 'a first install adds it'
$booksFile = 'books.json'
$script:card = '{"parts":[{"name":"Mine","port":9999,"open":"/"}]}' | ConvertFrom-Json
Check (-not (Test-BooksFile)) 'an app of the same name is not'
Check (((Try-It { Get-MissingPorts }).Keys -join ',') -eq '443,32400,5055') 'and its port is left alone'
$script:card = $null
Check (-not (Test-BooksFile)) 'no Books at all'
$script:served = $null; Check ((Try-It { Get-MissingPorts }) -like 'stopped: Tailscale does not say*') 'Tailscale gives no answer'

# The VPN and the logins
$script:codes = @{}
function Read-Vm([string]$Command) {
    foreach ($word in $script:codes.Keys) { if ($Command -like "*$word*") { return $script:codes[$word] } }
    return @{ Code = 255; Text = '' }
}
function Start-Sleep {}
$script:answer = ''; function Read-Host { $script:answer }
$script:codes = @{ 'placeholder' = @{ Code = 0; Text = '' } }; Check ((Try-It { Test-Vpn }) -eq $false) 'VPN with a placeholder: ask for a token'
$script:codes = @{ 'placeholder' = @{ Code = 1; Text = '' }; 'status.sh' = @{ Code = 0; Text = '{"vpn":"healthy"}' } }; Check ((Try-It { Test-Vpn }) -eq $true) 'VPN works'
foreach ($s in 'unhealthy', 'starting') { $script:codes['status.sh'] = @{ Code = 0; Text = "{`"vpn`":`"$s`"}" }; Check ((Try-It { Test-Vpn }) -like 'stopped: Run this again when NordVPN*') "VPN set up but ${s}: no new token" }
$script:codes['status.sh'] = @{ Code = 0; Text = '{"vpn":"unknown"}' }; Check ((Try-It { Test-Vpn }) -like 'stopped: The VM does not say*') 'VPN status is unknown'
$script:codes['status.sh'] = @{ Code = 0; Text = '{"vpn":"unhealthy"}' }
$script:answer = 'y'; Check ((Try-It { Test-Vpn }) -eq $false) 'VPN set up but dead, and the person wants a new token'
$script:codes['status.sh'] = @{ Code = 255; Text = '{"vpn":"healthy"}' }; Check ((Try-It { Test-Vpn }) -like 'stopped: The VM does not say*') 'VPN status cannot be read'
$script:codes = @{}; Check ((Try-It { Test-Vpn }) -like 'stopped: The VM gives no clear answer*') 'VM does not answer'
Check ((Try-It { Test-Logins }) -like 'stopped*') 'logins: VM does not answer'

# Books needs its gate as well as the app
$script:containers = @()
function Read-Vm([string]$Command) {
    # Plays the shell on the VM: the first part that finds nothing ends the line.
    foreach ($part in $Command -split ' && ') {
        if ($part -match 'status running (\w+) ' -and $script:containers -notcontains $Matches[1]) { return @{ Code = 1; Text = '' } }
    }
    return @{ Code = 0; Text = $script:record }
}
$script:record = (Get-Scripts 'books' | ForEach-Object {
        $file = Join-Path $env:TEMP "books-$([guid]::NewGuid().ToString('N'))"
        [IO.File]::WriteAllText($file, [IO.File]::ReadAllText($_.FullName).Replace("`r", ''))
        "$((Get-FileHash -LiteralPath $file).Hash.ToLower())  $($_.Name)"
        Remove-Item -LiteralPath $file
    }) -join "`n"
foreach ($case in @(@('books', 'gate'), $true), @(@('books'), $false), @(@('gate'), $false), @(@(), $false)) {
    $script:containers = $case[0]
    Check ((Try-It { Test-Installed 'books' 'books', 'gate' }) -eq $case[1]) "Books with only these running: $($case[0] -join ', ')"
}

if ($failed) { throw "$failed checks failed." }
Write-Host 'Setup checks passed.'
