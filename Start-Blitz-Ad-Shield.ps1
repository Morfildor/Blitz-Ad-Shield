# Start Blitz Ad Shield, installing a downloaded update before the tray is opened.
# This bootstrap runs hidden through Launch-Blitz-Ad-Shield.vbs.
[CmdletBinding()]
param(
    [string]$BlitzPath = "$env:LOCALAPPDATA\Programs\Blitz\Blitz.exe",
    [switch]$NoAutoStart,
    [int]$WaitForPid = 0
)

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$logDir = Join-Path $env:LOCALAPPDATA 'BlitzAdShield\Logs'
[void][IO.Directory]::CreateDirectory($logDir)
$updateLog = Join-Path $logDir 'updater.log'
$powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

# Older versions wrote this log as UTF-16. Start it again rather than mix encodings.
try {
    if (Test-Path -LiteralPath $updateLog -PathType Leaf) {
        $stream = [IO.File]::OpenRead($updateLog)
        try { $first = $stream.ReadByte(); $second = $stream.ReadByte() } finally { $stream.Dispose() }
        if ($first -eq 0xFF -and $second -eq 0xFE) { Remove-Item -LiteralPath $updateLog -Force }
    }
} catch { }

function Write-UpdateLog {
    param([Parameter(ValueFromPipeline = $true)]$Line)
    process {
        try { ("{0} {1}" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Line) | Out-File -LiteralPath $updateLog -Append -Encoding utf8 } catch { }
    }
}

# The tray can hand off a pending update to this helper when Blitz exits.
# Wait for the old tray to release its mutex before replacing the application files.
if ($WaitForPid -gt 0) {
    try {
        $oldTray = [Diagnostics.Process]::GetProcessById($WaitForPid)
        if (-not $oldTray.WaitForExit(30000)) {
            "Auto-install skipped: tray process $WaitForPid did not stop." | Write-UpdateLog
            exit 1
        }
    }
    catch [ArgumentException] {
        # The original tray process already exited, which is fine.
    }
    catch {
        ("Auto-install wait failed: " + $_.Exception.Message) | Write-UpdateLog
        exit 1
    }
}

$updater = Join-Path $root 'Update-Blitz-Ad-Shield.ps1'
if (Test-Path -LiteralPath $updater -PathType Leaf) {
    try {
        # Only installs an update that is already downloaded, so startup never waits on the
        # network. The tray checks for new versions in the background once it is running.
        & $updater -Mode Install -InstallDir $root *>&1 | Write-UpdateLog
    }
    catch {
        ("Update install skipped: " + $_.Exception.Message) | Write-UpdateLog
    }
}

$tray = Join-Path $root 'Blitz-Ad-Shield-Tray.ps1'
if (-not (Test-Path -LiteralPath $tray -PathType Leaf)) { exit 1 }
$arguments = '-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -BlitzPath "{1}"' -f $tray, $BlitzPath
if ($NoAutoStart) { $arguments += ' -NoAutoStart' }
Start-Process -FilePath $powershell -ArgumentList $arguments -WindowStyle Hidden | Out-Null
