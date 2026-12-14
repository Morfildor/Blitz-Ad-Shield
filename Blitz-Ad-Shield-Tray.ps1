# Blitz Ad Shield tray controller (Windows PowerShell 5.1; .NET Framework WinForms).
# Runs the Blitz-Ad-Shield.ps1 worker in a hidden child PowerShell process.
# No administrator privileges, installers, network services, or changes to Blitz files.
# Keep this file ASCII-only: Windows PowerShell 5.1 reads BOM-less files as ANSI.
param(
    [string]$BlitzPath = "$env:LOCALAPPDATA\Programs\Blitz\Blitz.exe",
    [switch]$NoAutoStart
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:workerScript = Join-Path $PSScriptRoot 'Blitz-Ad-Shield.ps1'
$script:iconFile = Join-Path $PSScriptRoot 'Blitz-Ad-Shield.ico'
$script:dataDir = Join-Path $env:LOCALAPPDATA 'BlitzAdShield'
$script:logDir = Join-Path $script:dataDir 'Logs'
$script:trayLog = Join-Path $script:logDir 'tray.log'
$script:shell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script:worker = $null
$script:stdoutPath = $null
$script:stderrPath = $null
$script:logOffset = 0L
$script:logRemainder = ''
$script:state = 'idle'
$script:statusMessage = 'Starting...'
$script:connected = $false
$script:blocked = 0
$script:portFallback = $false
$script:stoppedByUser = $false
$script:shuttingDown = $false
$script:dialogDepth = 0
$script:unprotectedNoticeShown = $false
$script:updateScript = Join-Path $PSScriptRoot 'Update-Blitz-Ad-Shield.ps1'
$script:updateStateDir = Join-Path $script:dataDir 'Updater'
# The first check runs in the background shortly after start-up, then every six hours.
$script:nextUpdateCheck = (Get-Date).AddSeconds(20)
$script:nextStatePoll = [DateTime]::MinValue
$script:updateProcess = $null
$script:notifiedVersion = ''
$script:automaticInstallScheduled = $false
$script:autoInstallStamp = Join-Path $script:updateStateDir 'last-auto-install.json'
$script:settingsFile = Join-Path $script:dataDir 'settings.json'
$script:restartBlitzAfterUpdates = $true
# 'pipe' (default) keeps Blitz's debugging channel private; 'port' is the legacy localhost port.
$script:usePort = $false

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------
function Write-TrayLog {
    param([string]$Message)
    try {
        [void][IO.Directory]::CreateDirectory($script:logDir)
        $line = '{0:yyyy-MM-dd HH:mm:ss} {1}{2}' -f (Get-Date), $Message, [Environment]::NewLine
        [IO.File]::AppendAllText($script:trayLog, $line, [Text.Encoding]::UTF8)
    } catch { }
}

# An exception that escapes a WinForms event handler opens a crash dialog, so every
# handler runs through here: problems are logged and the tray keeps working.
function Invoke-Guarded {
    param([scriptblock]$Action, [string]$What = 'handler')
    try { & $Action }
    catch { Write-TrayLog ("{0} failed: {1}" -f $What, $_.Exception.Message) }
}

function Read-ShieldSettings {
    if (-not (Test-Path -LiteralPath $script:settingsFile -PathType Leaf)) { return }
    try {
        $preferences = Get-Content -LiteralPath $script:settingsFile -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($preferences.PSObject.Properties.Name -contains 'restartBlitzAfterUpdates' -and
            $preferences.restartBlitzAfterUpdates -is [bool]) {
            $script:restartBlitzAfterUpdates = [bool]$preferences.restartBlitzAfterUpdates
        }
        if ($preferences.PSObject.Properties.Name -contains 'connectionMode' -and
            [string]$preferences.connectionMode -eq 'port') {
            $script:usePort = $true
        }
    } catch {
        # Use the defaults if settings are unreadable.
    }
}

function Save-ShieldSettings {
    $parent = Split-Path -Parent $script:settingsFile
    [void][IO.Directory]::CreateDirectory($parent)
    $tmp = Join-Path $parent ("settings-" + [guid]::NewGuid().ToString('N') + ".tmp")
    try {
        $mode = 'pipe'
        if ($script:usePort) { $mode = 'port' }
        @{ restartBlitzAfterUpdates = $script:restartBlitzAfterUpdates; connectionMode = $mode } |
            ConvertTo-Json | Set-Content -LiteralPath $tmp -Encoding UTF8
        Move-Item -LiteralPath $tmp -Destination $script:settingsFile -Force
    }
    finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

# Keeps the newest session logs and drops the rest, so the folder cannot grow forever.
function Remove-OldLogs {
    param([string]$Directory, [int]$KeepSessions = 15, [int]$MaxAgeDays = 30)
    try {
        if (-not (Test-Path -LiteralPath $Directory -PathType Container)) { return }
        $logs = @(Get-ChildItem -LiteralPath $Directory -Filter 'shield-*.log' -File -ErrorAction Stop |
            Sort-Object -Property Name -Descending)
        $cutoff = (Get-Date).AddDays(-$MaxAgeDays)
        $index = 0
        foreach ($log in $logs) {
            $index++
            # Each session writes two files: the log and its error log.
            if ($index -gt ($KeepSessions * 2) -or $log.LastWriteTime -lt $cutoff) {
                Remove-Item -LiteralPath $log.FullName -Force -ErrorAction SilentlyContinue
            }
        }
        foreach ($name in @('tray.log', 'updater.log')) {
            $path = Join-Path $Directory $name
            if ((Test-Path -LiteralPath $path -PathType Leaf) -and (Get-Item -LiteralPath $path).Length -gt 262144) {
                Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            }
        }
    } catch { }
}

# Blitz installs per user by default; look in the usual places if it is not there.
function Resolve-BlitzPath {
    param([string]$Preferred)
    if ($Preferred -and (Test-Path -LiteralPath $Preferred -PathType Leaf)) { return $Preferred }
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    foreach ($root in @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
                        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
                        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')) {
        try {
            foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction Stop)) {
                $entry = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
                if ($null -eq $entry) { continue }
                $names = $entry.PSObject.Properties.Name
                if ($names -notcontains 'DisplayName' -or [string]$entry.DisplayName -notmatch '^Blitz(\s|$)') { continue }
                if ($names -contains 'InstallLocation' -and $entry.InstallLocation) {
                    [void]$candidates.Add((Join-Path ([string]$entry.InstallLocation) 'Blitz.exe'))
                }
            }
        } catch { }
    }
    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ($base) { [void]$candidates.Add((Join-Path $base 'Blitz\Blitz.exe')) }
    }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    return $Preferred
}

function Get-BlitzProcesses { @(Get-Process -Name Blitz -ErrorAction SilentlyContinue) }

function Test-BlitzRunning { return (@(Get-BlitzProcesses).Count -gt 0) }

# Closes the Blitz installed at $BlitzPath. Only ever called after the user said yes.
function Stop-Blitz {
    $deadline = (Get-Date).AddSeconds(10)
    do {
        $processes = @(Get-BlitzProcesses)
        if ($processes.Count -eq 0) { return $true }
        foreach ($process in $processes) {
            $path = $null
            try { $path = $process.Path } catch { }
            if ($path -and [string]::Equals($path, $BlitzPath, [StringComparison]::OrdinalIgnoreCase)) {
                try { $process.Kill() } catch { }
            }
            try { $process.Dispose() } catch { }
        }
        Start-Sleep -Milliseconds 300
    } while ((Get-Date) -lt $deadline)
    return (-not (Test-BlitzRunning))
}

# What one line of the worker's log means to the tray. $null for lines it ignores.
function ConvertFrom-WorkerLine {
    param([string]$Line)
    if (-not $Line) { return $null }
    $text = $Line -replace '^\d\d:\d\d:\d\d ', ''
    if ($text -match '^(Connected|Reconnected) to Blitz') { return @{ Kind = 'connected' } }
    if ($text -match '^Reconnecting to Blitz: restarting') { return @{ Kind = 'updating' } }
    if ($text -match '^Reconnecting to Blitz') { return @{ Kind = 'reconnecting' } }
    if ($text -match '^Blocked (\d+) ad requests? so far') { return @{ Kind = 'blocked'; Count = [int]$Matches[1] } }
    if ($text -match '^Session ended\. Blocked (\d+) ad requests?') { return @{ Kind = 'blocked'; Count = [int]$Matches[1] } }
    if ($text -match '^Blitz closed its connection') { return @{ Kind = 'closing' } }
    if ($text -match 'Falling back to the local TCP debugging port') { return @{ Kind = 'port' } }
    return $null
}

function Format-BlockedCount {
    param([int]$Count)
    if ($Count -eq 1) { return '1 ad request blocked' }
    return ('{0:N0} ad requests blocked' -f $Count)
}

function Test-RecentAutomaticUpdate {
    param(
        [Parameter(Mandatory = $true)][string]$VersionPath,
        [Parameter(Mandatory = $true)][string]$MarkerPath,
        [bool]$RestartEnabled = $true
    )
    if (-not (Test-Path -LiteralPath $VersionPath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $MarkerPath -PathType Leaf)) {
        return $false
    }
    try {
        $marker = Get-Content -LiteralPath $MarkerPath -Raw -ErrorAction Stop | ConvertFrom-Json
        $installedVersion = (Get-Content -LiteralPath $VersionPath -Raw -ErrorAction Stop).Trim()
        $targetVersion = [string]$marker.version
        if ($installedVersion -notmatch '^\d+\.\d+\.\d+$' -or $targetVersion -notmatch '^\d+\.\d+\.\d+$') {
            return $false
        }
        if ($installedVersion -cne $targetVersion) { return $false }

        $startedUtc = [DateTimeOffset]::Parse([string]$marker.timestamp).UtcDateTime
        $elapsed = ((Get-Date).ToUniversalTime() - $startedUtc).TotalMinutes
        if ($elapsed -lt 0 -or $elapsed -gt 5) { return $false }

        # VERSION must have been replaced after the old tray initiated the handoff.
        # This also prevents rebooting Blitz after a failed update.
        $versionWriteUtc = (Get-Item -LiteralPath $VersionPath).LastWriteTimeUtc
        if ($versionWriteUtc -lt $startedUtc.AddSeconds(-2)) { return $false }

        # Consume the one-time handoff marker to prevent repeated launches.
        Remove-Item -LiteralPath $MarkerPath -Force -ErrorAction Stop
        return $RestartEnabled
    }
    catch {
        return $false
    }
}

# ---------------------------------------------------------------------------
# Look and feel. The menu follows the Windows light or dark app theme.
# The drawing code is C# so painting stays smooth; the compiled assembly is
# cached next to the logs because compiling it costs most of a second.
# ---------------------------------------------------------------------------
$UiSource = @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.Windows.Forms;

public sealed class ShieldColors : ProfessionalColorTable
{
    public Color Back, Hover, Border, Line, Text, Muted, Accent;
    public override Color ToolStripDropDownBackground { get { return Back; } }
    public override Color ImageMarginGradientBegin { get { return Back; } }
    public override Color ImageMarginGradientMiddle { get { return Back; } }
    public override Color ImageMarginGradientEnd { get { return Back; } }
    public override Color MenuBorder { get { return Border; } }
    public override Color MenuItemBorder { get { return Hover; } }
    public override Color MenuItemSelected { get { return Hover; } }
    public override Color MenuItemSelectedGradientBegin { get { return Hover; } }
    public override Color MenuItemSelectedGradientEnd { get { return Hover; } }
    public override Color MenuItemPressedGradientBegin { get { return Hover; } }
    public override Color MenuItemPressedGradientMiddle { get { return Hover; } }
    public override Color MenuItemPressedGradientEnd { get { return Hover; } }
    public override Color SeparatorDark { get { return Line; } }
    public override Color SeparatorLight { get { return Line; } }
    public override Color CheckBackground { get { return Back; } }
    public override Color CheckSelectedBackground { get { return Hover; } }
    public override Color CheckPressedBackground { get { return Hover; } }
}

public sealed class ShieldRenderer : ToolStripProfessionalRenderer
{
    readonly ShieldColors c;
    public ShieldRenderer(ShieldColors colors) : base(colors) { c = colors; RoundedEdges = false; }

    public static GraphicsPath Rounded(RectangleF r, float radius)
    {
        float d = radius * 2f;
        GraphicsPath path = new GraphicsPath();
        path.AddArc(r.X, r.Y, d, d, 180, 90);
        path.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        path.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        path.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e)
    {
        if (!e.Item.Selected || !e.Item.Enabled) return;
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        RectangleF r = new RectangleF(5, 1, e.Item.Width - 10, e.Item.Height - 2);
        using (GraphicsPath path = Rounded(r, 5f))
        using (SolidBrush brush = new SolidBrush(c.Hover)) g.FillPath(brush, path);
    }

    protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e)
    {
        Color color = e.Item.Enabled ? c.Text : c.Muted;
        TextRenderer.DrawText(e.Graphics, e.Text, e.TextFont, e.TextRectangle, color, e.TextFormat);
    }

    protected override void OnRenderArrow(ToolStripArrowRenderEventArgs e)
    {
        e.ArrowColor = c.Muted;
        base.OnRenderArrow(e);
    }

    protected override void OnRenderItemCheck(ToolStripItemImageRenderEventArgs e)
    {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        Rectangle r = e.ImageRectangle;
        float cx = r.Left + r.Width / 2f, cy = r.Top + r.Height / 2f;
        using (Pen pen = new Pen(c.Accent, 2f))
        {
            pen.StartCap = LineCap.Round; pen.EndCap = LineCap.Round; pen.LineJoin = LineJoin.Round;
            g.DrawLines(pen, new PointF[] { new PointF(cx - 5f, cy), new PointF(cx - 1.5f, cy + 3.5f), new PointF(cx + 5f, cy - 4f) });
        }
    }

    protected override void OnRenderSeparator(ToolStripSeparatorRenderEventArgs e)
    {
        int y = e.Item.Height / 2;
        using (Pen pen = new Pen(c.Line)) e.Graphics.DrawLine(pen, 12, y, e.Item.Width - 12, y);
    }

    protected override void OnRenderImageMargin(ToolStripRenderEventArgs e) { }
}

// The block at the top of the menu: logo, name, version, and the live status.
public sealed class ShieldHeader : Control
{
    public Image Logo;
    public string Title = "", Version = "", Status = "", Detail = "";
    public Color Dot = Color.Gray, TextColor = Color.White, Muted = Color.Gray;
    readonly Font titleFont = new Font("Segoe UI Semibold", 10.5f);
    readonly Font statusFont = new Font("Segoe UI Semibold", 9.5f);
    readonly Font smallFont = new Font("Segoe UI", 8.25f);

    public ShieldHeader()
    {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer |
                 ControlStyles.UserPaint | ControlStyles.ResizeRedraw, true);
        Size = new Size(310, 92);
    }

    public void SetStatus(string status, string detail, Color dot)
    {
        Status = status; Detail = detail; Dot = dot;
        Invalidate();
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.Clear(BackColor);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.InterpolationMode = InterpolationMode.HighQualityBicubic;
        const TextFormatFlags flags = TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix | TextFormatFlags.EndEllipsis;
        int left = 23;
        if (Logo != null) { g.DrawImage(Logo, new Rectangle(20, 13, 40, 40)); left = 72; }
        Size versionSize = TextRenderer.MeasureText(g, Version, smallFont, Size.Empty, flags);
        TextRenderer.DrawText(g, Version, smallFont, new Point(Width - 20 - versionSize.Width, 17), Muted, flags);
        TextRenderer.DrawText(g, Title, titleFont, new Rectangle(left, 13, Width - left - 28 - versionSize.Width, 20), TextColor, flags);
        using (SolidBrush halo = new SolidBrush(Color.FromArgb(48, Dot))) g.FillEllipse(halo, left - 1, 36, 15, 15);
        using (SolidBrush dot = new SolidBrush(Dot)) g.FillEllipse(dot, left + 2, 39, 9, 9);
        TextRenderer.DrawText(g, Status, statusFont, new Rectangle(left + 20, 34, Width - left - 40, 20), TextColor, flags);
        TextRenderer.DrawText(g, Detail, smallFont, new Rectangle(23, 66, Width - 43, 18), Muted, flags);
    }
}

public static class ShieldNative
{
    [System.Runtime.InteropServices.DllImport("dwmapi.dll")]
    static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);

    // Asks Windows 10 (20H1+) and 11 for a dark title bar. Older builds ignore it.
    public static void UseDarkTitleBar(IntPtr hwnd)
    {
        try { int on = 1; DwmSetWindowAttribute(hwnd, 20, ref on, 4); }
        catch (Exception) { }
    }

    [System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
    static extern IntPtr LoadImage(IntPtr instance, string name, int type, int width, int height, int flags);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    static extern bool DestroyIcon(IntPtr handle);

    // Windows decodes the icon file itself (PNG-compressed frames included) and scales to the
    // requested size. System.Drawing.Icon misreads some of this icon's frames.
    public static Bitmap LoadIconBitmap(string path, int size)
    {
        IntPtr handle = LoadImage(IntPtr.Zero, path, 1, size, size, 0x10);
        if (handle == IntPtr.Zero) return null;
        try
        {
            Bitmap bitmap = new Bitmap(size, size, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
            using (Icon icon = Icon.FromHandle(handle))
            using (Graphics g = Graphics.FromImage(bitmap))
            {
                g.DrawIcon(icon, new Rectangle(0, 0, size, size));
            }
            return bitmap;
        }
        finally { DestroyIcon(handle); }
    }
}
'@

function Initialize-UiTypes {
    if ('ShieldHeader' -as [type]) { return }
    $references = @('System.Windows.Forms', 'System.Drawing')
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $hash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($UiSource))).Replace('-', '').Substring(0, 16) }
        finally { $sha.Dispose() }
        $cacheDir = Join-Path $script:dataDir 'Cache'
        $cached = Join-Path $cacheDir "ShieldUi-$hash.dll"
        if ([IO.File]::Exists($cached)) {
            [void][Reflection.Assembly]::LoadFrom($cached)
            if ('ShieldHeader' -as [type]) { return }
        }
        [void][IO.Directory]::CreateDirectory($cacheDir)
        Get-ChildItem -LiteralPath $cacheDir -Filter 'ShieldUi-*' -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue
        $building = Join-Path $cacheDir ("ShieldUi-build-" + [guid]::NewGuid().ToString('N') + '.dll')
        try {
            Add-Type -TypeDefinition $UiSource -Language CSharp -ReferencedAssemblies $references -OutputAssembly $building -OutputType Library -ErrorAction Stop
            Move-Item -LiteralPath $building -Destination $cached -Force -ErrorAction Stop
        }
        finally { Remove-Item -LiteralPath $building -Force -ErrorAction SilentlyContinue }
        [void][Reflection.Assembly]::LoadFrom($cached)
        if ('ShieldHeader' -as [type]) { return }
    }
    catch { }
    if ('ShieldHeader' -as [type]) { return }
    Add-Type -TypeDefinition $UiSource -Language CSharp -ReferencedAssemblies $references
}

function Get-ShieldPalette {
    $light = $false
    try {
        $value = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop
        $light = ([int]$value.AppsUseLightTheme -ne 0)
    } catch { }
    $html = { param([string]$Hex) [System.Drawing.ColorTranslator]::FromHtml($Hex) }
    if ($light) {
        return @{
            Dark = $false
            Back = (& $html '#FFFFFF'); Panel = (& $html '#F3F6FB'); Hover = (& $html '#E6EEF9'); Border = (& $html '#C9D3E3')
            Line = (& $html '#E3E8F0'); Text = (& $html '#14213A'); Muted = (& $html '#5D6B85'); Accent = (& $html '#0E8F7C')
            OnAccent = (& $html '#FFFFFF'); Good = (& $html '#12A56A'); Busy = (& $html '#C98A00'); Bad = (& $html '#D64545'); Idle = (& $html '#8792A6')
        }
    }
    return @{
        Dark = $true
        Back = (& $html '#111A2E'); Panel = (& $html '#0B1427'); Hover = (& $html '#1F2D4A'); Border = (& $html '#2F3E5C')
        Line = (& $html '#243350'); Text = (& $html '#F3F7FF'); Muted = (& $html '#9AAAC6'); Accent = (& $html '#77EAD5')
        OnAccent = (& $html '#0B1427'); Good = (& $html '#3DDC97'); Busy = (& $html '#F5B942'); Bad = (& $html '#FF6B6B'); Idle = (& $html '#7F8CA6')
    }
}

# The tray icon carries a status badge, so the state is visible without opening the menu.
function New-StateIcon {
    param([System.Drawing.Bitmap]$Base, [System.Drawing.Color]$Badge, [bool]$Dimmed = $false)
    $size = $Base.Width
    $bitmap = New-Object System.Drawing.Bitmap($size, $size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        if ($Dimmed) {
            # Greyed out and faded: protection is off.
            $matrix = New-Object System.Drawing.Imaging.ColorMatrix
            $matrix.Matrix00 = 0.33; $matrix.Matrix01 = 0.33; $matrix.Matrix02 = 0.33
            $matrix.Matrix10 = 0.33; $matrix.Matrix11 = 0.33; $matrix.Matrix12 = 0.33
            $matrix.Matrix20 = 0.33; $matrix.Matrix21 = 0.33; $matrix.Matrix22 = 0.33
            $matrix.Matrix33 = 0.6
            $attributes = New-Object System.Drawing.Imaging.ImageAttributes
            try {
                $attributes.SetColorMatrix($matrix)
                $graphics.DrawImage($Base, (New-Object System.Drawing.Rectangle(0, 0, $size, $size)), 0, 0, $size, $size, [System.Drawing.GraphicsUnit]::Pixel, $attributes)
            }
            finally { $attributes.Dispose() }
        } else {
            $graphics.DrawImage($Base, 0, 0, $size, $size)
        }
        if (-not $Badge.IsEmpty) {
            $diameter = [int][Math]::Round($size * 0.44)
            $origin = $size - $diameter - 1
            $ring = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 11, 20, 39))
            $fill = New-Object System.Drawing.SolidBrush($Badge)
            try {
                $graphics.FillEllipse($ring, $origin - 2, $origin - 2, $diameter + 3, $diameter + 3)
                $graphics.FillEllipse($fill, $origin, $origin, $diameter - 1, $diameter - 1)
            }
            finally { $ring.Dispose(); $fill.Dispose() }
        }
    }
    finally { $graphics.Dispose() }
    try { return [System.Drawing.Icon]::FromHandle($bitmap.GetHicon()) }
    finally { $bitmap.Dispose() }
}

# A themed message box. Returns the index of the button pressed; closing the
# window counts as the last button, which is always the "do nothing" choice.
function Show-ShieldDialog {
    param(
        [Parameter(Mandatory = $true)][string]$Heading,
        [Parameter(Mandatory = $true)][string]$Body,
        [Parameter(Mandatory = $true)][string[]]$Buttons
    )
    $palette = $script:palette
    $form = New-Object System.Windows.Forms.Form
    $fonts = New-Object 'System.Collections.Generic.List[System.Drawing.Font]'
    $script:dialogDepth++
    try {
        $form.Text = 'Blitz Ad Shield'
        $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $form.MaximizeBox = $false
        $form.MinimizeBox = $false
        $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
        $form.TopMost = $true
        $form.ShowInTaskbar = $true
        $form.BackColor = $palette.Back
        $form.ForeColor = $palette.Text
        if ($null -ne $script:icon) { $form.Icon = $script:icon }
        if ($palette.Dark) { try { [ShieldNative]::UseDarkTitleBar($form.Handle) } catch { } }

        $headingFont = New-Object System.Drawing.Font('Segoe UI Semibold', 13)
        $bodyFont = New-Object System.Drawing.Font('Segoe UI', 9.75)
        $buttonFont = New-Object System.Drawing.Font('Segoe UI Semibold', 9.5)
        $fonts.Add($headingFont); $fonts.Add($bodyFont); $fonts.Add($buttonFont)

        $width = 500
        $textLeft = 24
        if ($null -ne $script:logo) {
            $picture = New-Object System.Windows.Forms.PictureBox
            $picture.Image = $script:logo
            $picture.SizeMode = [System.Windows.Forms.PictureBoxSizeMode]::Zoom
            $picture.SetBounds(24, 24, 48, 48)
            $form.Controls.Add($picture)
            $textLeft = 90
        }
        $textWidth = $width - $textLeft - 28

        $headingLabel = New-Object System.Windows.Forms.Label
        $headingLabel.Text = $Heading
        $headingLabel.Font = $headingFont
        $headingLabel.UseMnemonic = $false
        $headingLabel.AutoSize = $true
        $headingLabel.MaximumSize = New-Object System.Drawing.Size($textWidth, 0)
        $headingLabel.Location = New-Object System.Drawing.Point($textLeft, 22)
        $form.Controls.Add($headingLabel)

        $bodyLabel = New-Object System.Windows.Forms.Label
        $bodyLabel.Text = $Body
        $bodyLabel.Font = $bodyFont
        $bodyLabel.ForeColor = $palette.Muted
        $bodyLabel.UseMnemonic = $false
        $bodyLabel.AutoSize = $true
        $bodyLabel.MaximumSize = New-Object System.Drawing.Size($textWidth, 0)
        $wrap = New-Object System.Drawing.Size($textWidth, 0)
        $bodyLabel.Location = New-Object System.Drawing.Point($textLeft, ($headingLabel.Top + $headingLabel.GetPreferredSize($wrap).Height + 10))
        $form.Controls.Add($bodyLabel)

        $barTop = [Math]::Max(($bodyLabel.Top + $bodyLabel.GetPreferredSize($wrap).Height + 26), 100)
        $bar = New-Object System.Windows.Forms.Panel
        $bar.BackColor = $palette.Panel
        $bar.SetBounds(0, $barTop, $width, 68)
        $form.Controls.Add($bar)
        $form.ClientSize = New-Object System.Drawing.Size($width, ($barTop + 68))

        $form.Tag = ($Buttons.Count - 1)
        $right = $width - 24
        for ($index = $Buttons.Count - 1; $index -ge 0; $index--) {
            $button = New-Object System.Windows.Forms.Button
            $button.Text = $Buttons[$index]
            $button.Font = $buttonFont
            $button.UseMnemonic = $false
            $button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
            $button.Cursor = [System.Windows.Forms.Cursors]::Hand
            $measured = [System.Windows.Forms.TextRenderer]::MeasureText($Buttons[$index], $buttonFont)
            $buttonWidth = [Math]::Max(96, $measured.Width + 36)
            $button.SetBounds(($right - $buttonWidth), 16, $buttonWidth, 36)
            $right -= ($buttonWidth + 10)
            if ($index -eq 0) {
                $button.BackColor = $palette.Accent
                $button.ForeColor = $palette.OnAccent
                $button.FlatAppearance.BorderSize = 0
                $form.AcceptButton = $button
            } else {
                $button.BackColor = $palette.Panel
                $button.ForeColor = $palette.Text
                $button.FlatAppearance.BorderColor = $palette.Border
                $button.FlatAppearance.BorderSize = 1
            }
            if ($index -eq ($Buttons.Count - 1) -and $Buttons.Count -gt 1) { $form.CancelButton = $button }
            $button.Tag = $index
            $button.Add_Click({
                param($source, $clickArgs)
                $owner = $source.FindForm()
                $owner.Tag = $source.Tag
                $owner.DialogResult = [System.Windows.Forms.DialogResult]::OK
                $owner.Close()
            })
            $button.TabIndex = $index
            $bar.Controls.Add($button)
        }
        $form.Add_Shown({ param($source, $shownArgs) $source.Activate() })
        [void]$form.ShowDialog()
        return [int]$form.Tag
    }
    finally {
        $script:dialogDepth--
        $form.Dispose()
        foreach ($font in $fonts) { $font.Dispose() }
    }
}

# ---------------------------------------------------------------------------
# Status
# ---------------------------------------------------------------------------
function Set-ShieldState {
    param([string]$State, [string]$Detail = '')
    $script:state = $State
    $title = 'Ready'
    $color = $script:palette.Idle
    $iconKey = 'idle'
    switch ($State) {
        'starting'     { $title = 'Starting Blitz...'; $color = $script:palette.Busy; $iconKey = 'busy'
                         if (-not $Detail) { $Detail = 'Ad blocking switches on as Blitz opens.' } }
        'protected'    { $title = 'Protected'; $color = $script:palette.Good; $iconKey = 'good'
                         if (-not $Detail) {
                             $Detail = 'Blitz is running with ads hidden.'
                             if ($script:blocked -gt 0) { $Detail = 'Ads hidden. ' + (Format-BlockedCount $script:blocked) + '.' }
                         } }
        'reconnecting' { $title = 'Reconnecting to Blitz...'; $color = $script:palette.Busy; $iconKey = 'busy'
                         if (-not $Detail) { $Detail = 'Blitz keeps running while Shield reconnects.' } }
        'updating'     { $title = 'Restarting Blitz...'; $color = $script:palette.Busy; $iconKey = 'busy'
                         if (-not $Detail) { $Detail = 'Blitz updated itself. Reopening it with ad blocking.' } }
        'closing'      { $title = 'Blitz closed'; $color = $script:palette.Busy; $iconKey = 'busy'
                         if (-not $Detail) { $Detail = 'Finishing up...' } }
        'unprotected'  { $title = 'Not protected'; $color = $script:palette.Bad; $iconKey = 'bad'
                         if (-not $Detail) { $Detail = 'Blitz is running without ad blocking.' } }
        'error'        { $title = 'Something went wrong'; $color = $script:palette.Bad; $iconKey = 'bad'
                         if (-not $Detail) { $Detail = 'Open the logs folder for details.' } }
        default        { if (-not $Detail) { $Detail = 'Blitz is closed. Start it here to keep it ad-free.' } }
    }
    $script:statusMessage = $title
    if ($null -ne $script:header) { $script:header.SetStatus($title, $Detail, $color) }
    if ($null -ne $script:tray) {
        if ($script:stateIcons.ContainsKey($iconKey)) { $script:tray.Icon = $script:stateIcons[$iconKey] }
        $text = "Blitz Ad Shield - $title"
        # Windows shell tooltip max length is 63 characters.
        $script:tray.Text = $text.Substring(0, [Math]::Min($text.Length, 63))
    }
    Update-MenuActions
}

function Update-MenuActions {
    if ($null -eq $script:startItem) { return }
    $running = Worker-IsRunning
    $script:stopItem.Visible = $running
    $script:startItem.Visible = (-not $running)
    if ($script:state -eq 'unprotected') { $script:startItem.Text = 'Restart Blitz with ad blocking' }
    else { $script:startItem.Text = 'Start Blitz with ad blocking' }
}

function Show-ShieldNotice {
    param([string]$Message, [bool]$Warning = $false)
    if ($null -eq $script:tray) { return }
    $kind = [System.Windows.Forms.ToolTipIcon]::Info
    if ($Warning) { $kind = [System.Windows.Forms.ToolTipIcon]::Warning }
    $script:tray.ShowBalloonTip(5000, 'Blitz Ad Shield', $Message, $kind)
}

function Worker-IsRunning {
    if ($null -eq $script:worker) { return $false }
    try { return (-not $script:worker.HasExited) }
    catch { return $false }
}

# New complete lines the worker wrote since the last call.
function Read-WorkerLogDelta {
    if (-not $script:stdoutPath) { return @() }
    try {
        $count = 0
        $buffer = $null
        $stream = New-Object System.IO.FileStream($script:stdoutPath, [IO.FileMode]::Open, [IO.FileAccess]::Read,
            ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {
            if ($stream.Length -le $script:logOffset) { return @() }
            [void]$stream.Seek($script:logOffset, [IO.SeekOrigin]::Begin)
            $buffer = New-Object byte[] ([int][Math]::Min($stream.Length - $script:logOffset, 262144))
            $count = $stream.Read($buffer, 0, $buffer.Length)
            $script:logOffset += $count
        }
        finally { $stream.Dispose() }
        if ($count -le 0) { return @() }
        $parts = @(($script:logRemainder + [Text.Encoding]::UTF8.GetString($buffer, 0, $count)) -split "`r?`n")
        # The last piece is an unfinished line (or empty): keep it for next time.
        $script:logRemainder = $parts[$parts.Count - 1]
        if ($parts.Count -lt 2) { return @() }
        return @($parts[0..($parts.Count - 2)])
    }
    catch { return @() }
}

function Update-FromWorkerLog {
    foreach ($line in @(Read-WorkerLogDelta)) {
        $entry = ConvertFrom-WorkerLine -Line $line
        if ($null -eq $entry) { continue }
        switch ($entry.Kind) {
            'connected'    { $script:connected = $true; Set-ShieldState 'protected' }
            'reconnecting' { Set-ShieldState 'reconnecting' }
            'updating'     { Set-ShieldState 'updating' }
            'closing'      { Set-ShieldState 'closing' }
            'port'         { $script:portFallback = $true }
            'blocked'      {
                $script:blocked = [int]$entry['Count']
                if ($script:state -eq 'protected') { Set-ShieldState 'protected' }
            }
        }
    }
}

function Get-LatestWorkerMessage {
    $entries = @()
    foreach ($path in @($script:stderrPath, $script:stdoutPath)) {
        if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try {
            $entries += @(Get-Content -LiteralPath $path -Tail 12 -ErrorAction Stop)
        } catch { }
    }
    $lines = @($entries | Where-Object { $_ -and $_.Trim() })
    if ($lines.Count -eq 0) { return '' }
    # Prefer a useful error line over PowerShell diagnostic formatting.
    $errors = @($lines | Where-Object { $_ -match '(?i)error:|exception:|not found|already running|did not expose|cannot find|failed:' })
    $message = [string]$lines[-1]
    if ($errors.Count -gt 0) { $message = [string]$errors[-1] }
    return (($message -replace '^\d\d:\d\d:\d\d ', '') -replace '^(?i)error:\s*', '').Trim()
}

function Start-Shield {
    if (Worker-IsRunning) { return }
    if (-not (Test-Path -LiteralPath $script:workerScript -PathType Leaf)) {
        Set-ShieldState 'error' 'Blitz-Ad-Shield.ps1 is missing from the Shield folder.'
        Show-ShieldNotice 'Blitz-Ad-Shield.ps1 is missing from the Shield folder. Download Blitz Ad Shield again.' $true
        return
    }
    $script:BlitzPath = Resolve-BlitzPath -Preferred $BlitzPath
    if (-not (Test-Path -LiteralPath $BlitzPath -PathType Leaf)) {
        Set-ShieldState 'error' 'Blitz is not installed where Shield expects it.'
        [void](Show-ShieldDialog -Heading 'Blitz was not found' -Buttons @('OK') -Body (
            "Shield looked for Blitz here:`n$BlitzPath`n`nInstall the Blitz desktop app, then start Shield again. " +
            'If Blitz is installed somewhere else, see "Alternative launch options" in the README.'))
        return
    }
    if (Test-BlitzRunning) {
        $choice = Show-ShieldDialog -Heading 'Blitz is already running' -Buttons @('Restart Blitz', 'Not now') -Body (
            "It was started without Shield, so it is showing ads.`n`n" +
            'Shield can restart Blitz now with ad blocking on. Blitz will close and reopen; your game is not affected.')
        if ($choice -ne 0) {
            $script:unprotectedNoticeShown = $true
            Set-ShieldState 'unprotected'
            return
        }
        Set-ShieldState 'starting' 'Closing Blitz so it can reopen with ad blocking...'
        if (-not (Stop-Blitz)) {
            Set-ShieldState 'unprotected' 'Blitz could not be closed. Quit it from its tray icon.'
            Show-ShieldNotice 'Blitz could not be closed. Quit Blitz from its own tray icon, then start it from the shield icon.' $true
            return
        }
    }

    [void][IO.Directory]::CreateDirectory($script:logDir)
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss-fff')
    $script:stdoutPath = Join-Path $script:logDir "shield-$stamp.log"
    $script:stderrPath = Join-Path $script:logDir "shield-$stamp-errors.log"
    $script:logOffset = 0L
    $script:logRemainder = ''
    $script:connected = $false
    $script:blocked = 0
    $script:portFallback = $false
    $script:stoppedByUser = $false
    $script:unprotectedNoticeShown = $false
    try {
        # Start-Process redirects both streams into local log files.
        $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -BlitzPath "{1}"' -f $script:workerScript, $BlitzPath
        if ($script:usePort) { $arguments += ' -UsePort' }
        $script:worker = Start-Process -FilePath $script:shell -ArgumentList $arguments -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput $script:stdoutPath -RedirectStandardError $script:stderrPath
        # Windows PowerShell returns a blank ExitCode unless the process handle is cached
        # while the process runs, and a blank code looked like a crash on every clean exit.
        $null = $script:worker.Handle
        Set-ShieldState 'starting'
    }
    catch {
        $script:worker = $null
        Set-ShieldState 'error' 'Shield could not start its blocker.'
        Show-ShieldNotice "Shield could not start its blocker: $($_.Exception.Message)" $true
    }
}

# Ending the worker makes Blitz hide to its tray and run unfiltered, so ask first.
function Confirm-StopShield {
    if (-not (Worker-IsRunning) -or -not (Test-BlitzRunning)) { return $true }
    $choice = Show-ShieldDialog -Heading 'Stop ad blocking?' -Buttons @('Stop blocking', 'Keep blocking') -Body (
        'Blitz stays open (it may hide to its system tray) and its ads come back. ' +
        'To block ads again, restart Blitz from the shield icon.')
    return ($choice -eq 0)
}

function Stop-Shield {
    if (Worker-IsRunning) {
        $script:stoppedByUser = $true
        try { $script:worker.Kill() } catch { }
        try { $script:worker.WaitForExit(1800) | Out-Null } catch { }
    }
    if ($script:shuttingDown) { return }
    if (Test-BlitzRunning) {
        $script:unprotectedNoticeShown = $true
        Set-ShieldState 'unprotected' 'Ad blocking is off. Blitz is still running.'
    } else {
        Set-ShieldState 'idle'
    }
}

# ---------------------------------------------------------------------------
# Updates
# ---------------------------------------------------------------------------
function Start-UpdateCheck {
    if (-not (Test-Path -LiteralPath $script:updateScript -PathType Leaf)) { return }
    if ($null -ne $script:updateProcess) {
        try { if (-not $script:updateProcess.HasExited) { return } }
        catch { }
        try { $script:updateProcess.Dispose() } catch { }
        $script:updateProcess = $null
    }
    $script:nextUpdateCheck = (Get-Date).AddHours(6)
    try {
        [void][IO.Directory]::CreateDirectory($script:logDir)
        $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Mode Stage -InstallDir "{1}"' -f $script:updateScript, $PSScriptRoot
        $outLog = Join-Path $script:logDir 'update-check.log'
        $errorLog = Join-Path $script:logDir 'update-check-errors.log'
        $script:updateProcess = Start-Process -FilePath $script:shell -ArgumentList $arguments -WindowStyle Hidden -PassThru -RedirectStandardOutput $outLog -RedirectStandardError $errorLog
        $script:updateInfoItem.Text = 'Updates: checking GitHub...'
    }
    catch {
        $script:updateInfoItem.Text = 'Updates: check unavailable'
    }
}

function Start-AutomaticInstallIfIdle {
    if ($script:shuttingDown -or $script:automaticInstallScheduled) { return }
    if ((Worker-IsRunning) -or $script:dialogDepth -gt 0) { return }
    if (Test-BlitzRunning) { return }
    $pendingFile = Join-Path $script:updateStateDir 'pending.json'
    if (-not (Test-Path -LiteralPath $pendingFile -PathType Leaf)) { return }
    $launcher = Join-Path $PSScriptRoot 'Start-Blitz-Ad-Shield.ps1'
    if (-not (Test-Path -LiteralPath $launcher -PathType Leaf)) { return }

    try {
        $pending = Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json
        $localVersion = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'VERSION') -Raw).Trim()
        $pendingVersion = [string]$pending.version
        if ($pendingVersion -notmatch '^\d+\.\d+\.\d+$') { return }
        if ([version]$pendingVersion -le [version]$localVersion) { return }

        # Never loop indefinitely if a broken update repeatedly fails to install.
        if (Test-Path -LiteralPath $script:autoInstallStamp -PathType Leaf) {
            try {
                $stamp = Get-Content -LiteralPath $script:autoInstallStamp -Raw | ConvertFrom-Json
                $lastAttempt = [DateTime]::Parse([string]$stamp.timestamp).ToUniversalTime()
                if ([string]$stamp.version -eq $pendingVersion -and ((Get-Date).ToUniversalTime() - $lastAttempt).TotalHours -lt 6) {
                    return
                }
            } catch { }
        }
        [void][IO.Directory]::CreateDirectory($script:updateStateDir)
        @{ version = $pendingVersion; timestamp = (Get-Date).ToUniversalTime().ToString('o') } |
            ConvertTo-Json | Set-Content -LiteralPath $script:autoInstallStamp -Encoding UTF8

        $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -WaitForPid {1} -NoAutoStart -BlitzPath "{2}"' -f $launcher, $PID, $BlitzPath
        $logOut = Join-Path $script:logDir 'automatic-install.log'
        $logError = Join-Path $script:logDir 'automatic-install-errors.log'
        $script:automaticInstallScheduled = $true
        $child = Start-Process -FilePath $script:shell -ArgumentList $arguments -WindowStyle Hidden -PassThru -RedirectStandardOutput $logOut -RedirectStandardError $logError
        if ($null -eq $child) { throw 'Failed to launch automatic installation helper.' }
        $child.Dispose()
        Set-ShieldState 'idle' "Installing Shield v$pendingVersion..."
        $script:shuttingDown = $true
        $script:context.ExitThread()
    }
    catch {
        $script:automaticInstallScheduled = $false
        Write-TrayLog "Automatic update handoff failed: $($_.Exception.Message)"
    }
}

function Poll-Updates {
    $checking = $false
    if ($null -ne $script:updateProcess) {
        try {
            if (-not $script:updateProcess.HasExited) {
                $checking = $true
            } else {
                $script:updateProcess.Dispose()
                $script:updateProcess = $null
            }
        }
        catch {
            $script:updateProcess = $null
        }
    }

    if ($checking) {
        $script:updateInfoItem.Text = 'Updates: checking GitHub...'
    } else {
        # The updater writes this file only after completing a network check.
        # Do not assume "up to date" merely because the helper process exited.
        $state = $null
        $statusFile = Join-Path $script:updateStateDir 'status.json'
        if (Test-Path -LiteralPath $statusFile -PathType Leaf) {
            try {
                $state = Get-Content -LiteralPath $statusFile -Raw -ErrorAction Stop | ConvertFrom-Json
                $checked = [DateTimeOffset]::Parse([string]$state.checkedAt).ToLocalTime()
                $script:lastCheckedItem.Text = 'Last check: ' + $checked.ToString('dd MMM HH:mm')
            } catch {
                $state = $null
                $script:lastCheckedItem.Text = 'Last check: unavailable'
            }
        }
        $updateText = 'Updates: not checked yet'
        if ($null -ne $state) {
            switch ([string]$state.status) {
                'up-to-date' { $updateText = 'Updates: up to date' }
                'installed' { $updateText = 'Updates: installed' }
                'ready' { $updateText = 'Updates: ready to install' }
                'error' { $updateText = 'Updates: check failed (see logs)' }
                default { $updateText = 'Updates: status unknown' }
            }
        }

        # Pending update takes priority over a failed or stale network check.
        $pendingFile = Join-Path $script:updateStateDir 'pending.json'
        if (Test-Path -LiteralPath $pendingFile -PathType Leaf) {
            try {
                $pending = Get-Content -LiteralPath $pendingFile -Raw -ErrorAction Stop | ConvertFrom-Json
                $currentVersion = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'VERSION') -Raw).Trim()
                $pendingVersion = [string]$pending.version
                if ($pendingVersion -match '^\d+\.\d+\.\d+$' -and [version]$pendingVersion -gt [version]$currentVersion) {
                    $updateText = "Updates: v$pendingVersion downloaded"
                    if ($script:notifiedVersion -ne $pendingVersion) {
                        $script:notifiedVersion = $pendingVersion
                        $restartNote = 'Shield installs it after you close Blitz.'
                        if ($script:restartBlitzAfterUpdates) { $restartNote = 'Shield installs it after you close Blitz, then reopens Blitz.' }
                        Show-ShieldNotice "Shield v$pendingVersion is downloaded. $restartNote"
                    }
                }
            } catch { }
        }
        $script:updateInfoItem.Text = $updateText
    }
    if ((Get-Date) -ge $script:nextUpdateCheck) { Start-UpdateCheck }
    if ($null -eq $script:updateProcess -and -not $script:automaticInstallScheduled) {
        Start-AutomaticInstallIfIdle
    }
}

# While Shield has no worker running, notice Blitz being opened or closed on its own.
function Update-IdleState {
    if (Worker-IsRunning) { return }
    if ($script:state -notin @('idle', 'unprotected')) { return }
    $running = Test-BlitzRunning
    if ($running -and $script:state -eq 'idle') {
        Set-ShieldState 'unprotected' 'Blitz was started without Shield, so it shows ads.'
        if (-not $script:unprotectedNoticeShown) {
            $script:unprotectedNoticeShown = $true
            Show-ShieldNotice 'Blitz was started without Shield, so it is showing ads. Click the shield icon to restart it with ad blocking.' $true
        }
    }
    elseif (-not $running -and $script:state -eq 'unprotected') {
        $script:unprotectedNoticeShown = $false
        Set-ShieldState 'idle'
    }
}

# The worker process has ended: work out why and show it.
function Complete-WorkerExit {
    Update-FromWorkerLog
    $exitCode = 1
    try { $exitCode = $script:worker.ExitCode } catch { }
    try { $script:worker.Dispose() } catch { }
    $script:worker = $null
    if ($script:shuttingDown -or $script:stoppedByUser) { Update-MenuActions; return }
    if ($exitCode -eq 0 -and $script:connected) {
        $detail = 'Blitz is closed. Start it here to keep it ad-free.'
        if ($script:blocked -gt 0) { $detail = 'Blitz is closed. Last session: ' + (Format-BlockedCount $script:blocked) + '.' }
        Set-ShieldState 'idle' $detail
    }
    elseif ($exitCode -eq 2 -or ($exitCode -eq 0 -and (Test-BlitzRunning))) {
        $script:unprotectedNoticeShown = $true
        Set-ShieldState 'unprotected' 'Shield lost its connection. Blitz is showing ads.'
        Show-ShieldNotice 'Shield lost its connection to Blitz, so ads are back. Click the shield icon to restart Blitz with ad blocking.' $true
    }
    else {
        $detail = Get-LatestWorkerMessage
        if (-not $detail) { $detail = 'Open the logs folder for details.' }
        if ($detail.Length -gt 180) { $detail = $detail.Substring(0, 180) }
        Set-ShieldState 'error' $detail
        Show-ShieldNotice "Ad blocking stopped: $detail" $true
    }
}

function Invoke-ShieldTick {
    if ($script:shuttingDown -or $script:dialogDepth -gt 0) { return }
    # A second launch of Shield asks this one to act instead of starting twice.
    if ($null -ne $script:activateEvent -and $script:activateEvent.WaitOne(0)) {
        if (Worker-IsRunning) { Show-ShieldNotice "Shield is already running. Status: $script:statusMessage" }
        else { Start-Shield }
    }
    # Update state lives in small JSON files, so poll it every 15 seconds.
    # Follow a running update check on every tick.
    if ($null -ne $script:updateProcess -or (Get-Date) -ge $script:nextStatePoll) {
        $script:nextStatePoll = (Get-Date).AddSeconds(15)
        Poll-Updates
        if ($script:shuttingDown) { return }
        Update-IdleState
    }
    if ($null -eq $script:worker) { return }
    if (Worker-IsRunning) { Update-FromWorkerLog }
    else { Complete-WorkerExit }
}

# ---------------------------------------------------------------------------
# Tray icon and menu
# ---------------------------------------------------------------------------
function Initialize-ShieldUi {
    param([string]$DisplayVersion)
    Initialize-UiTypes
    $script:palette = Get-ShieldPalette
    $palette = $script:palette

    $script:icon = $null
    $script:logo = $null
    $script:stateIcons = @{}
    $base = $null
    try {
        if (Test-Path -LiteralPath $script:iconFile -PathType Leaf) {
            $script:icon = New-Object System.Drawing.Icon($script:iconFile)
            try { $script:logo = [ShieldNative]::LoadIconBitmap($script:iconFile, 64) } catch { $script:logo = $null }
            $base = [ShieldNative]::LoadIconBitmap($script:iconFile, 32)
        }
        if (-not $base) { $base = [System.Drawing.SystemIcons]::Shield.ToBitmap() }
        $script:stateIcons['good'] = New-StateIcon -Base $base -Badge $palette.Good
        $script:stateIcons['busy'] = New-StateIcon -Base $base -Badge $palette.Busy
        $script:stateIcons['bad'] = New-StateIcon -Base $base -Badge $palette.Bad
        $script:stateIcons['idle'] = New-StateIcon -Base $base -Badge ([System.Drawing.Color]::Empty) -Dimmed $true
    }
    catch { Write-TrayLog "Could not prepare the tray icons: $($_.Exception.Message)" }
    finally { if ($null -ne $base) { $base.Dispose() } }

    $colors = New-Object ShieldColors
    $colors.Back = $palette.Back; $colors.Hover = $palette.Hover; $colors.Border = $palette.Border
    $colors.Line = $palette.Line; $colors.Text = $palette.Text; $colors.Muted = $palette.Muted; $colors.Accent = $palette.Accent
    $script:renderer = New-Object ShieldRenderer($colors)
    $script:menuFont = New-Object System.Drawing.Font('Segoe UI', 9.75)

    $script:menu = New-Object System.Windows.Forms.ContextMenuStrip
    $script:menu.Renderer = $script:renderer
    $script:menu.BackColor = $palette.Back
    $script:menu.ForeColor = $palette.Text
    $script:menu.Font = $script:menuFont
    $script:menu.ShowImageMargin = $false
    $script:menu.ShowCheckMargin = $false
    $script:menu.Padding = New-Object System.Windows.Forms.Padding(0, 0, 0, 5)

    $script:header = New-Object ShieldHeader
    $script:header.BackColor = $palette.Back
    $script:header.TextColor = $palette.Text
    $script:header.Muted = $palette.Muted
    $script:header.Logo = $script:logo
    $script:header.Title = 'Blitz Ad Shield'
    $script:header.Version = "v$DisplayVersion"
    $headerHost = New-Object System.Windows.Forms.ToolStripControlHost($script:header)
    $headerHost.AutoSize = $false
    $headerHost.Size = $script:header.Size
    $headerHost.Margin = [System.Windows.Forms.Padding]::Empty
    $headerHost.Padding = [System.Windows.Forms.Padding]::Empty

    $itemPadding = New-Object System.Windows.Forms.Padding(12, 5, 12, 5)
    $newItem = {
        param([string]$Text)
        $item = New-Object System.Windows.Forms.ToolStripMenuItem($Text)
        $item.Padding = $itemPadding
        return $item
    }
    $script:startItem = & $newItem 'Start Blitz with ad blocking'
    $script:stopItem = & $newItem 'Stop ad blocking'
    $script:updatesItem = & $newItem 'Updates'
    $script:logsItem = & $newItem 'Open logs folder'
    $script:exitItem = & $newItem 'Exit Shield'

    # Display the installed version so updates can be verified without opening files.
    $script:updateInfoItem = & $newItem 'Updates: not checked yet'
    $script:updateInfoItem.Enabled = $false
    $script:lastCheckedItem = & $newItem 'Last check: not yet'
    $script:lastCheckedItem.Enabled = $false
    $script:versionItem = & $newItem "Version: $displayVersion"
    $script:versionItem.Enabled = $false
    $script:checkUpdatesItem = & $newItem 'Check for updates now'
    $script:restartBlitzItem = & $newItem 'Restart Blitz after updates'
    $script:restartBlitzItem.CheckOnClick = $true
    $script:restartBlitzItem.Checked = $script:restartBlitzAfterUpdates

    $dropDown = $script:updatesItem.DropDown
    $dropDown.Renderer = $script:renderer
    $dropDown.BackColor = $palette.Back
    $dropDown.ForeColor = $palette.Text
    $dropDown.Font = $script:menuFont
    $dropDown.ShowImageMargin = $false
    $dropDown.ShowCheckMargin = $true
    $dropDown.Padding = New-Object System.Windows.Forms.Padding(0, 5, 0, 5)
    [void]$dropDown.Items.Add($script:updateInfoItem)
    [void]$dropDown.Items.Add($script:lastCheckedItem)
    [void]$dropDown.Items.Add($script:versionItem)
    [void]$dropDown.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    [void]$dropDown.Items.Add($script:checkUpdatesItem)
    [void]$dropDown.Items.Add($script:restartBlitzItem)

    [void]$script:menu.Items.Add($headerHost)
    [void]$script:menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    [void]$script:menu.Items.Add($script:startItem)
    [void]$script:menu.Items.Add($script:stopItem)
    [void]$script:menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    [void]$script:menu.Items.Add($script:updatesItem)
    [void]$script:menu.Items.Add($script:logsItem)
    [void]$script:menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    [void]$script:menu.Items.Add($script:exitItem)

    $script:tray = New-Object System.Windows.Forms.NotifyIcon
    if ($null -ne $script:icon) { $script:tray.Icon = $script:icon }
    else { $script:tray.Icon = [System.Drawing.SystemIcons]::Shield }
    $script:tray.ContextMenuStrip = $script:menu
    $script:tray.Text = 'Blitz Ad Shield'
}

function Register-ShieldEvents {
    $script:startItem.Add_Click({ Invoke-Guarded { Start-Shield } 'Start' })
    $script:stopItem.Add_Click({
        Invoke-Guarded {
            if (-not (Confirm-StopShield)) { return }
            Stop-Shield
        } 'Stop'
    })
    $script:checkUpdatesItem.Add_Click({ Invoke-Guarded { Start-UpdateCheck } 'Update check' })
    $script:restartBlitzItem.Add_Click({
        Invoke-Guarded {
            $script:restartBlitzAfterUpdates = [bool]$script:restartBlitzItem.Checked
            try { Save-ShieldSettings }
            catch { Show-ShieldNotice 'That setting could not be saved, so it may reset next time.' $true }
        } 'Restart preference'
    })
    $script:logsItem.Add_Click({
        Invoke-Guarded {
            [void][IO.Directory]::CreateDirectory($script:logDir)
            Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $script:logDir) | Out-Null
        } 'Open logs'
    })
    $script:exitItem.Add_Click({
        Invoke-Guarded {
            $closeBlitz = $false
            if ((Worker-IsRunning) -and (Test-BlitzRunning)) {
                $choice = Show-ShieldDialog -Heading 'Exit Blitz Ad Shield?' -Buttons @('Exit and close Blitz', 'Exit, keep Blitz open', 'Cancel') -Body (
                    'Blitz is still open. Without Shield it hides to its system tray and its ads come back.')
                if ($choice -eq 2) { return }
                $closeBlitz = ($choice -eq 0)
            }
            $script:shuttingDown = $true
            Stop-Shield
            if ($closeBlitz) { [void](Stop-Blitz) }
            $script:context.ExitThread()
        } 'Exit'
    })
    # Refresh the wording just before the menu shows.
    $script:menu.Add_Opening({ Invoke-Guarded { Update-IdleState; Update-MenuActions } 'Menu' })
    # A left click opens the same menu as a right click.
    $script:tray.Add_MouseUp({
        param($source, $mouse)
        Invoke-Guarded {
            if ($mouse.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
            $show = [System.Windows.Forms.NotifyIcon].GetMethod('ShowContextMenu',
                [System.Reflection.BindingFlags]'Instance, NonPublic')
            if ($null -ne $show) { [void]$show.Invoke($script:tray, $null) }
        } 'Tray click'
    })
    $script:timer.Add_Tick({ Invoke-Guarded { Invoke-ShieldTick } 'Timer' })
}

# Dot-sourcing this file (for tests) loads the functions without starting the tray.
if ($MyInvocation.InvocationName -eq '.') { return }

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
[System.Windows.Forms.Application]::EnableVisualStyles()
Read-ShieldSettings

# Only one controller per logged-in Windows session. A second launch tells the
# first one to start Blitz, which is what double-clicking the launcher again means.
$script:activateEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, 'Local\BlitzAdShield_Activate_01')
$createdNew = $false
$script:mutex = [System.Threading.Mutex]::new($true, 'Local\BlitzAdShield_Tray_02', [ref]$createdNew)
if (-not $createdNew) {
    if (-not $NoAutoStart) { try { [void]$script:activateEvent.Set() } catch { } }
    $script:activateEvent.Dispose()
    $script:mutex.Dispose()
    exit 0
}

$versionFile = Join-Path $PSScriptRoot 'VERSION'
$displayVersion = 'unknown'
if (Test-Path -LiteralPath $versionFile -PathType Leaf) {
    try { $displayVersion = (Get-Content -LiteralPath $versionFile -Raw -ErrorAction Stop).Trim() }
    catch { }
}

$script:context = New-Object System.Windows.Forms.ApplicationContext
$script:timer = New-Object System.Windows.Forms.Timer
$script:timer.Interval = 700
$script:tray = $null
$script:header = $null
$script:startItem = $null
$script:menu = $null
$script:icon = $null

try {
    Remove-OldLogs -Directory $script:logDir
    Initialize-ShieldUi -DisplayVersion $displayVersion
    Register-ShieldEvents
    $script:tray.Visible = $true
    Set-ShieldState 'idle'
    $script:timer.Start()
    $relaunch = $false
    if ($NoAutoStart) {
        $relaunch = Test-RecentAutomaticUpdate -VersionPath $versionFile -MarkerPath $script:autoInstallStamp -RestartEnabled $script:restartBlitzAfterUpdates
    }
    if ($NoAutoStart -and -not $relaunch) {
        Update-IdleState
    } else {
        Start-Shield
    }
    [System.Windows.Forms.Application]::Run($script:context)
}
catch {
    Write-TrayLog "The tray stopped unexpectedly: $($_.Exception.Message)"
    throw
}
finally {
    $script:shuttingDown = $true
    $script:timer.Stop()
    if ($null -ne $script:updateProcess) { try { $script:updateProcess.Dispose() } catch { } }
    if (Worker-IsRunning) { Stop-Shield }
    if ($null -ne $script:worker) { try { $script:worker.Dispose() } catch { } }
    $script:timer.Dispose()
    if ($null -ne $script:tray) {
        $script:tray.Visible = $false
        $script:tray.Dispose()
    }
    if ($null -ne $script:menu) { $script:menu.Dispose() }
    if ($null -ne $script:icon) { $script:icon.Dispose() }
    $script:context.Dispose()
    $script:activateEvent.Dispose()
    try { $script:mutex.ReleaseMutex() } catch { }
    $script:mutex.Dispose()
}
