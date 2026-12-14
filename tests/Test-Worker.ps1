# Offline tests for the worker's message handling. No Blitz, network, or admin rights needed.
# Run with Windows PowerShell 5.1:  powershell -NoProfile -File tests\Test-Worker.ps1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'Blitz-Ad-Shield.ps1')

# Record commands instead of sending them over a socket.
$script:Sent = New-Object 'System.Collections.Generic.List[object]'
function Send-CdpCommand {
    param([string]$Method, [hashtable]$Params = @{}, [string]$SessionId = '')
    $script:Sequence++
    $script:Sent.Add([pscustomobject]@{ Method = $Method; Session = $SessionId; Params = $Params; Id = $script:Sequence })
    if ($script:ThrowOn -and $Method -eq $script:ThrowOn) { throw 'simulated send failure' }
}
$script:ThrowOn = ''

$script:Failed = 0
function Assert-That([bool]$Condition, [string]$Name) {
    if ($Condition) { Write-Host "  ok   $Name" }
    else { Write-Host "  FAIL $Name" -ForegroundColor Red; $script:Failed++ }
}
function Reset-Run {
    $script:Sent.Clear(); $script:PagesAttached = 0; $script:BlocksObserved = 0; $script:Sequence = 0
    $script:CommandNames.Clear(); $script:FetchPending.Clear(); $script:FetchFallbackWarned = $false
}
function Get-Methods { @($script:Sent | ForEach-Object { $_.Method }) }
function New-Attach([string]$Type, [bool]$Waiting, [string]$Session = 'S1') {
    $w = if ($Waiting) { 'true' } else { 'false' }
    '{"method":"Target.attachedToTarget","params":{"sessionId":"' + $Session + '","targetInfo":{"targetId":"T","type":"' + $Type + '","url":"https://example.test/"},"waitingForDebugger":' + $w + '}}'
}

Write-Host 'Paused page'
Reset-Run
Invoke-CdpMessage -Raw (New-Attach 'page' $true)
$m = Get-Methods
Assert-That ($m[0] -eq 'Target.setAutoAttach') 'enables nested auto-attach first'
Assert-That ($m -contains 'Fetch.enable') 'intercepts ad requests'
$fetch = @($script:Sent | Where-Object { $_.Method -eq 'Fetch.enable' })[0]
Assert-That (@($fetch.Params['patterns']).Count -eq $BlockedUrlPatterns.Count -and $fetch.Params['patterns'][0]['urlPattern'] -eq $BlockedUrlPatterns[0]) 'every block pattern is intercepted'
Assert-That ($m -notcontains 'Network.enable') 'does not ask Chromium to report every request'
Assert-That ($m -contains 'Page.addScriptToEvaluateOnNewDocument') 'registers the cosmetic script'
Assert-That ($m -notcontains 'Runtime.evaluate') 'does not evaluate on a paused page'
Assert-That ($m[-1] -eq 'Runtime.runIfWaitingForDebugger') 'resumes the page last'
Assert-That ($script:Sent[0].Params['waitForDebuggerOnStart'] -eq $true) 'children are paused until configured'

Write-Host 'Already-loaded page'
Reset-Run
Invoke-CdpMessage -Raw (New-Attach 'page' $false)
$m = Get-Methods
Assert-That ($m -contains 'Runtime.evaluate') 'evaluates the cosmetic script immediately'
Assert-That ($m -notcontains 'Runtime.runIfWaitingForDebugger') 'does not resume what is not paused'

Write-Host 'Iframe and other targets'
Reset-Run
Invoke-CdpMessage -Raw (New-Attach 'iframe' $true)
$m = Get-Methods
Assert-That ($m -contains 'Fetch.enable') 'blocks inside iframes'
Assert-That ($m -notcontains 'Page.addScriptToEvaluateOnNewDocument') 'no cosmetic script in iframes'
Assert-That ($m[-1] -eq 'Runtime.runIfWaitingForDebugger') 'iframe is resumed'
Reset-Run
Invoke-CdpMessage -Raw (New-Attach 'service_worker' $true)
Assert-That (((Get-Methods) -join ',') -eq 'Runtime.runIfWaitingForDebugger') 'paused workers are resumed and otherwise untouched'

Write-Host 'Failure still releases a paused target'
Reset-Run
$script:ThrowOn = 'Fetch.enable'
try { Invoke-CdpMessage -Raw (New-Attach 'page' $true) } catch { }
$script:ThrowOn = ''
Assert-That ((Get-Methods)[-1] -eq 'Runtime.runIfWaitingForDebugger') 'resume is sent even if setup throws'

Write-Host 'Cosmetic opt-out'
Reset-Run
$NoCosmetic = [switch]$true
Invoke-CdpMessage -Raw (New-Attach 'page' $false)
Assert-That ((Get-Methods) -notcontains 'Page.addScriptToEvaluateOnNewDocument') '-NoCosmetic skips the script'
$NoCosmetic = [switch]$false

Write-Host 'Legacy attach'
Reset-Run
$LegacyAttach = [switch]$true
Invoke-CdpMessage -Raw (New-Attach 'page' $false)
Assert-That ($script:Sent[0].Params['waitForDebuggerOnStart'] -eq $false) '-LegacyAttach does not pause children'
$LegacyAttach = [switch]$false

Write-Host 'Noise and counters'
Reset-Run
Invoke-CdpMessage -Raw '{"method":"Network.requestWillBeSent","params":{"requestId":"1","request":{"url":"https://a.test/x"}},"sessionId":"S1"}'
Assert-That ($script:Sent.Count -eq 0) 'ordinary network events cause no commands'
Invoke-CdpMessage -Raw '{"method":"Network.loadingFailed","params":{"requestId":"1","errorText":"net::ERR_BLOCKED_BY_CLIENT","blockedReason":"inspector"},"sessionId":"S1"}'
Invoke-CdpMessage -Raw '{"method":"Network.loadingFailed","params":{"requestId":"2","errorText":"net::ERR_ABORTED"},"sessionId":"S1"}'
Assert-That ($script:BlocksObserved -eq 1) 'only blocked requests are counted'

Write-Host 'Intercepted ad requests'
Reset-Run
Invoke-CdpMessage -Raw '{"method":"Fetch.requestPaused","params":{"requestId":"interception-job-7.0","request":{"url":"https://securepubads.g.doubleclick.net/tag/js/gpt.js","method":"GET","headers":{"Referer":"https://blitz.gg/"}},"frameId":"F","resourceType":"Script"},"sessionId":"S9"}'
Assert-That ($script:Sent.Count -eq 1 -and $script:Sent[0].Method -eq 'Fetch.failRequest') 'a paused ad request is failed'
Assert-That ($script:Sent[0].Params['requestId'] -eq 'interception-job-7.0' -and $script:Sent[0].Session -eq 'S9') 'with its own request id and session'
Assert-That ($script:Sent[0].Params['errorReason'] -eq 'BlockedByClient') 'as blocked by the client'
Assert-That ($script:BlocksObserved -eq 1) 'and counted'
Reset-Run
Invoke-CdpMessage -Raw '{"method":"Fetch.requestPaused","sessionId":"S3","params":{"request":{"url":"https://x.adnxs.com/a?sessionId=\"S0\"}"},"requestId":"job-2"}}'
Assert-That ($script:Sent.Count -eq 1 -and $script:Sent[0].Params['requestId'] -eq 'job-2' -and $script:Sent[0].Session -eq 'S3') 'an unusual field order is still answered correctly'

Write-Host 'Interception fallback'
Reset-Run
Invoke-CdpMessage -Raw (New-Attach 'page' $true 'S5')
$fetchId = @($script:Sent | Where-Object { $_.Method -eq 'Fetch.enable' })[0].Id
$script:Sent.Clear()
$warnings = @()
Invoke-CdpMessage -Raw ('{"id":' + $fetchId + ',"error":{"code":-32601,"message":"''Fetch.enable'' wasn''t found"},"sessionId":"S5"}') -WarningVariable warnings -WarningAction SilentlyContinue
Assert-That (((Get-Methods) -join ',') -eq 'Network.enable,Network.setBlockedURLs' -and $script:Sent[0].Session -eq 'S5') 'falls back to the older blocking when interception is unavailable'
Assert-That (@($warnings).Count -eq 1) 'and says so once'
Reset-Run
Invoke-CdpMessage -Raw (New-Attach 'page' $true 'S6')
$fetchId = @($script:Sent | Where-Object { $_.Method -eq 'Fetch.enable' })[0].Id
$script:Sent.Clear()
$warnings = @()
Invoke-CdpMessage -Raw ('{"id":' + $fetchId + ',"error":{"code":-32001,"message":"Session with given id not found."}}') -WarningVariable warnings -WarningAction SilentlyContinue
Assert-That ($script:Sent.Count -eq 0 -and @($warnings).Count -eq 0) 'a target that closed early is ignored quietly'
Reset-Run
Invoke-CdpMessage -Raw (New-Attach 'page' $true 'S7')
$fetchId = @($script:Sent | Where-Object { $_.Method -eq 'Fetch.enable' })[0].Id
Invoke-CdpMessage -Raw ('{"id":' + $fetchId + ',"result":{},"sessionId":"S7"}')
Assert-That ($script:FetchPending.Count -eq 0) 'answered interception requests are forgotten'

Write-Host 'Legacy blocking'
Reset-Run
$LegacyBlocking = [switch]$true
Invoke-CdpMessage -Raw (New-Attach 'page' $true)
$m = Get-Methods
Assert-That ($m -contains 'Network.setBlockedURLs' -and $m -contains 'Network.enable' -and $m -notcontains 'Fetch.enable') '-LegacyBlocking uses Network.setBlockedURLs'
$LegacyBlocking = [switch]$false
Invoke-CdpMessage -Raw '{"method":"Network.loadingFailed","params":{"requestId":"3","errorText":"","blockedReason":"inspector"},"sessionId":"S1"}'
Assert-That ($script:BlocksObserved -eq 1) 'a block reported without an error text is counted'

Write-Host 'Responses'
Reset-Run
$script:CommandNames['7'] = 'Network.enable'
$script:CommandNames['8'] = 'Page.enable'
Invoke-CdpMessage -Raw '{"id":7,"result":{},"sessionId":"S1"}'
Assert-That (-not $script:CommandNames.ContainsKey('7')) 'success responses are pruned'
$warnings = @()
Invoke-CdpMessage -Raw '{"id":8,"error":{"code":-32601,"message":"nope"},"sessionId":"S1"}' -WarningVariable warnings -WarningAction SilentlyContinue
Assert-That (-not $script:CommandNames.ContainsKey('8')) 'error responses are pruned'
Assert-That (@($warnings).Count -eq 1 -and "$($warnings[0])" -like 'Page.enable failed: nope') 'errors name the failing command'

Write-Host 'Rules'
$bad = @($BlockedUrlPatterns | Where-Object { $_ -cnotmatch '^\*://(\*\.)?[a-z0-9-]+(\.[a-z0-9-]+)+/\*$' })
Assert-That ($bad.Count -eq 0) 'block patterns are well-formed host wildcards'
Assert-That (@($BlockedUrlPatterns | Select-Object -Unique).Count -eq $BlockedUrlPatterns.Count) 'no duplicate patterns'
Assert-That (@($BlockedUrlPatterns | Where-Object { $_ -match 'blitz\.gg|riotgames|riotcdn|leagueoflegends' }).Count -eq 0) 'never targets Blitz or Riot endpoints'
Assert-That (($CosmeticScript -cmatch '[^\x00-\x7F]') -eq $false) 'cosmetic script is ASCII-only'

if (Get-Command node -ErrorAction SilentlyContinue) {
    $js = Join-Path ([IO.Path]::GetTempPath()) "shield-$([guid]::NewGuid().ToString('N')).js"
    try {
        [IO.File]::WriteAllText($js, $CosmeticScript)
        & node --check $js 2>$null
        Assert-That ($LASTEXITCODE -eq 0) 'cosmetic script is valid JavaScript'
    }
    finally { Remove-Item -LiteralPath $js -Force -ErrorAction SilentlyContinue }
}

Write-Host 'Blitz self-update restart detection'
$exe = 'C:\Users\Test\AppData\Local\Programs\Blitz\Blitz.exe'
$launch = [datetime]'2026-11-28T13:45:50'
function New-Proc([int]$Id, [string]$Cmd, [int]$SecondsAfterLaunch, [string]$Path = $exe) {
    [pscustomobject]@{ Name = 'Blitz.exe'; ProcessId = $Id; ExecutablePath = $Path; CommandLine = $Cmd; CreationDate = $launch.AddSeconds($SecondsAfterLaunch) }
}
$updated = New-Proc 10 ('"' + $exe + '" --updated') 16
$helper = New-Proc 11 ('"' + $exe + '" --type=renderer --updated') 17
$r = Select-UpdateRelaunch -Processes @($helper, $updated) -BlitzPath $exe -LaunchedAt $launch
Assert-That ($null -ne $r -and $r.ProcessId -eq 10) 'finds the --updated main process'
$r = Select-UpdateRelaunch -Processes @((New-Proc 12 ('"' + $exe + '"') 20)) -BlitzPath $exe -LaunchedAt $launch
Assert-That ($null -eq $r) 'ignores a Blitz the user opened normally'
$r = Select-UpdateRelaunch -Processes @((New-Proc 13 ('"' + $exe + '" --updated') -60)) -BlitzPath $exe -LaunchedAt $launch
Assert-That ($null -eq $r) 'ignores a Blitz that started before Shield launched it'
$r = Select-UpdateRelaunch -Processes @((New-Proc 14 ('"D:\Other\Blitz.exe" --updated') 16 'D:\Other\Blitz.exe')) -BlitzPath $exe -LaunchedAt $launch
Assert-That ($null -eq $r) 'ignores a Blitz from another install path'
$r = Select-UpdateRelaunch -Processes @((New-Proc 15 ('"' + $exe + '" --updated-foo') 16)) -BlitzPath $exe -LaunchedAt $launch
Assert-That ($null -eq $r) 'matches the --updated flag exactly'
$r = Select-UpdateRelaunch -Processes @() -BlitzPath $exe -LaunchedAt $launch
Assert-That ($null -eq $r) 'no processes, no relaunch'
$old = New-Proc 16 ('"' + $exe + '"') -60
$installer = [pscustomobject]@{ Name = 'installer.exe'; ProcessId = 20; ExecutablePath = 'C:\Users\Test\AppData\Local\blitz-updater\installer.exe'; CommandLine = '"C:\Users\Test\AppData\Local\blitz-updater\installer.exe" --updated /S'; CreationDate = $launch }
$shield = [pscustomobject]@{ Name = 'powershell.exe'; ProcessId = 21; ExecutablePath = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'; CommandLine = 'powershell.exe -File "D:\Apps\Blitz-Ad-Shield\Blitz-Ad-Shield.ps1" -BlitzPath "' + $exe + '"'; CreationDate = $launch }
$other = [pscustomobject]@{ Name = 'notepad.exe'; ProcessId = 22; ExecutablePath = 'C:\Windows\notepad.exe'; CommandLine = 'notepad.exe'; CreationDate = $launch }
Assert-That (Test-BlitzActivity -Processes @($other, $installer)) 'a running Blitz installer counts as Blitz activity'
Assert-That (Test-BlitzActivity -Processes @($updated)) 'a running Blitz counts as Blitz activity'
Assert-That (-not (Test-BlitzActivity -Processes @($shield, $other))) 'Shield itself does not count as Blitz activity'
Assert-That (-not (Test-BlitzActivity -Processes @())) 'nothing running is no activity'
$since = @(Select-BlitzProcessesSince -Processes @($old, $updated, $helper) -BlitzPath $exe -LaunchedAt $launch)
Assert-That ($since.Count -eq 2 -and @($since.ProcessId) -notcontains 16) 'only processes started after the launch are closed'
$script:UpdateRestartUsed = $true
Assert-That ((Invoke-UpdateRestart -BlitzPath $exe -LaunchedAt (Get-Date)) -eq $false) 'restarts at most once per run'
$script:UpdateRestartUsed = $false
Assert-That ((Invoke-UpdateRestart -BlitzPath $exe -LaunchedAt (Get-Date).AddMinutes(-10)) -eq $false) 'never acts outside the startup window'
Assert-That (([IO.File]::ReadAllText((Join-Path $root 'Blitz-Ad-Shield.ps1')) -cmatch '[^\x00-\x7F]') -eq $false) 'worker is ASCII-only'

if ($script:Failed -gt 0) { Write-Host "`n$($script:Failed) check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host "`nAll checks passed." -ForegroundColor Green
