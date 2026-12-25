<#
.SYNOPSIS
Installs the dashboard and starts it whenever you sign in to Windows.

.DESCRIPTION
Copies the built program to %USERPROFILE%\.homelab\bin, so that rebuilding it does
not get in the way, and adds a shortcut to your Startup folder. Run it again after
a rebuild to update. You can also switch it off in Task Manager > Startup apps.

.PARAMETER Remove
Removes the shortcut. The program and its settings stay.
#>
param([switch]$Remove)

$ErrorActionPreference = 'Stop'

function Stop-Dashboard([string]$Installed, [string]$Built) {
    Get-Process 'homelab-dashboard' -ErrorAction Ignore | Where-Object {
        $_.Path -eq $Installed -or $_.Path -eq $Built
    } | ForEach-Object {
        $_.Kill()
        $_.WaitForExit()
    }
}

function Get-DashboardPort([string]$Settings) {
    $text = Get-Content -LiteralPath $Settings -Raw -Encoding UTF8
    try { $config = $text | ConvertFrom-Json }
    catch { throw "$Settings is not valid JSON. $($_.Exception.Message)" }
    if ($null -eq $config) { throw "Expected a JSON object in $Settings." }
    if ($config.PSObject.Properties['port']) {
        if (($config.port -isnot [int] -and $config.port -isnot [long]) -or
            $config.port -lt 1 -or $config.port -gt 65535) {
            throw "Set port in $Settings to a number from 1 to 65535."
        }
        return $config.port
    }
    return 8787
}

function Wait-Dashboard($Process, [int]$Port, [string]$ErrorFile, [datetime]$PreviousWrite,
                        $Timer = [Diagnostics.Stopwatch]::StartNew()) {
    $url = "http://127.0.0.1:$Port/"
    $missingPid = $false
    while (-not $Process.HasExited -and $Timer.Elapsed.TotalSeconds -lt 20) {
        try {
            $page = Invoke-WebRequest $url -UseBasicParsing -MaximumRedirection 0 -TimeoutSec 1
            # A different dashboard may still own the port while this one starts.
            if ($page.StatusCode -eq 200) {
                $missingPid = -not $page.Content.Contains('data-pid=')
                if ($page.Content.Contains(('data-pid="{0}"' -f $Process.Id)) -and
                    -not $Process.HasExited -and $Timer.Elapsed.TotalSeconds -lt 20) { return }
            }
        }
        catch { Write-Verbose $_.Exception.Message }
        if (-not $Process.HasExited) { $null = $Process.WaitForExit(200) }
    }
    if ((Test-Path -LiteralPath $ErrorFile) -and [IO.File]::GetLastWriteTimeUtc($ErrorFile) -ne $PreviousWrite) {
        throw [IO.File]::ReadAllText($ErrorFile)
    }
    if ($Process.HasExited) { throw "The dashboard exited with code $($Process.ExitCode) before answering at $url." }
    if ($missingPid) {
        throw "The page at $url answered without a process ID. This can happen with an older build. The copy we started is still running. Run cargo build --release in the dashboard folder, then run this script again."
    }
    throw "The new dashboard did not answer at $url within 20 seconds."
}

$shortcut = Join-Path ([Environment]::GetFolderPath('Startup')) 'Home lab dashboard.lnk'
if ($Remove) {
    Remove-Item -LiteralPath $shortcut -ErrorAction Ignore
    Write-Host 'The dashboard no longer starts with Windows.'
    return
}

$built = Join-Path $PSScriptRoot 'target\release\homelab-dashboard.exe'
if (-not (Test-Path -LiteralPath $built)) { throw 'Build the dashboard first: cargo build --release' }
$settings = if ($env:HOMELAB_DIR) { $env:HOMELAB_DIR } else { Join-Path $env:USERPROFILE '.homelab' }
$port = Get-DashboardPort (Join-Path $settings 'dashboard.json')
$errorFile = Join-Path $settings 'dashboard-error.txt'
$folder = Join-Path $env:USERPROFILE '.homelab\bin'
$program = Join-Path $folder 'homelab-dashboard.exe'
$null = New-Item -ItemType Directory -Force -Path $folder

Stop-Dashboard $program $built
Copy-Item -LiteralPath $built -Destination $program -Force

$previous = [IO.File]::GetLastWriteTimeUtc($errorFile)
$process = Start-Process -FilePath $program -WorkingDirectory $folder -WindowStyle Hidden -PassThru
Wait-Dashboard $process $port $errorFile $previous

$link = (New-Object -ComObject WScript.Shell).CreateShortcut($shortcut)
$link.TargetPath = $program
$link.WorkingDirectory = $folder
$link.Description = 'Home lab dashboard'
$link.Save()

Write-Host "Installed. Starts with Windows from: $shortcut"
