# Load only the functions. Never install a shortcut or stop a real program.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$path = (Resolve-Path "$PSScriptRoot\..\start-with-windows.ps1").Path
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
foreach ($part in $ast.EndBlock.Statements) {
    if ($part -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($part.Extent.Text))
    }
}

function Get-Process { return $copies }
function Invoke-WebRequest($Url) {
    if ($Url -ne 'http://127.0.0.1:9001/') { throw "Wrong address $Url" }
    $fake.Attempts++
    if ($fake.OldBuild) { return @{ StatusCode = 200; Content = '<body>Home lab</body>' } }
    if ($fake.Attempts -eq 1) { throw 'Not listening yet' }
    if ($fake.Attempts -eq 2) { return @{ StatusCode = 200; Content = 'data-pid="123"' } }
    return @{ StatusCode = 200; Content = 'data-pid="42"' }
}

function Expect-Error([scriptblock]$Action, [string]$Reason) {
    try { & $Action }
    catch {
        if ($_.Exception.Message -match $Reason) { return }
        throw
    }
    throw "Expected an error about $Reason"
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("dashboard test " + [guid]::NewGuid())
$null = New-Item -ItemType Directory -Path $root
try {
    $copies = foreach ($place in 'bin','target\release','another\target\release') {
        $copy = [pscustomobject]@{ Path = "$root\$place\homelab-dashboard.exe"; Killed = $false; Waited = $false }
        $copy | Add-Member ScriptMethod Kill { $this.Killed = $true }
        $copy | Add-Member ScriptMethod WaitForExit { $this.Waited = $true }
        $copy
    }
    Stop-Dashboard $copies[0].Path $copies[1].Path
    foreach ($copy in $copies) {
        $expected = $copy -ne $copies[2]
        if ($copy.Killed -ne $expected -or $copy.Waited -ne $expected) { throw "Wrong process: $($copy.Path)" }
    }

    $file = "$root\dashboard.json"
    [IO.File]::WriteAllText($file, '{}')
    if ((Get-DashboardPort $file) -ne 8787) { throw 'Wrong default port' }
    [IO.File]::WriteAllText($file, '{"port":9001}')
    if ((Get-DashboardPort $file) -ne 9001) { throw 'Wrong configured port' }
    [IO.File]::WriteAllText($file, '{"port":"bad"}')
    Expect-Error { Get-DashboardPort $file } 'port'
    foreach ($invalid in '{"owner":"me@example.com","app_host":"my-pc.example.ts.net",}', '{"owner":"me" "port":9001}') {
        [IO.File]::WriteAllText($file, $invalid)
        Expect-Error { Get-DashboardPort $file } "^$([regex]::Escape($file)) is not valid JSON"
    }
    [IO.File]::WriteAllText($file, '')
    Expect-Error { Get-DashboardPort $file } 'dashboard\.json'

    $log = "$root\dashboard-error.txt"
    [IO.File]::WriteAllText($log, 'Old reason')
    [IO.File]::SetLastWriteTimeUtc($log, [datetime]::UtcNow.AddDays(-1))
    $previous = [IO.File]::GetLastWriteTimeUtc($log)
    $fake = @{ Id = 42; HasExited = $false; ExitCode = 1; Attempts = 0; OldBuild = $false }
    $clock = @{ Elapsed = @{ TotalSeconds = 0 } }
    $fake | Add-Member ScriptMethod WaitForExit { $clock.Elapsed.TotalSeconds++; return $this.HasExited }
    Wait-Dashboard $fake 9001 $log $previous
    if ($fake.Attempts -ne 3) { throw 'Accepted an answer from the wrong process' }
    $fake.OldBuild = $true
    Expect-Error { Wait-Dashboard $fake 9001 $log $previous $clock } 'answered without a process ID.*older build.*still running.*cargo build --release'
    $fake.HasExited = $true
    Expect-Error { Wait-Dashboard $fake 9001 $log $previous } 'exited with code 1'
    [IO.File]::WriteAllText($log, 'Port is in use')
    Expect-Error { Wait-Dashboard $fake 9001 $log $previous } 'Port is in use'
    'Dashboard startup checks passed.'
}
finally {
    Remove-Item -LiteralPath $file, $log -Force -ErrorAction Ignore
    [IO.Directory]::Delete($root)
}
