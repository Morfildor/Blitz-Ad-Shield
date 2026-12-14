# Offline tests for the tray's helpers. No Blitz, network, or admin rights needed.
# Run with Windows PowerShell 5.1:  powershell -NoProfile -File tests\Test-Tray.ps1
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
# Dot-sourcing defines the tray's functions without opening the tray itself.
. (Join-Path $root 'Blitz-Ad-Shield-Tray.ps1')

$script:Failed = 0
function Assert-That([bool]$Condition, [string]$Name) {
    if ($Condition) { Write-Host "  ok   $Name" }
    else { Write-Host "  FAIL $Name" -ForegroundColor Red; $script:Failed++ }
}
function Get-Kind([string]$Line) {
    $entry = ConvertFrom-WorkerLine -Line $Line
    if ($null -eq $entry) { return '' }
    return [string]$entry.Kind
}

Write-Host 'Worker status lines'
# The tray follows the worker by reading its log, so both must use the same wording.
$worker = Get-Content -LiteralPath (Join-Path $root 'Blitz-Ad-Shield.ps1') -Raw
$lines = @(
    @{ Text = 'Connected to Blitz. Ad blocking is on.'; Kind = 'connected' },
    @{ Text = 'Reconnected to Blitz. Ad blocking is on.'; Kind = 'connected' },
    @{ Text = 'Reconnecting to Blitz...'; Kind = 'reconnecting' },
    @{ Text = 'Reconnecting to Blitz: restarting it through Shield so ads stay blocked...'; Kind = 'updating' },
    @{ Text = 'Blitz closed its connection. Checking whether it quit or is restarting...'; Kind = 'closing' }
)
foreach ($line in $lines) {
    Assert-That ($worker.Contains($line.Text)) "worker still prints: $($line.Text)"
    Assert-That ((Get-Kind ('12:34:56 ' + $line.Text)) -eq $line.Kind) "tray reads it as $($line.Kind)"
}
Assert-That ($worker.Contains('Blocked $($script:BlocksObserved) ad requests so far.') -or $worker -match 'Blocked .+ ad requests so far\.') 'worker still prints the running block count'
Assert-That ($worker -match 'Session ended\. Blocked ') 'worker still prints the session total'
Assert-That ($worker.Contains('Falling back to the local TCP debugging port')) 'worker still announces the port fallback'

$entry = ConvertFrom-WorkerLine -Line '12:00:15 Blocked 42 ad requests so far.'
Assert-That ($entry.Kind -eq 'blocked' -and $entry.Count -eq 42) 'reads the running block count'
$entry = ConvertFrom-WorkerLine -Line '12:09:00 Session ended. Blocked 1 ad request.'
Assert-That ($entry.Kind -eq 'blocked' -and $entry.Count -eq 1) 'reads the session total'
Assert-That ((Get-Kind 'WARNING: Falling back to the local TCP debugging port for this session.') -eq 'port') 'notices the port fallback'
Assert-That ((Get-Kind 'Connected to Blitz. Ad blocking is on.') -eq 'connected') 'works without a time prefix'
Assert-That ((Get-Kind '12:00:00 Blitz window attached. Ad blocking is active.') -eq '') 'ignores other lines'
Assert-That ((Get-Kind '') -eq '') 'ignores empty lines'

Write-Host 'Block count wording'
Assert-That ((Format-BlockedCount 1) -eq '1 ad request blocked') 'singular'
Assert-That ((Format-BlockedCount 0) -eq '0 ad requests blocked') 'zero'
Assert-That ((Format-BlockedCount 1284) -eq ('{0:N0} ad requests blocked' -f 1284)) 'thousands separator'

Write-Host 'Log clean-up'
$dir = Join-Path ([IO.Path]::GetTempPath()) ('shield-tray-test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($dir)
try {
    foreach ($i in 1..6) {
        $stamp = '2026010{0}-120000' -f $i
        Set-Content -LiteralPath (Join-Path $dir "shield-$stamp.log") -Value 'x'
        Set-Content -LiteralPath (Join-Path $dir "shield-$stamp-errors.log") -Value 'x'
    }
    Set-Content -LiteralPath (Join-Path $dir 'tray.log') -Value 'small'
    [IO.File]::WriteAllBytes((Join-Path $dir 'updater.log'), (New-Object byte[] 300000))
    Set-Content -LiteralPath (Join-Path $dir 'notes.txt') -Value 'not a Shield log'

    Remove-OldLogs -Directory $dir -KeepSessions 2 -MaxAgeDays 30
    $left = @(Get-ChildItem -LiteralPath $dir -Filter 'shield-*.log' | Sort-Object Name | ForEach-Object { $_.Name })
    Assert-That ($left.Count -eq 4) 'keeps two sessions (log and error log each)'
    Assert-That (@($left | Where-Object { $_ -notmatch '^shield-2026010[56]-' }).Count -eq 0) 'keeps the newest sessions'
    Assert-That (Test-Path -LiteralPath (Join-Path $dir 'tray.log')) 'keeps a small tray log'
    Assert-That (-not (Test-Path -LiteralPath (Join-Path $dir 'updater.log'))) 'drops an oversized updater log'
    Assert-That (Test-Path -LiteralPath (Join-Path $dir 'notes.txt')) 'leaves other files alone'

    (Get-Item -LiteralPath (Join-Path $dir 'shield-20260106-120000.log')).LastWriteTime = (Get-Date).AddDays(-40)
    Remove-OldLogs -Directory $dir -KeepSessions 15 -MaxAgeDays 30
    Assert-That (-not (Test-Path -LiteralPath (Join-Path $dir 'shield-20260106-120000.log'))) 'drops logs older than the age limit'
    Remove-OldLogs -Directory (Join-Path $dir 'missing')
    Assert-That $true 'a missing folder is not an error'
}
finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host 'Script files'
# Windows PowerShell 5.1 reads a script without a byte-order mark as ANSI, so keep them ASCII.
foreach ($name in @('Blitz-Ad-Shield.ps1', 'Blitz-Ad-Shield-Tray.ps1', 'Start-Blitz-Ad-Shield.ps1', 'Update-Blitz-Ad-Shield.ps1')) {
    $bytes = [IO.File]::ReadAllBytes((Join-Path $root $name))
    $bad = @($bytes | Where-Object { $_ -gt 127 }).Count
    Assert-That ($bad -eq 0) "$name is ASCII only"
}

if ($script:Failed -gt 0) { Write-Host "$($script:Failed) check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.'
