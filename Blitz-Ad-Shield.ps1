# Blitz Ad Shield worker - local, reversible, no installed-file modifications.
# Windows PowerShell 5.1+; no admin rights or dependencies required.
# This console-based worker also runs hidden under the tray controller.
# Keep this file ASCII-only: Windows PowerShell 5.1 reads BOM-less files as ANSI.
param(
    [string]$BlitzPath = "$env:LOCALAPPDATA\Programs\Blitz\Blitz.exe",
    [int]$Port = 0,
    [switch]$NoCosmetic,
    [switch]$DebugLog,
    [switch]$InspectHosts,
    # Kill switch: attach to pages without pausing them first (pre-0.6 behaviour).
    [switch]$LegacyAttach,
    # Use a local TCP debugging port instead of the private pipe (the pre-0.7 behaviour).
    [switch]$UsePort,
    # Kill switch: block with Network.setBlockedURLs, which makes Chromium report every
    # request to Shield (the pre-0.8 behaviour), instead of intercepting only ad requests.
    [switch]$LegacyBlocking
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# ---------------------------------------------------------------------------
# Rules. Narrow ad-network patterns only, never Blitz.gg or Riot endpoints.
# ---------------------------------------------------------------------------
$BlockedUrlPatterns = @(
    '*://aditude.io/*',
    '*://*.aditude.io/*',
    '*://prebid.cloud/*',
    '*://*.prebid.cloud/*',
    '*://*.doubleclick.net/*',
    '*://*.googlesyndication.com/*',
    '*://*.googletagservices.com/*',
    '*://*.primis.tech/*',
    '*://*.kueezrtb.com/*',
    '*://*.cpmstar.com/*',
    '*://cmp.inmobi.com/*',
    '*://*.inmobi-choice.io/*',
    '*://*.privacymanager.io/*',
    '*://dn0qt3r0xannq.cloudfront.net/*',
    '*://d3g98hgqjqzwq5.cloudfront.net/*',
    '*://*.amazon-adsystem.com/*',
    '*://*.adnxs.com/*'
)

# Narrowly targeted ad-slot selectors. Nothing here touches app.asar, injects
# DLLs, or changes game files. The style tag is mounted on <html> and only that
# element's children are observed, so page re-renders cost nothing.
$CosmeticScript = @'
(() => {
  if (window.__blitzAdShieldApplied) return;
  window.__blitzAdShieldApplied = true;
  const style = document.createElement('style');
  style.id = 'blitz-ad-shield-css';
  style.textContent = `
    [class*="\u{1F911}"],
    .ads-rail-marker,
    #display-desktop-anchor,
    .leaderboard-promo,
    .blitz3-promo,
    [data-primis-placement-id],
    #qc-cmp2-ui {
      display: none !important;
    }
    :root, main {
      --right-rail-width: 0px !important;
      --rail-gap: 0px !important;
    }
  `;
  const watcher = new MutationObserver(() => mount());
  function mount() {
    const root = document.documentElement;
    if (!root) return;
    if (!style.isConnected) root.appendChild(style);
    watcher.observe(root, { childList: true });
  }
  watcher.observe(document, { childList: true });
  mount();
})();
'@

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------
$script:Socket = $null
$script:Pipe = $null
$script:Sequence = 0
$script:Buffer = [byte[]]::new(65536)
$script:Cancel = [Threading.CancellationToken]::None
$script:CommandNames = @{}
$script:BlocksObserved = 0
$script:BlocksReported = 0
$script:LastBlockReport = [DateTime]::MinValue
$script:PagesAttached = 0
# Command id -> session, for Fetch.enable calls that have not been answered yet.
$script:FetchPending = @{}
$script:FetchFallbackWarned = $false
# Fetch.enable patterns never change, so build them once.
$script:FetchPatterns = @($BlockedUrlPatterns | ForEach-Object { @{ urlPattern = $_ } })
# Exit code 2: Shield lost Blitz while Blitz kept running without ad blocking.
$script:ExitCode = 0
$script:HostsSeen = @{}
$script:ConnectionPhase = 'starting'
$script:Utf8 = [Text.UTF8Encoding]::new($false)

# Status lines carry the time: the tray reads them, and so do people reading logs.
function Write-Log {
    param([string]$Message, [string]$Color = '')
    $line = '{0:HH:mm:ss} {1}' -f (Get-Date), $Message
    if ($Color) { Write-Host $line -ForegroundColor $Color } else { Write-Host $line }
}

# At most one progress line every 15 seconds, and only when the count moved.
function Write-BlockProgress {
    if ($script:BlocksObserved -eq $script:BlocksReported) { return }
    if (((Get-Date) - $script:LastBlockReport).TotalSeconds -lt 15) { return }
    $script:BlocksReported = $script:BlocksObserved
    $script:LastBlockReport = Get-Date
    Write-Log "Blocked $($script:BlocksObserved) ad requests so far."
}

# ---------------------------------------------------------------------------
# CDP transport
# ---------------------------------------------------------------------------
function Send-CdpCommand {
    param(
        [Parameter(Mandatory = $true)][string]$Method,
        [hashtable]$Params = @{},
        [string]$SessionId = ''
    )
    $script:Sequence++
    $id = $script:Sequence
    $payload = [ordered]@{ id = $id; method = $Method; params = $Params }
    if ($SessionId) { $payload['sessionId'] = $SessionId }
    $json = $payload | ConvertTo-Json -Depth 8 -Compress
    # Bounded: responses prune entries, and a clear guards against odd servers.
    if ($script:CommandNames.Count -gt 2048) { $script:CommandNames.Clear() }
    $script:CommandNames[[string]$id] = $Method
    $script:ConnectionPhase = "sending $Method"
    if ($null -ne $script:Pipe) {
        $script:Pipe.Send($json)
        return
    }
    $bytes = $script:Utf8.GetBytes($json)
    $script:Socket.SendAsync(
        [ArraySegment[byte]]::new($bytes),
        [Net.WebSockets.WebSocketMessageType]::Text,
        $true,
        $script:Cancel
    ).GetAwaiter().GetResult() | Out-Null
}

function Receive-CdpMessage {
    $script:ConnectionPhase = 'receiving Chromium messages'
    $result = $script:Socket.ReceiveAsync(
        [ArraySegment[byte]]::new($script:Buffer),
        $script:Cancel
    ).GetAwaiter().GetResult()
    if ($result.MessageType -eq [Net.WebSockets.WebSocketMessageType]::Close) { return $null }

    # Most messages fit in one frame: decode straight from the shared buffer.
    if ($result.EndOfMessage) {
        return $script:Utf8.GetString($script:Buffer, 0, $result.Count)
    }

    $stream = [IO.MemoryStream]::new()
    try {
        $stream.Write($script:Buffer, 0, $result.Count)
        do {
            $result = $script:Socket.ReceiveAsync(
                [ArraySegment[byte]]::new($script:Buffer),
                $script:Cancel
            ).GetAwaiter().GetResult()
            if ($result.MessageType -eq [Net.WebSockets.WebSocketMessageType]::Close) { return $null }
            $stream.Write($script:Buffer, 0, $result.Count)
        } while (-not $result.EndOfMessage)
        return $script:Utf8.GetString($stream.GetBuffer(), 0, [int]$stream.Length)
    }
    finally { $stream.Dispose() }
}

# ---------------------------------------------------------------------------
# Message handling
#
# Ad requests are intercepted with the Fetch domain: Chromium pauses only the
# requests that match the block list and tells Shield about those alone, and
# Shield fails each one. Nothing is reported for ordinary traffic, so Shield is
# idle while Blitz runs. (Network.setBlockedURLs only works with Network.enable,
# which reports every request and response: megabytes per minute. It stays
# available behind -LegacyBlocking and as an automatic fallback.)
# Messages are classified from their first characters; only a few are parsed.
# ---------------------------------------------------------------------------
function Test-MessageHead {
    param([string]$Raw, [string]$Needle)
    $window = [Math]::Min(160, $Raw.Length)
    return $Raw.IndexOf($Needle, 0, $window, [StringComparison]::Ordinal) -ge 0
}

function Enable-LegacyBlocking {
    param([string]$SessionId)
    Send-CdpCommand -Method 'Network.enable' -SessionId $SessionId
    Send-CdpCommand -Method 'Network.setBlockedURLs' -Params @{ urls = $BlockedUrlPatterns } -SessionId $SessionId
}

# A paused ad request. It must always be answered, or that one request would hang.
function Stop-AdRequest {
    param([Parameter(Mandatory = $true)][string]$Raw)
    $requestId = ''
    $session = ''
    # The two ids sit at fixed places, so the common case needs no JSON parse.
    $head = [regex]::Match($Raw, '^\{"method":"Fetch\.requestPaused","params":\{"requestId":"([^"\\]+)"')
    $tail = [regex]::Match($Raw, '"sessionId":"([^"\\]+)"\}$')
    if ($head.Success -and $tail.Success) {
        $requestId = $head.Groups[1].Value
        $session = $tail.Groups[1].Value
    } else {
        $message = $Raw | ConvertFrom-Json
        $requestId = [string]$message.params.requestId
        if ($message.PSObject.Properties.Name -contains 'sessionId') { $session = [string]$message.sessionId }
    }
    if (-not $requestId) { return }
    Send-CdpCommand -Method 'Fetch.failRequest' -Params @{ requestId = $requestId; errorReason = 'BlockedByClient' } -SessionId $session
    $script:BlocksObserved++
    if ($DebugLog) {
        $url = [regex]::Match($Raw, '"request":\{"url":"([^"\\]{1,200})')
        if ($url.Success) { Write-Log "Blocked #$($script:BlocksObserved): $($url.Groups[1].Value)" }
        else { Write-Log "Blocked request #$($script:BlocksObserved)" }
    }
}

function Initialize-CdpTarget {
    param($Message)
    $params = $Message.params
    $session = [string]$params.sessionId
    $type = [string]$params.targetInfo.type
    $waiting = $params.PSObject.Properties.Name -contains 'waitingForDebugger' -and [bool]$params.waitingForDebugger

    try {
        if ($type -in @('page', 'iframe')) {
            $script:PagesAttached++
            if ($DebugLog) { Write-Log "Attached to ${type}: $($params.targetInfo.url)" }

            # Cover frames nested inside this one, then apply rules before it can load.
            Send-CdpCommand -Method 'Target.setAutoAttach' -SessionId $session -Params @{
                autoAttach = $true
                waitForDebuggerOnStart = (-not $LegacyAttach)
                flatten = $true
            }
            if ($LegacyBlocking) {
                Enable-LegacyBlocking -SessionId $session
            } else {
                Send-CdpCommand -Method 'Fetch.enable' -Params @{ patterns = $script:FetchPatterns } -SessionId $session
                $script:FetchPending[[string]$script:Sequence] = $session
                # Host inspection is a diagnostic that needs the full request stream.
                if ($InspectHosts) { Send-CdpCommand -Method 'Network.enable' -SessionId $session }
            }
            if (-not $NoCosmetic -and $type -eq 'page') {
                Send-CdpCommand -Method 'Page.enable' -SessionId $session
                Send-CdpCommand -Method 'Page.addScriptToEvaluateOnNewDocument' -Params @{ source = $CosmeticScript } -SessionId $session
                # A page that was already loaded will not run the script above again.
                if (-not $waiting) {
                    Send-CdpCommand -Method 'Runtime.evaluate' -Params @{ expression = $CosmeticScript } -SessionId $session
                }
            }
            if ($script:PagesAttached -eq 1) {
                Write-Log 'Blitz window attached. Ad blocking is active.' 'Green'
            }
        }
    }
    finally {
        # Every paused target must be released, including types we do not touch
        # (workers and so on), or that part of Blitz would hang until we disconnect.
        if ($waiting) {
            Send-CdpCommand -Method 'Runtime.runIfWaitingForDebugger' -SessionId $session
        }
    }
}

function Invoke-CdpMessage {
    param([Parameter(Mandatory = $true)][string]$Raw)

    # Command responses start with the id. Parse only the failures.
    if ($Raw.StartsWith('{"id":', [StringComparison]::Ordinal)) {
        $end = $Raw.IndexOfAny([char[]]@(',', '}'), 6)
        $key = $null
        if ($end -gt 6) { $key = $Raw.Substring(6, $end - 6) }
        $fetchSession = $null
        if ($key -and $script:FetchPending.ContainsKey($key)) {
            $fetchSession = $script:FetchPending[$key]
            $script:FetchPending.Remove($key)
        }
        if ($Raw.IndexOf('"error"', [StringComparison]::Ordinal) -ge 0) {
            $message = $Raw | ConvertFrom-Json
            if ($message.PSObject.Properties.Name -contains 'error') {
                $methodName = 'CDP command'
                if ($key -and $script:CommandNames.ContainsKey($key)) { $methodName = $script:CommandNames[$key] }
                $detail = [string]$message.error.message
                if ($detail -match '(?i)session with given id not found') {
                    # A target that closed before it answered is routine, not a fault.
                    if ($DebugLog) { Write-Log "$methodName skipped: its target already closed." }
                }
                elseif ($null -ne $fetchSession) {
                    # This Blitz build cannot intercept here: block the older way instead.
                    if (-not $script:FetchFallbackWarned) {
                        $script:FetchFallbackWarned = $true
                        Write-Warning "Request interception is unavailable ($detail). Using the older blocking method."
                    }
                    Enable-LegacyBlocking -SessionId $fetchSession
                }
                else {
                    Write-Warning "$methodName failed: $detail"
                }
            }
        }
        if ($key) { [void]$script:CommandNames.Remove($key) }
        return
    }

    if (Test-MessageHead $Raw '"Fetch.requestPaused"') {
        Stop-AdRequest -Raw $Raw
    }
    elseif (Test-MessageHead $Raw '"Target.attachedToTarget"') {
        Initialize-CdpTarget -Message ($Raw | ConvertFrom-Json)
    }
    elseif (Test-MessageHead $Raw '"Network.loadingFailed"') {
        # Only reached with the older blocking method.
        if ($Raw.IndexOf('ERR_BLOCKED_BY_CLIENT', [StringComparison]::Ordinal) -ge 0 -or
            $Raw.IndexOf('"blockedReason":"inspector"', [StringComparison]::Ordinal) -ge 0) {
            $script:BlocksObserved++
            if ($DebugLog) { Write-Log "Blocked request #$($script:BlocksObserved)" }
        }
    }
    elseif ($InspectHosts -and (Test-MessageHead $Raw '"Network.requestWillBeSent"')) {
        try {
            $message = $Raw | ConvertFrom-Json
            $hostName = ([uri]$message.params.request.url).Host.ToLowerInvariant()
            if ($hostName -and -not $script:HostsSeen.ContainsKey($hostName)) {
                $script:HostsSeen[$hostName] = $true
                Write-Log "Network host: $hostName"
            }
        } catch { }
    }
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Find-FreeLoopbackPort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    try {
        $listener.Start()
        return ([Net.IPEndPoint]$listener.LocalEndpoint).Port
    }
    finally { $listener.Stop() }
}

function Format-ConnectionError {
    param([System.Exception]$Exception)
    $details = New-Object 'System.Collections.Generic.List[string]'
    $cursor = $Exception
    for ($depth = 0; $cursor -and $depth -lt 6; $depth++) {
        if ($cursor.Message) { [void]$details.Add($cursor.Message) }
        if ($cursor -is [Net.WebSockets.WebSocketException]) {
            [void]$details.Add("WebSocket code: $($cursor.WebSocketErrorCode)")
        }
        $cursor = $cursor.InnerException
    }
    return ($details | Select-Object -Unique) -join ' | '
}

function Get-ShieldVersion {
    $path = Join-Path $PSScriptRoot 'VERSION'
    try { return (Get-Content -LiteralPath $path -Raw -ErrorAction Stop).Trim() }
    catch { return 'dev' }
}

function Connect-Blitz {
    param([uri]$WebSocketUri, [int]$Port)
    Reset-SessionState
    $script:Socket = [Net.WebSockets.ClientWebSocket]::new()
    # Recent Chromium builds may reject a CDP WebSocket with no Origin.
    # Match the exact localhost-only origin enabled by our launch flag.
    $script:Socket.Options.SetRequestHeader('Origin', "http://127.0.0.1:$Port")
    $script:ConnectionPhase = 'opening the Chromium WebSocket'
    $script:Socket.ConnectAsync($WebSocketUri, $script:Cancel).GetAwaiter().GetResult() | Out-Null
    $script:ConnectionPhase = 'enabling automatic target attachment'
    Send-CdpCommand -Method 'Target.setAutoAttach' -Params @{
        autoAttach = $true
        waitForDebuggerOnStart = (-not $LegacyAttach)
        flatten = $true
    }
}

# ---------------------------------------------------------------------------
# Private pipe transport.
# Chromium can speak DevTools over a pair of anonymous pipes inherited by the
# child process, so no TCP port is ever opened. This type launches Blitz with
# exactly two inheritable handles and frames messages with a trailing NUL byte.
# Note: when the pipe closes, Electron asks Blitz to quit. Blitz answers by closing
# its window to the system tray and keeps running unfiltered, so ads return until
# it is restarted through Shield.
# ---------------------------------------------------------------------------
$PipeSource = @'
using System;
using System.Collections.Concurrent;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public sealed class CdpPipe : IDisposable
{
    const uint EXTENDED_STARTUPINFO_PRESENT = 0x00080000;
    const uint CREATE_UNICODE_ENVIRONMENT = 0x00000400;
    const int HANDLE_FLAG_INHERIT = 1;
    static readonly IntPtr PROC_THREAD_ATTRIBUTE_HANDLE_LIST = (IntPtr)0x00020002;

    [StructLayout(LayoutKind.Sequential)]
    struct SECURITY_ATTRIBUTES { public int nLength; public IntPtr lpSecurityDescriptor; public int bInheritHandle; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO
    {
        public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public int dwX; public int dwY; public int dwXSize; public int dwYSize;
        public int dwXCountChars; public int dwYCountChars; public int dwFillAttribute; public int dwFlags;
        public short wShowWindow; public short cbReserved2; public IntPtr lpReserved2;
        public IntPtr hStdInput; public IntPtr hStdOutput; public IntPtr hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct STARTUPINFOEX { public STARTUPINFO StartupInfo; public IntPtr lpAttributeList; }

    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION { public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId; }

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CreatePipe(out IntPtr hReadPipe, out IntPtr hWritePipe, ref SECURITY_ATTRIBUTES sa, int nSize);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetHandleInformation(IntPtr h, int mask, int flags);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attribute, IntPtr value, IntPtr size, IntPtr previous, IntPtr returnSize);
    [DllImport("kernel32.dll")]
    static extern void DeleteProcThreadAttributeList(IntPtr list);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcessW(string app, StringBuilder commandLine, IntPtr procAttrs, IntPtr threadAttrs,
        bool inheritHandles, uint flags, IntPtr environment, string currentDirectory,
        ref STARTUPINFOEX startupInfo, out PROCESS_INFORMATION processInfo);

    readonly FileStream toChild;
    readonly FileStream fromChild;
    readonly Process child;
    readonly BlockingCollection<string> inbox = new BlockingCollection<string>();
    readonly object sendLock = new object();
    public int ProcessId { get; private set; }

    CdpPipe(FileStream toChild, FileStream fromChild, Process child, int pid)
    {
        this.toChild = toChild; this.fromChild = fromChild; this.child = child; ProcessId = pid;
        Thread reader = new Thread(ReadLoop);
        reader.IsBackground = true;
        reader.Start();
    }

    // argsTemplate may contain {READ} and {WRITE}: the handle values the child must use.
    // {READ} is where the child reads our commands; {WRITE} is where it writes replies.
    public static CdpPipe Launch(string exePath, string argsTemplate)
    {
        SECURITY_ATTRIBUTES sa = new SECURITY_ATTRIBUTES();
        sa.nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES));
        sa.bInheritHandle = 1;
        IntPtr cmdRead, cmdWrite, resRead, resWrite;
        if (!CreatePipe(out cmdRead, out cmdWrite, ref sa, 0)) throw new Win32Exception(Marshal.GetLastWin32Error());
        if (!CreatePipe(out resRead, out resWrite, ref sa, 0))
        {
            int error = Marshal.GetLastWin32Error();
            CloseHandle(cmdRead); CloseHandle(cmdWrite);
            throw new Win32Exception(error);
        }
        // Our own ends must never be inherited by the child.
        SetHandleInformation(cmdWrite, HANDLE_FLAG_INHERIT, 0);
        SetHandleInformation(resRead, HANDLE_FLAG_INHERIT, 0);

        IntPtr attrList = IntPtr.Zero;
        GCHandle pinned = default(GCHandle);
        bool launched = false;
        try
        {
            IntPtr size = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
            attrList = Marshal.AllocHGlobal(size);
            if (!InitializeProcThreadAttributeList(attrList, 1, 0, ref size)) throw new Win32Exception(Marshal.GetLastWin32Error());
            // Only these two handles are inherited by the child; nothing else leaks.
            IntPtr[] inherit = new IntPtr[] { cmdRead, resWrite };
            pinned = GCHandle.Alloc(inherit, GCHandleType.Pinned);
            if (!UpdateProcThreadAttribute(attrList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                pinned.AddrOfPinnedObject(), (IntPtr)(IntPtr.Size * 2), IntPtr.Zero, IntPtr.Zero))
                throw new Win32Exception(Marshal.GetLastWin32Error());

            STARTUPINFOEX si = new STARTUPINFOEX();
            si.StartupInfo.cb = Marshal.SizeOf(typeof(STARTUPINFOEX));
            si.lpAttributeList = attrList;

            string args = argsTemplate
                .Replace("{READ}", cmdRead.ToInt64().ToString())
                .Replace("{WRITE}", resWrite.ToInt64().ToString());
            StringBuilder commandLine = new StringBuilder("\"" + exePath + "\" " + args);
            PROCESS_INFORMATION pi;
            if (!CreateProcessW(null, commandLine, IntPtr.Zero, IntPtr.Zero, true,
                EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT, IntPtr.Zero,
                Path.GetDirectoryName(exePath), ref si, out pi))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            launched = true;
            Process child = null;
            try { child = Process.GetProcessById(pi.dwProcessId); } catch (Exception) { }
            CloseHandle(pi.hThread);
            CloseHandle(pi.hProcess);
            // Close the child's ends here, or we would never see the pipe close.
            CloseHandle(cmdRead);
            CloseHandle(resWrite);
            return new CdpPipe(
                new FileStream(new SafeFileHandle(cmdWrite, true), FileAccess.Write, 4096, false),
                new FileStream(new SafeFileHandle(resRead, true), FileAccess.Read, 4096, false),
                child, pi.dwProcessId);
        }
        finally
        {
            if (pinned.IsAllocated) pinned.Free();
            if (attrList != IntPtr.Zero) { DeleteProcThreadAttributeList(attrList); Marshal.FreeHGlobal(attrList); }
            if (!launched) { CloseHandle(cmdRead); CloseHandle(cmdWrite); CloseHandle(resRead); CloseHandle(resWrite); }
        }
    }

    void ReadLoop()
    {
        byte[] buffer = new byte[65536];
        MemoryStream pending = new MemoryStream();
        try
        {
            while (true)
            {
                int n = fromChild.Read(buffer, 0, buffer.Length);
                if (n <= 0) break;
                int start = 0;
                while (start < n)
                {
                    // Messages end with a NUL byte: copy whole runs, not single bytes.
                    int end = Array.IndexOf(buffer, (byte)0, start, n - start);
                    if (end < 0)
                    {
                        pending.Write(buffer, start, n - start);
                        break;
                    }
                    if (pending.Length == 0)
                    {
                        inbox.Add(Encoding.UTF8.GetString(buffer, start, end - start));
                    }
                    else
                    {
                        pending.Write(buffer, start, end - start);
                        inbox.Add(Encoding.UTF8.GetString(pending.GetBuffer(), 0, (int)pending.Length));
                        pending.SetLength(0);
                    }
                    start = end + 1;
                }
            }
        }
        catch (Exception) { }
        finally { inbox.CompleteAdding(); }
    }

    public void Send(string json)
    {
        byte[] bytes = Encoding.UTF8.GetBytes(json);
        lock (sendLock)
        {
            toChild.Write(bytes, 0, bytes.Length);
            toChild.WriteByte(0);
            toChild.Flush();
        }
    }

    // False on timeout, or when the pipe is closed and nothing is left to read.
    public bool TryReceive(int timeoutMs, out string message)
    {
        return inbox.TryTake(out message, timeoutMs);
    }

    // True once the other side closed the pipe and every queued message was read.
    public bool Closed { get { return inbox.IsCompleted; } }

    // True when the launched process has exited (or cannot be inspected).
    public bool WaitForChildExit(int timeoutMs)
    {
        try { return child == null || child.WaitForExit(timeoutMs); }
        catch (Exception) { return true; }
    }

    public void Dispose()
    {
        try { toChild.Dispose(); } catch (Exception) { }
        try { fromChild.Dispose(); } catch (Exception) { }
        try { if (child != null) child.Dispose(); } catch (Exception) { }
    }
}
'@

# Compiling the type costs most of a second on every launch, so the compiled
# assembly is kept next to the logs, named after a hash of its source. Anything
# wrong with the cache just means compiling in memory, as before.
function Initialize-PipeType {
    if ('CdpPipe' -as [type]) { return }
    $cached = $null
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $hash = [BitConverter]::ToString($sha.ComputeHash($script:Utf8.GetBytes($PipeSource))).Replace('-', '').Substring(0, 16) }
        finally { $sha.Dispose() }
        $cacheDir = Join-Path $env:LOCALAPPDATA 'BlitzAdShield\Cache'
        $cached = Join-Path $cacheDir "CdpPipe-$hash.dll"
        if ([IO.File]::Exists($cached)) {
            [void][Reflection.Assembly]::LoadFrom($cached)
            if ('CdpPipe' -as [type]) { return }
        }
        [void][IO.Directory]::CreateDirectory($cacheDir)
        Get-ChildItem -LiteralPath $cacheDir -Filter 'CdpPipe-*' -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue
        $building = Join-Path $cacheDir ("CdpPipe-build-" + [guid]::NewGuid().ToString('N') + '.dll')
        try {
            Add-Type -TypeDefinition $PipeSource -Language CSharp -OutputAssembly $building -OutputType Library -ErrorAction Stop
            Move-Item -LiteralPath $building -Destination $cached -Force -ErrorAction Stop
        }
        finally { Remove-Item -LiteralPath $building -Force -ErrorAction SilentlyContinue }
        [void][Reflection.Assembly]::LoadFrom($cached)
        if ('CdpPipe' -as [type]) { return }
    }
    catch { }
    if ('CdpPipe' -as [type]) { return }
    Add-Type -TypeDefinition $PipeSource -Language CSharp
}

# ---------------------------------------------------------------------------
# Blitz self-update restart.
# Blitz installs its own updates right after launch, then starts itself again as
# "Blitz.exe --updated". That new process does not inherit the private pipe, so it
# runs unfiltered. Shield closes that one instance (only one Shield launched moments
# earlier) and starts it again through the pipe, once per worker run.
# ---------------------------------------------------------------------------
$script:UpdateRestartWindowSeconds = 180
$script:UpdateRestartUsed = $false
$script:RestartAfterUpdate = $false

function Get-BlitzProcessInfo {
    # -Related also returns anything that mentions Blitz, such as its updater or installer.
    param([switch]$Related)
    $filter = "Name='Blitz.exe'"
    if ($Related) { $filter = "Name LIKE '%blitz%' OR ExecutablePath LIKE '%blitz%' OR CommandLine LIKE '%blitz%'" }
    @(Get-CimInstance -ClassName Win32_Process -Filter $filter -ErrorAction SilentlyContinue |
        ForEach-Object {
            [pscustomobject]@{
                Name           = [string]$_.Name
                ProcessId      = [int]$_.ProcessId
                ExecutablePath = [string]$_.ExecutablePath
                CommandLine    = [string]$_.CommandLine
                CreationDate   = $_.CreationDate
            }
        })
}

function Test-SameBlitzPath {
    param([string]$Path, [string]$BlitzPath)
    if (-not $Path -or -not $BlitzPath) { return $false }
    try { return [string]::Equals([IO.Path]::GetFullPath($Path), [IO.Path]::GetFullPath($BlitzPath), [StringComparison]::OrdinalIgnoreCase) }
    catch { return $false }
}

# Processes from this Blitz install that started after Shield launched it.
function Select-BlitzProcessesSince {
    param([object[]]$Processes, [string]$BlitzPath, [datetime]$LaunchedAt)
    $since = $LaunchedAt.AddSeconds(-2)
    @($Processes | Where-Object {
        $null -ne $_ -and $null -ne $_.CreationDate -and $_.CreationDate -ge $since -and
        (Test-SameBlitzPath -Path $_.ExecutablePath -BlitzPath $BlitzPath)
    })
}

# The main (non-helper) Blitz process that Blitz's updater started after Shield's launch.
function Select-UpdateRelaunch {
    param([object[]]$Processes, [string]$BlitzPath, [datetime]$LaunchedAt)
    $found = @(Select-BlitzProcessesSince -Processes $Processes -BlitzPath $BlitzPath -LaunchedAt $LaunchedAt |
        Where-Object { $_.CommandLine -match '(^|\s)--updated(\s|$)' -and $_.CommandLine -notmatch '--type=' })
    if ($found.Count -eq 0) { return $null }
    return $found[0]
}

# True while Blitz, its updater or its installer is running. Shield's own processes
# (whose command lines name the Blitz-Ad-Shield scripts) do not count.
function Test-BlitzActivity {
    param([object[]]$Processes)
    foreach ($process in $Processes) {
        if ($null -eq $process) { continue }
        $text = '{0} {1} {2}' -f $process.Name, $process.ExecutablePath, $process.CommandLine
        if ($text -match '(?i)blitz' -and $text -notmatch '(?i)blitz[-_ ]?ad[-_ ]?shield') { return $true }
    }
    return $false
}

# Called after the pipe closed. True when Blitz restarted itself after an update and
# that unprotected instance was closed, so the caller should launch Blitz again.
function Invoke-UpdateRestart {
    param([string]$BlitzPath, [datetime]$LaunchedAt)
    if ($script:UpdateRestartUsed) { return $false }
    if (((Get-Date) - $LaunchedAt).TotalSeconds -gt $script:UpdateRestartWindowSeconds) { return $false }

    # The updater patches files for several seconds before the new Blitz appears, so
    # keep looking for up to 30 seconds while anything of Blitz is still running.
    # Five quiet seconds in a row mean the user simply quit Blitz: stop waiting.
    $script:ConnectionPhase = 'checking whether Blitz restarted itself after an update'
    $relaunch = $null
    $quiet = 0
    $deadline = (Get-Date).AddSeconds(30)
    while ($null -eq $relaunch -and (Get-Date) -lt $deadline) {
        $related = Get-BlitzProcessInfo -Related
        $relaunch = Select-UpdateRelaunch -Processes $related -BlitzPath $BlitzPath -LaunchedAt $LaunchedAt
        if ($null -ne $relaunch) { break }
        if (Test-BlitzActivity -Processes $related) { $quiet = 0 } else { $quiet++ }
        if ($quiet -ge 5) { break }
        Start-Sleep -Milliseconds 1000
    }
    if ($null -eq $relaunch) { return $false }

    $script:UpdateRestartUsed = $true
    Write-Log 'Blitz restarted itself to finish installing an update, without the private connection.'
    Write-Log 'Reconnecting to Blitz: restarting it through Shield so ads stay blocked...'
    # Let the updated Blitz finish starting before it is closed.
    $age = ((Get-Date) - $relaunch.CreationDate).TotalSeconds
    if ($age -lt 8) { Start-Sleep -Milliseconds ([int]((8 - $age) * 1000)) }

    $script:ConnectionPhase = 'closing the unprotected Blitz after its update'
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
        $targets = @(Select-BlitzProcessesSince -Processes (Get-BlitzProcessInfo) -BlitzPath $BlitzPath -LaunchedAt $LaunchedAt)
        if ($targets.Count -eq 0) { break }
        foreach ($target in $targets) {
            try { Stop-Process -Id $target.ProcessId -Force -ErrorAction Stop } catch { }
        }
        Start-Sleep -Milliseconds 500
    }
    if (Get-Process -Name Blitz -ErrorAction SilentlyContinue) {
        Write-Warning 'Blitz could not be closed after its update.'
        return $false
    }
    return $true
}

function Reset-SessionState {
    $script:CommandNames.Clear()
    $script:FetchPending.Clear()
    $script:Sequence = 0
    $script:PagesAttached = 0
}

# Runs one Blitz session over the private pipe.
# Returns $false only if Blitz could not be started this way (the caller may fall
# back to the TCP port). Returns $true once Blitz was started and the session ended.
function Start-PipeSession {
    param([string]$BlitzPath)

    try {
        Initialize-PipeType
        Reset-SessionState
        $script:ConnectionPhase = 'launching Blitz over a private pipe'
        $launchedAt = Get-Date
        $script:Pipe = [CdpPipe]::Launch($BlitzPath, '--remote-debugging-pipe --remote-debugging-io-pipes={READ},{WRITE}')
    }
    catch {
        Write-Warning ('Could not start Blitz over a private pipe: {0}' -f (Format-ConnectionError -Exception $_.Exception))
        $script:Pipe = $null
        return $false
    }

    $pipe = $script:Pipe
    $received = $false
    $exited = $false
    Write-Log 'Launched Blitz with a private connection (no network debugging port).'
    try {
        Send-CdpCommand -Method 'Target.setAutoAttach' -Params @{
            autoAttach = $true
            waitForDebuggerOnStart = (-not $LegacyAttach)
            flatten = $true
        }
        $message = $null
        while ($true) {
            if ($pipe.TryReceive(1000, [ref]$message)) {
                if (-not $received) {
                    $received = $true
                    Write-Log 'Connected to Blitz. Ad blocking is on.' 'Green'
                }
                # A failure here must never end the worker: Blitz would close with it.
                try { Invoke-CdpMessage -Raw $message }
                catch { Write-Warning ('Skipped a message that could not be handled: {0}' -f $_.Exception.Message) }
            }
            elseif ($pipe.Closed) { break }
            Write-BlockProgress
        }
        $script:ConnectionPhase = 'waiting for Blitz to exit'
        Write-Log 'Blitz closed its connection. Checking whether it quit or is restarting...'
        $exited = $pipe.WaitForChildExit(15000)
    }
    finally {
        $script:Pipe = $null
        $pipe.Dispose()
    }

    if (-not $received) {
        throw 'Blitz closed before it answered. If Blitz was just updated, close it fully and start it through Shield again.'
    }
    if (Invoke-UpdateRestart -BlitzPath $BlitzPath -LaunchedAt $launchedAt) {
        $script:RestartAfterUpdate = $true
        return $true
    }
    if ($exited) {
        # Blitz's helper processes need a moment to finish closing after the main one exits.
        for ($i = 0; $i -lt 10 -and (Get-Process -Name Blitz -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
    }
    if (Get-Process -Name Blitz -ErrorAction SilentlyContinue) {
        $script:ExitCode = 2
        Write-Log 'Blitz is still running, but without ad blocking (it may have restarted itself). Restart Blitz through Shield to block ads again.'
    } else {
        Write-Log 'Blitz has quit. Ad blocking stopped with it.'
    }
    return $true
}

# Runs one Blitz session over a localhost TCP debugging port (legacy mode).
function Start-PortSession {
    param([string]$BlitzPath, [int]$Port)

    if ($Port -eq 0) { $Port = Find-FreeLoopbackPort }
    if ($Port -lt 1024 -or $Port -gt 65535) { throw 'Port must be 1024-65535, or 0 for an automatic port.' }

    $debugUrl = "http://127.0.0.1:$Port/json/version"
    Write-Log "Launching Blitz with localhost-only debug port $Port ..."
    $script:ConnectionPhase = 'launching Blitz'

    # Launch Blitz just once. Reconnecting the blocker must never restart or terminate the app.
    $blitz = Start-Process -FilePath $BlitzPath -ArgumentList @(
        '--remote-debugging-address=127.0.0.1',
        "--remote-debugging-port=$Port",
        "--remote-allow-origins=http://127.0.0.1:$Port"
    ) -PassThru

    $startupDeadline = (Get-Date).AddSeconds(35)
    $hasConnected = $false
    $failures = 0
    $lastConnectedAt = $null
    $maxFailures = 15

    while ($true) {
        # Blitz sometimes starts a new process during an update. Give the first
        # launch time to settle, but exit cleanly after a connected session closes.
        $running = @(Get-Process -Name Blitz -ErrorAction SilentlyContinue).Count -gt 0
        if (-not $running -and ($hasConnected -or (Get-Date) -gt $startupDeadline)) {
            Write-Log 'Blitz has quit. Ad blocking stopped with it.'
            break
        }
        try {
            $script:ConnectionPhase = 'reading the local Chromium debug endpoint'
            $version = Invoke-RestMethod -Uri $debugUrl -TimeoutSec 2 -ErrorAction Stop
            if (-not $version.webSocketDebuggerUrl) {
                throw 'The debug endpoint did not return a browser WebSocket URL.'
            }
            $webSocketUri = [uri]$version.webSocketDebuggerUrl
            if ($webSocketUri.Scheme -ne 'ws' -or $webSocketUri.Host -notin @('127.0.0.1', 'localhost', '::1') -or $webSocketUri.Port -ne $Port) {
                throw 'The debug endpoint is not on the expected localhost port.'
            }

            Connect-Blitz -WebSocketUri $webSocketUri -Port $Port

            if ($hasConnected) {
                Write-Log 'Reconnected to Blitz. Ad blocking is on.' 'Green'
            } else {
                Write-Log 'Connected to Blitz. Ad blocking is on.' 'Green'
            }
            $hasConnected = $true
            $lastConnectedAt = Get-Date

            while ($script:Socket.State -eq [Net.WebSockets.WebSocketState]::Open) {
                $raw = Receive-CdpMessage
                if (-not $raw) { break }
                # One bad message must not drop the connection and force a reconnect.
                try { Invoke-CdpMessage -Raw $raw }
                catch [Net.WebSockets.WebSocketException] { throw }
                catch {
                    if ($script:Socket.State -ne [Net.WebSockets.WebSocketState]::Open) { throw }
                    Write-Warning ('Skipped a message that could not be handled: {0}' -f $_.Exception.Message)
                }
                Write-BlockProgress
            }

            if (-not (Get-Process -Name Blitz -ErrorAction SilentlyContinue)) {
                Write-Log 'Blitz has quit. Ad blocking stopped with it.'
                break
            }
            throw 'Chromium closed the WebSocket connection.'
        }
        catch {
            # A connection that stayed healthy for 15 seconds is not part of a
            # rapid crash loop. Reset the retry counter only for stable sessions.
            if ($null -ne $lastConnectedAt -and ((Get-Date) - $lastConnectedAt).TotalSeconds -ge 15) {
                $failures = 0
            }
            $lastConnectedAt = $null
            $failures++
            $reason = Format-ConnectionError -Exception $_.Exception
            $phase = $script:ConnectionPhase
            Write-Warning ("Connection attempt {0}/{1} failed during {2}: {3}" -f $failures, $maxFailures, $phase, $reason)
            if ($failures -ge $maxFailures) {
                throw ("Unable to keep the Chromium WebSocket connected after {0} attempts. Last failure during {1}: {2}" -f $maxFailures, $phase, $reason)
            }
            Write-Log 'Reconnecting to Blitz...'
        }
        finally {
            if ($null -ne $script:Socket) {
                try { $script:Socket.Dispose() } catch { }
                $script:Socket = $null
            }
        }
        # A short backoff handles temporary restarts without hammering the local endpoint.
        Start-Sleep -Milliseconds ([Math]::Min(2000, 400 * $failures))
    }
}

# Dot-sourcing this file (for tests) loads the functions without launching Blitz.
if ($MyInvocation.InvocationName -eq '.') { return }

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host "Blitz Ad Shield v$(Get-ShieldVersion)" -ForegroundColor Cyan
Write-Host 'Blocks ad requests and hides ad slots in the Blitz desktop app. Nothing is installed or modified.'
if ([Environment]::UserInteractive -and -not [Console]::IsOutputRedirected) {
    if ($UsePort) {
        Write-Host 'Leave this window open while you use Blitz. Press Ctrl+C to stop blocking.'
    } else {
        Write-Host 'Leave this window open while you use Blitz. Ctrl+C stops blocking, and Blitz then hides to its tray.'
    }
}
Write-Host ''

if (-not (Test-Path -LiteralPath $BlitzPath -PathType Leaf)) {
    Write-Host "Error: Blitz.exe was not found at $BlitzPath. Pass -BlitzPath 'C:\path\to\Blitz.exe' if Blitz is installed somewhere else." -ForegroundColor Red
    exit 1
}

# The worker never closes a Blitz it did not start. (The tray app offers to, and asks first.)
if (Get-Process -Name Blitz -ErrorAction SilentlyContinue) {
    Write-Host 'Error: Blitz is already running. Quit Blitz from its system tray icon, then start it through Shield.' -ForegroundColor Red
    exit 1
}

try {
    $done = $false
    if (-not $UsePort) {
        $done = Start-PipeSession -BlitzPath $BlitzPath
        if ($done -and $script:RestartAfterUpdate) {
            # One relaunch after Blitz's own update; Invoke-UpdateRestart will not fire again.
            $script:RestartAfterUpdate = $false
            $done = Start-PipeSession -BlitzPath $BlitzPath
        }
        if (-not $done) {
            Write-Warning 'Falling back to the local TCP debugging port. Other programs on this PC may be able to reach it while Blitz runs.'
        }
    }
    if (-not $done) {
        Start-PortSession -BlitzPath $BlitzPath -Port $Port
    }
}
catch {
    Write-Host ("Error: {0}" -f (Format-ConnectionError -Exception $_.Exception)) -ForegroundColor Red
    exit 1
}
finally {
    if ($null -ne $script:Socket) {
        try { $script:Socket.Dispose() } catch { }
    }
    if ($script:BlocksObserved -eq 1) { Write-Log 'Session ended. Blocked 1 ad request.' }
    else { Write-Log "Session ended. Blocked $($script:BlocksObserved) ad requests." }
}
exit $script:ExitCode
