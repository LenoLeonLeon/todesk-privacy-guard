#Requires -Version 7.0
<#
    overlay.ps1  —  ToDesk 远程协助时的本地黑屏保护层

    作用：在被远程操控时，用无边框置顶全屏黑色窗口盖住本地物理屏幕并显示中文提示，
          同时通过 SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE) 让该窗口
          对屏幕抓取 API（BitBlt / Graphics.CopyFromScreen）不可见 ——
          于是 ToDesk 抓屏抓到的是窗口背后的真实桌面，远程端照常操作，
          而本地显示器只看到黑屏提示。

    用法：
      pwsh overlay.ps1 -Show    # 启动并常驻，PID 写入 overlay.pid
      pwsh overlay.ps1 -Hide    # 结束已有覆盖层，删除 overlay.pid（-Stop 为别名）
      pwsh overlay.ps1 -Show -NoExclude           # 诊断用：不设置抓屏排除（负向对照）
      pwsh overlay.ps1 -Show -NoClickThrough      # 诊断用：不置 WS_EX_TRANSPARENT（输入吞没负向对照）
      pwsh overlay.ps1 -Show -DurationSeconds 60  # 安全阀：N 秒后自动退出（0=不自动退出）

    输入让路（第 2 轮返工）：覆盖层窗口带 WS_EX_TRANSPARENT | WS_EX_LAYERED |
      WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW —— 命中测试透明让鼠标点击直达下层应用，
      不激活让键盘焦点永远留在下层应用；窗口自身不拦任何 WM_MOUSE*/WM_KEY*，
      只吞 WM_CLOSE / SC_CLOSE（抗 Alt+F4）。窗体内容全自绘，无子控件。

    说明：本脚本不修改注册表/系统设置/ToDesk 配置，不结束任何 ToDesk 进程。
#>
[CmdletBinding()]
param(
    [switch]$Show,
    [switch]$Hide,
    [switch]$Stop,
    [switch]$NoExclude,
    [switch]$NoClickThrough,
    [int]$DurationSeconds = 0
)

$ErrorActionPreference = 'Stop'

$ScriptDir = $PSScriptRoot
if ([string]::IsNullOrEmpty($ScriptDir)) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$PidFile   = Join-Path $ScriptDir 'overlay.pid'
$LogFile   = Join-Path $ScriptDir 'overlay.log'
$MutexName = 'Local\ToDeskPrivacyOverlay'

$WDA_NONE             = [uint32]0x00000000
$WDA_MONITOR          = [uint32]0x00000001
$WDA_EXCLUDEFROMCAPTURE = [uint32]0x00000011

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Level, $Message
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding utf8 } catch { }
    try { Write-Host $line } catch { }
}

# ---------------------------------------------------------------- 进程辅助
function Get-OverlayProcessList {
    Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine -match '(?<![\w-])overlay\.ps1' }
}

function Invoke-OverlayHide {
    $report = [System.Collections.Generic.List[string]]::new()
    $stopped = [System.Collections.Generic.List[int]]::new()

    if (Test-Path -LiteralPath $PidFile) {
        $raw = Get-Content -LiteralPath $PidFile -Raw -ErrorAction SilentlyContinue
        $rawText = if ($null -ne $raw) { $raw.Trim() } else { '' }
        $targetPid = 0
        if ([int]::TryParse($rawText, [ref]$targetPid) -and $targetPid -gt 0) {
            $p = Get-CimInstance Win32_Process -Filter "ProcessId=$targetPid" -ErrorAction SilentlyContinue
            if ($p) {
                $nameOk   = $p.Name -match '^(pwsh|powershell)\.exe$'
                $cmdlineOk = [bool]($p.CommandLine -and $p.CommandLine -match '(?<![\w-])overlay\.ps1')
                if ($nameOk -and $cmdlineOk) {
                    Stop-Process -Id $targetPid -Force -ErrorAction SilentlyContinue
                    $stopped.Add($targetPid)
                    $report.Add("pid=$targetPid verified (name=$($p.Name), cmdline contains overlay.ps1) -> Stop-Process -Force")
                }
                else {
                    $report.Add("REFUSED pid=$targetPid name=$($p.Name): not a verified overlay process")
                }
            }
            else { $report.Add("pid=$targetPid not running (stale pid file)") }
        }
        else { $report.Add("pid file content not an integer pid: '$rawText'") }
        Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
        $report.Add('overlay.pid removed')
    }
    else { $report.Add('overlay.pid not present') }

    Start-Sleep -Milliseconds 250
    # 兜底清扫：只杀命令行含 overlay.ps1 -Show 的本脚本进程，绝不误伤别的 pwsh
    foreach ($p in @(Get-OverlayProcessList)) {
        if ($p.ProcessId -eq $PID) { continue }
        if ($p.CommandLine -match '(?i)(^|\s)-Show(\s|$)') {
            Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
            if (-not $stopped.Contains([int]$p.ProcessId)) { $stopped.Add([int]$p.ProcessId) }
            $report.Add("swept leftover overlay pid=$($p.ProcessId)")
        }
    }
    Start-Sleep -Milliseconds 400
    $remaining = @(Get-OverlayProcessList | Where-Object { $_.ProcessId -ne $PID })
    $report.Add("remaining overlay.ps1 processes after hide: $($remaining.Count)")
    foreach ($r in $remaining) { $report.Add("  still running: pid=$($r.ProcessId) $($r.CommandLine)") }

    [pscustomobject]@{
        Action    = 'Hide'
        Stopped   = @($stopped)
        Remaining = $remaining.Count
        PidFileGone = -not (Test-Path -LiteralPath $PidFile)
        Report    = $report
    }
}

# ---------------------------------------------------------------- 参数分派
$doHide = $Hide -or $Stop
if (-not $Show -and -not $doHide) {
    $Show = $true   # 默认行为：启动覆盖层
}

if ($doHide) {
    foreach ($l in '=== overlay.ps1 -Hide ===' ) { try { Write-Host $l } catch { } }
    $r = Invoke-OverlayHide
    foreach ($l in $r.Report) { try { Write-Host $l } catch { } }
    try { Write-Host ("HIDE_RESULT stopped={0} remaining={1} pidFileGone={2}" -f (($r.Stopped -join ',')), $r.Remaining, $r.PidFileGone) } catch { }
    exit 0
}

# ---------------------------------------------------------------- 单实例
$mutex = $null
$createdNew = $false
try {
    $mutex = [System.Threading.Mutex]::new($true, $MutexName, [ref]$createdNew)
}
catch {
    $createdNew = $false
}
if (-not $createdNew) {
    try { Write-Host "ABORT: another overlay instance already holds mutex '$MutexName'." } catch { }
    Write-Log "show aborted: mutex '$MutexName' already held" 'WARN'
    exit 2
}

Set-Content -LiteralPath $LogFile -Value '' -Encoding utf8
Write-Log "=== overlay start pid=$PID user=$env:USERNAME host=$env:COMPUTERNAME ==="
Write-Log "OS=$([Environment]::OSVersion.VersionString) pwsh=$($PSVersionTable.PSVersion) apartment=$([System.Threading.Thread]::CurrentThread.GetApartmentState())"
Write-Log "IsAdmin=$(([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))"
Write-Log "args: Show=$Show NoExclude=$NoExclude DurationSeconds=$DurationSeconds"

Set-Content -LiteralPath $PidFile -Value ([string]$PID) -Encoding utf8
Write-Log "pid file (preliminary) written: $PidFile = $PID"

# 非 STA 时（WinForms 需要 STA），把自己以 -Sta 重新拉起
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    Write-Log 'apartment is not STA -> relaunching self with -Sta' 'WARN'
    Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
    try { $mutex.ReleaseMutex() } catch { }
    try { $mutex.Dispose() } catch { }   # 立刻放掉句柄，避免子进程撞上"已存在的 mutex"
    $exe = (Get-Process -Id $PID).Path
    $argList = [System.Collections.Generic.List[string]]::new()
    foreach ($a in @('-NoProfile', '-NonInteractive', '-Sta', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-Show')) { $argList.Add($a) }
    if ($NoExclude)     { $argList.Add('-NoExclude') }
    if ($NoClickThrough) { $argList.Add('-NoClickThrough') }
    if ($DurationSeconds -gt 0) { $argList.Add('-DurationSeconds'); $argList.Add([string]$DurationSeconds) }
    # 关键：CreateNoWindow + 不重定向 —— 子进程完全不建控制台窗口，
    #       否则 Start-Process -WindowStyle Hidden 仍可能把前台窗口抢走（违反焦点不变量）。
    # 另外刻意不设 WindowStyle=Hidden：STARTUPINFO 的 SW_HIDE 会顶替子进程第一次
    #       ShowWindow 的参数，窗口会"Visible=True 但 WS_VISIBLE 没置上"（实测踩过）。
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $exe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    foreach ($a in $argList) { $psi.ArgumentList.Add($a) }
    try { $null = [System.Diagnostics.Process]::Start($psi) } catch {
        Write-Log "relaunch failed: $($_.Exception.Message)" 'ERROR'
    }
    exit 0
}

# ---------------------------------------------------------------- P/Invoke 类型
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$refAssemblies = [System.Collections.Generic.List[string]]::new()
foreach ($dll in @(Get-ChildItem -LiteralPath $PSHOME -Filter *.dll -ErrorAction SilentlyContinue)) {
    try { [void][System.Reflection.AssemblyName]::GetAssemblyName($dll.FullName); $refAssemblies.Add($dll.FullName) } catch { }
}
Add-Type -TypeDefinition @'
using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public static class NativeOverlay
{
    // --- DPI ---
    [DllImport("user32.dll", SetLastError = true)] public static extern bool SetProcessDpiAwarenessContext(IntPtr ctx);
    [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);
    [DllImport("user32.dll", SetLastError = true)] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr GetDC(IntPtr hWnd);
    [DllImport("user32.dll", SetLastError = true)] public static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);
    [DllImport("gdi32.dll")] public static extern int GetDeviceCaps(IntPtr hdc, int index);

    public const int DESKTOPVERTRES  = 117;
    public const int DESKTOPHORZRES  = 118;

    public static int[] GetPhysicalDesktop()
    {
        IntPtr dc = GetDC(IntPtr.Zero);
        try { return new int[] { GetDeviceCaps(dc, DESKTOPHORZRES), GetDeviceCaps(dc, DESKTOPVERTRES) }; }
        finally { ReleaseDC(IntPtr.Zero, dc); }
    }
}

// 前台窗口 / 命中测试探针：用于"显示前后 GetForegroundWindow 必须一致"的焦点不变量取证
public static class OverlayProbe
{
    [StructLayout(LayoutKind.Sequential)] public struct PT { public int X; public int Y; }
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr hWnd, System.Text.StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextLengthW(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr hWnd, System.Text.StringBuilder lpClassName, int nMaxCount);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(PT p);
    [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr hWnd, uint gaFlags);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);

    public static string Title(IntPtr h)
    {
        if (h == IntPtr.Zero) { return ""; }
        int n = GetWindowTextLengthW(h);
        System.Text.StringBuilder sb = new System.Text.StringBuilder(Math.Max(n, 8) + 2);
        GetWindowTextW(h, sb, sb.Capacity);
        return sb.ToString();
    }

    public static string ClassName(IntPtr h)
    {
        if (h == IntPtr.Zero) { return ""; }
        System.Text.StringBuilder sb = new System.Text.StringBuilder(256);
        GetClassNameW(h, sb, sb.Capacity);
        return sb.ToString();
    }

    public static int PidOf(IntPtr h)
    {
        uint pid = 0;
        if (h != IntPtr.Zero) { GetWindowThreadProcessId(h, out pid); }
        return (int)pid;
    }

    // "hwnd=0x... pid=... proc=... class=... title=..."
    public static string Describe(IntPtr h)
    {
        if (h == IntPtr.Zero) { return "hwnd=0x0 (none)"; }
        string proc = "";
        int pid = PidOf(h);
        try { proc = System.Diagnostics.Process.GetProcessById(pid).ProcessName; } catch { proc = "?"; }
        return string.Format("hwnd=0x{0:X} pid={1} proc={2} class={3} title=\"{4}\"",
                             h.ToInt64(), pid, proc, ClassName(h), Title(h));
    }

    // 顶层窗口（跳过被点中的按钮/控件层）
    public static IntPtr TopOfPoint(int x, int y)
    {
        PT p = new PT(); p.X = x; p.Y = y;
        IntPtr h = WindowFromPoint(p);
        if (h == IntPtr.Zero) { return IntPtr.Zero; }
        IntPtr top = GetAncestor(h, 2 /*GA_ROOT*/);
        return top == IntPtr.Zero ? h : top;
    }
}

// 覆盖层窗体：无边框 / 置顶 / 不抢焦点 / 不可被关闭 / 可设置抓屏排除
// ── 第 2 轮返工核心：让覆盖层对输入"完全不存在" ─────────────────────────────
//   WS_EX_TRANSPARENT  0x20      命中测试透明 -> 鼠标点击不由本窗口接收，直达下层应用
//   WS_EX_LAYERED      0x80000   分层窗口（显式 SetLayeredWindowAttributes 255 保证完全不透明）
//   WS_EX_NOACTIVATE   0x8000000 显示/点击都不激活本窗口 -> 绝不夺取键盘焦点
//   WS_EX_TOOLWINDOW   0x80      无任务栏按钮
// 窗体内容全部自绘（OnPaint），不创建任何子窗口 —— 子控件是独立 HWND，
// 会重新吞掉命中测试透明的点击，这就是上一轮"点了没反应"的第二个成因。
public class RemoteOverlayForm : Form
{
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint dwAffinity);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool GetWindowDisplayAffinity(IntPtr hWnd, out uint dwAffinity);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetLayeredWindowAttributes(IntPtr hWnd, uint crKey, byte bAlpha, uint dwFlags);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool GetLayeredWindowAttributes(IntPtr hWnd, out uint pcrKey, out byte pbAlpha, out uint pdwFlags);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW", SetLastError = true)]
    private static extern IntPtr SetWindowLongPtrW(IntPtr hWnd, int nIndex, IntPtr dwNewLong);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongW", SetLastError = true)]
    private static extern int SetWindowLongW(IntPtr hWnd, int nIndex, int dwNewLong);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW", SetLastError = true)]
    private static extern IntPtr GetWindowLongPtrW(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongW", SetLastError = true)]
    private static extern int GetWindowLongW(IntPtr hWnd, int nIndex);

    private static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
    private const uint SWP_NOSIZE = 0x0001;
    private const uint SWP_NOMOVE = 0x0002;
    private const uint SWP_NOACTIVATE = 0x0010;
    private const uint SWP_SHOWWINDOW = 0x0040;

    public const int GWL_EXSTYLE = -20;
    public const int SW_SHOWNOACTIVATE = 4;
    public const uint LWA_ALPHA = 0x00000002;

    public const int EX_TRANSPARENT = 0x00000020;
    public const int EX_LAYERED     = 0x00080000;
    public const int EX_NOACTIVATE  = 0x08000000;
    public const int EX_TOOLWINDOW  = 0x00000080;
    public const int EX_TOPMOST     = 0x00000008;

    // -NoClickThrough 负向对照开关：false 时刻意不置 WS_EX_TRANSPARENT
    public bool ClickThrough = true;
    public bool ClickThroughApplied = false;
    public uint ExStyleBefore = 0;
    public uint ExStyleAfter = 0;
    public int  LastWin32Error = 0;

    private string _t1 = "", _t2 = "", _t3 = "", _tc = "";
    private Font _f1, _f2, _f3, _fc;
    private Color _c1, _c2, _c3, _cc;
    private Rectangle _r1, _r2, _r3, _rc;

    public Rectangle TargetBounds = Rectangle.Empty;
    public string ScreenLabel = "";
    public int PaintCount = 0;

    public RemoteOverlayForm()
    {
        FormBorderStyle = FormBorderStyle.None;
        StartPosition   = FormStartPosition.Manual;
        BackColor       = Color.Black;
        ForeColor       = Color.White;
        ShowInTaskbar   = false;          // 无任务栏按钮
        TopMost         = true;
        AutoScaleMode   = AutoScaleMode.None;
        Text            = "ToDesk privacy overlay";
        DoubleBuffered  = true;
        // 全自绘：一个子控件都不建（子控件是独立 HWND，会重新吞掉命中测试透明的点击）
        SetStyle(ControlStyles.Opaque | ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint, true);

        _f1 = new Font("Microsoft YaHei UI", 34F, FontStyle.Bold);
        _f2 = new Font("Microsoft YaHei UI", 20F, FontStyle.Regular);
        _f3 = new Font("Microsoft YaHei UI", 16F, FontStyle.Regular);
        _fc = new Font("Consolas", 14F, FontStyle.Regular);
        _c1 = Color.White;
        _c2 = Color.FromArgb(236, 236, 236);
        _c3 = Color.FromArgb(188, 188, 188);
        _cc = Color.FromArgb(150, 150, 150);
    }

    // ---------------------------------------------------------- 扩展样式
    public static string ExStyleHex(uint es) { return "0x" + es.ToString("X8"); }

    public static string DescribeExStyle(uint es)
    {
        return string.Format(
            "TRANSPARENT={0} LAYERED={1} NOACTIVATE={2} TOOLWINDOW={3} TOPMOST={4}",
            ((es & 0x00000020u) != 0),
            ((es & 0x00080000u) != 0),
            ((es & 0x08000000u) != 0),
            ((es & 0x00000080u) != 0),
            ((es & 0x00000008u) != 0));
    }

    private static uint GetExStyleOf(IntPtr h)
    {
        long v = (IntPtr.Size == 8) ? GetWindowLongPtrW(h, GWL_EXSTYLE).ToInt64()
                                    : (long)GetWindowLongW(h, GWL_EXSTYLE);
        return (uint)(v & 0xFFFFFFFFL);
    }

    private static void SetExStyleOf(IntPtr h, uint v)
    {
        if (IntPtr.Size == 8) { SetWindowLongPtrW(h, GWL_EXSTYLE, new IntPtr((long)v)); }
        else { SetWindowLongW(h, GWL_EXSTYLE, unchecked((int)v)); }
    }

    private uint RequiredBits()
    {
        uint need = (uint)(EX_LAYERED | EX_NOACTIVATE | EX_TOOLWINDOW);
        if (ClickThrough) { need |= (uint)EX_TRANSPARENT; }
        return need;
    }

    // 句柄建立后显式 SetWindowLong(GWL_EXSTYLE) 并回读验证
    public bool ApplyExStyle()
    {
        IntPtr h = this.Handle;
        uint cur = GetExStyleOf(h);
        ExStyleBefore = cur;
        uint want = (uint)(cur | (uint)(EX_LAYERED | EX_NOACTIVATE | EX_TOOLWINDOW | EX_TOPMOST));
        if (ClickThrough) { want |= (uint)EX_TRANSPARENT; }
        else { want &= ~(uint)EX_TRANSPARENT; }
        SetExStyleOf(h, want);
        LastWin32Error = Marshal.GetLastWin32Error();
        // 追加 WS_EX_LAYERED 之后分层 alpha 未定义，必须显式置 255，否则整窗可能不可见
        SetLayeredWindowAttributes(h, 0, 255, LWA_ALPHA);
        ExStyleAfter = GetExStyleOf(h);
        ClickThroughApplied = VerifyExStyle();
        return ClickThroughApplied;
    }

    // 回读断言：必需位全置；对照模式下 TRANSPARENT 必为 0
    public bool VerifyExStyle()
    {
        uint es = GetExStyleOf(this.Handle);
        uint need = RequiredBits();
        return ((es & need) == need) && (ClickThrough || ((es & (uint)EX_TRANSPARENT) == 0));
    }

    // ---------------------------------------------------------- 显示 / 置顶
    protected override bool ShowWithoutActivation { get { return true; } }

    protected override CreateParams CreateParams
    {
        get
        {
            CreateParams cp = base.CreateParams;
            // 必须写进 CreateParams：WinForms 在显示/UpdateStyles 时会用 CreateParams 重刷整套
            // 扩展样式，只在 SetWindowLong 里临时置位会被它抹掉（实测：控制组 LAYERED 被清掉）。
            cp.ExStyle |= EX_TOOLWINDOW | EX_TOPMOST | EX_NOACTIVATE | EX_LAYERED;
            if (ClickThrough) { cp.ExStyle |= EX_TRANSPARENT; }
            return cp;
        }
    }

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        ApplyExStyle();
    }

    // 用 SW_SHOWNOACTIVATE + SWP_NOACTIVATE 显示：只出现、不激活、不夺焦点
    public void ShowNoActivate()
    {
        ShowWindow(this.Handle, SW_SHOWNOACTIVATE);
        SetWindowPos(this.Handle, HWND_TOPMOST, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
    }

    public void RaiseTopmost()
    {
        SetWindowPos(this.Handle, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }

    // ---------------------------------------------------------- 文本与自绘
    public void SetLines(string l1, string l2, string l3)
    {
        _t1 = l1; _t2 = l2; _t3 = l3;
        Relayout();
    }

    public void SetClock(string text)
    {
        if (_tc != text) { _tc = text; Invalidate(); }
    }

    private int MeasureHeight(string text, Font f)
    {
        Size s = TextRenderer.MeasureText(text, f, new Size(4096, 0),
                                          TextFormatFlags.NoPadding | TextFormatFlags.SingleLine);
        return Math.Max(s.Height, f.Height) + 6;
    }

    private void Relayout()
    {
        int w = ClientSize.Width, h = ClientSize.Height;
        if (w <= 0 || h <= 0) { return; }

        int h1 = MeasureHeight(_t1, _f1), h2 = MeasureHeight(_t2, _f2), h3 = MeasureHeight(_t3, _f3);
        int hc = MeasureHeight(_tc, _fc);
        int gap1 = Math.Max(10, h / 30);
        int gap2 = Math.Max(8, h / 45);
        int blockH = h1 + gap1 + h2 + gap2 + h3;
        int y = Math.Max(10, (h - blockH) / 2 - h / 12);

        _r1 = new Rectangle(0, y, w, h1); y += h1 + gap1;
        _r2 = new Rectangle(0, y, w, h2); y += h2 + gap2;
        _r3 = new Rectangle(0, y, w, h3);

        int cw = Math.Max(360, w / 5);
        _rc = new Rectangle(w - cw - 28, h - hc - 26, cw, hc);

        Invalidate();
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        PaintCount++;
        Graphics g = e.Graphics;
        using (SolidBrush b = new SolidBrush(Color.Black)) { g.FillRectangle(b, ClientRectangle); }
        DrawLine(g, _t1, _f1, _c1, _r1, TextFormatFlags.HorizontalCenter);
        DrawLine(g, _t2, _f2, _c2, _r2, TextFormatFlags.HorizontalCenter);
        DrawLine(g, _t3, _f3, _c3, _r3, TextFormatFlags.HorizontalCenter);
        DrawLine(g, _tc, _fc, _cc, _rc, TextFormatFlags.Right);
    }

    private static void DrawLine(Graphics g, string text, Font f, Color c, Rectangle r, TextFormatFlags align)
    {
        if (string.IsNullOrEmpty(text) || r.Width <= 0 || r.Height <= 0) { return; }
        TextRenderer.DrawText(g, text, f, r, c,
            align | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine);
    }

    protected override void OnShown(EventArgs e)
    {
        base.OnShown(e);
        if (TargetBounds != Rectangle.Empty) { Bounds = TargetBounds; }
        Relayout();
    }

    protected override void OnResize(EventArgs e)
    {
        base.OnResize(e);
        Relayout();
    }

    // ---------------------------------------------------------- 抗关闭
    // 忽略 Alt+F4 / 任何关闭请求。
    // 实测：只靠 OnFormClosing 里 e.Cancel 不够 —— PostMessage(WM_CLOSE) 仍会把窗口销毁
    //       （进程活着但窗口没了）。所以必须在窗口过程里直接吞掉 WM_CLOSE / SC_CLOSE。
    // 注意：这里只吞关闭类消息，绝不拦 WM_MOUSE*/WM_KEY* —— 输入让路靠 WS_EX_TRANSPARENT
    //       的命中测试透明实现，不在 WndProc 里做任何输入过滤。
    private const int WM_CLOSE = 0x0010;
    private const int WM_SYSCOMMAND = 0x0112;
    private const int SC_CLOSE = 0xF060;

    public int CloseAttempts = 0;
    public string LastCloseInfo = "";

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == WM_CLOSE)
        {
            CloseAttempts++;
            LastCloseInfo = "WM_CLOSE swallowed";
            m.Result = IntPtr.Zero;
            return;
        }
        if (m.Msg == WM_SYSCOMMAND && (m.WParam.ToInt64() & 0xFFF0) == SC_CLOSE)
        {
            CloseAttempts++;
            LastCloseInfo = "WM_SYSCOMMAND/SC_CLOSE swallowed";
            m.Result = IntPtr.Zero;
            return;
        }
        base.WndProc(ref m);
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        CloseAttempts++;
        LastCloseInfo = "OnFormClosing reason=" + e.CloseReason + " -> cancel";
        if (e.CloseReason != CloseReason.WindowsShutDown && e.CloseReason != CloseReason.TaskManagerClosing)
        {
            e.Cancel = true;
        }
        base.OnFormClosing(e);
    }

    // ---------------------------------------------------------- 抓屏排除
    // 返回 (是否成功, GetLastError, 回读到的实际标志)
    public bool ApplyDisplayAffinity(uint desired, out int lastError, out uint readback)
    {
        bool ok = SetWindowDisplayAffinity(this.Handle, desired);
        lastError = Marshal.GetLastWin32Error();
        readback = 0;
        uint rb;
        if (GetWindowDisplayAffinity(this.Handle, out rb)) { readback = rb; }
        return ok;
    }

    public uint ReadDisplayAffinity()
    {
        uint rb;
        return GetWindowDisplayAffinity(this.Handle, out rb) ? rb : 0xFFFFFFFF;
    }

    // 分层窗口不透明度回读：255 = 完全不透明（本地显示器看得到黑屏）
    public int LayeredAlpha
    {
        get
        {
            uint k; byte a; uint f;
            return GetLayeredWindowAttributes(this.Handle, out k, out a, out f) ? (int)a : -1;
        }
    }

    public bool IsVisibleNow { get { return IsWindowVisible(this.Handle); } }

    public string HandleHex { get { return "0x" + this.Handle.ToInt64().ToString("X"); } }
}
'@ -ReferencedAssemblies $refAssemblies

# ---------------------------------------------------------------- DPI 感知
$dpiNote = [System.Collections.Generic.List[string]]::new()
$dpiOk = $false
try {
    $okProc = [NativeOverlay]::SetProcessDpiAwarenessContext([IntPtr](-4))
    $eProc  = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
    if ($okProc) {
        $dpiOk = $true
        $dpiNote.Add("SetProcessDpiAwarenessContext(PER_MONITOR_AWARE_V2 = -4) => True")
    }
    else {
        $dpiNote.Add("SetProcessDpiAwarenessContext(-4) => False, GetLastError=$eProc")
        $prev = [NativeOverlay]::SetThreadDpiAwarenessContext([IntPtr](-4))
        $eThr = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        if ($prev.ToInt64() -ne 0 -and $prev.ToInt64() -ne -1) {
            $dpiOk = $true
            $dpiNote.Add("SetThreadDpiAwarenessContext(-4) => True (previous=0x$($prev.ToInt64().ToString('X'))), 线程级 DPI 上下文已切换")
        }
        else {
            $dpiNote.Add("SetThreadDpiAwarenessContext(-4) => False, GetLastError=$eThr")
            $okLegacy = [NativeOverlay]::SetProcessDPIAware()
            $eLegacy  = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
            $dpiNote.Add("SetProcessDPIAware() => $okLegacy, GetLastError=$eLegacy")
        }
    }
}
catch { $dpiNote.Add("DPI exception: $($_.Exception.Message)") }
foreach ($n in $dpiNote) { Write-Log "DPI: $n" }

$phys = [NativeOverlay]::GetPhysicalDesktop()
Write-Log "physical desktop (GetDeviceCaps DESKTOPHORZRES/VERTRES) = $($phys[0])x$($phys[1])"

$screens = [System.Windows.Forms.Screen]::AllScreens
foreach ($s in $screens) { Write-Log "screen $($s.DeviceName) bounds=$($s.Bounds) primary=$($s.Primary) workingArea=$($s.WorkingArea)" }
$boundsMatchPhysical = ($screens.Count -eq 1 -and $screens[0].Bounds.Width -eq $phys[0] -and $screens[0].Bounds.Height -eq $phys[1])
Write-Log "bounds match physical pixels: $boundsMatchPhysical"

# ---------------------------------------------------------------- 建窗体
[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)

$line1 = '正在被远程操控'
$line2 = '本地键盘与鼠标已锁定'
$line3 = '请在远程端操作；断开连接后自动恢复'

$forms = [System.Collections.Generic.List[object]]::new()
$clickThroughMode = -not $NoClickThrough
Write-Log "click-through mode = $clickThroughMode (-NoClickThrough=$([bool]$NoClickThrough))"
if (-not $clickThroughMode) {
    Write-Log 'NoClickThrough specified -> WS_EX_TRANSPARENT will NOT be set (input-swallow negative control)' 'WARN'
}
foreach ($s in $screens) {
    $f = New-Object RemoteOverlayForm
    $f.ClickThrough = $clickThroughMode          # 必须在句柄建立（Show）之前设置
    $f.TargetBounds = $s.Bounds
    $f.ScreenLabel  = $s.DeviceName
    $f.SetLines($line1, $line2, $line3)
    $f.SetClock((Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    $forms.Add($f)
    Write-Log "form created for $($s.DeviceName) target=$($s.Bounds) clickThrough=$clickThroughMode"
}

# 焦点不变量取证的基线：显示之前的真实前台窗口
$fgBefore = [OverlayProbe]::GetForegroundWindow()
Write-Log "FOREGROUND-BEFORE: $([OverlayProbe]::Describe($fgBefore))"

# Show 之后再设置抓屏排除（句柄此时才存在）
$affinityRows = [System.Collections.Generic.List[object]]::new()
foreach ($f in $forms) {
    $f.Show()                                    # ShowWithoutActivation=true -> 不激活
    $f.ShowNoActivate()                          # 再补一次 SW_SHOWNOACTIVATE + SWP_NOACTIVATE，双保险
    [System.Windows.Forms.Application]::DoEvents()
    $boundsHex = ("{0}x{1}+{2}+{3}" -f $f.Bounds.Width, $f.Bounds.Height, $f.Bounds.X, $f.Bounds.Y)

    # 扩展样式回读（A 项证据）
    $exBefore = [RemoteOverlayForm]::ExStyleHex($f.ExStyleBefore)
    $exAfter  = [RemoteOverlayForm]::ExStyleHex($f.ExStyleAfter)
    Write-Log "EXSTYLE $($f.ScreenLabel) hwnd=$($f.HandleHex) before=$exBefore after=$exAfter applied=$($f.ClickThroughApplied) :: $([RemoteOverlayForm]::DescribeExStyle($f.ExStyleAfter))"
    if (-not $f.ClickThroughApplied) { Write-Log 'EXSTYLE assertion FAILED (required bits not all set)' 'ERROR' }
    Write-Log "VISIBLE-CHECK $($f.ScreenLabel) hwnd=$($f.HandleHex) isWindowVisible=$($f.IsVisibleNow) layeredAlpha=$($f.LayeredAlpha) paints=$($f.PaintCount) bounds=$boundsHex"

    $usedFlag = $WDA_EXCLUDEFROMCAPTURE
    $usedName = 'WDA_EXCLUDEFROMCAPTURE(0x11)'
    $err = 0; $rb = [uint32]0
    if ($NoExclude) {
        Write-Log "NoExclude specified -> skipping SetWindowDisplayAffinity for hwnd $($f.HandleHex)" 'WARN'
        $usedFlag = [uint32]0; $usedName = 'WDA_NONE(0x0) [NoExclude diagnostic]'
        $ok = $false
    }
    else {
        $ok = $f.ApplyDisplayAffinity($WDA_EXCLUDEFROMCAPTURE, [ref]$err, [ref]$rb)
        if ($ok) {
            Write-Log "SetWindowDisplayAffinity(hwnd=$($f.HandleHex), WDA_EXCLUDEFROMCAPTURE=0x11) => True, readback=0x$($rb.ToString('X'))"
        }
        else {
            Write-Log "SetWindowDisplayAffinity(hwnd=$($f.HandleHex), WDA_EXCLUDEFROMCAPTURE=0x11) => FALSE, GetLastError=$err ($([ComponentModel.Win32Exception]::new($err).Message))" 'WARN'
            Write-Log 'falling back to WDA_MONITOR (0x1): capture APIs will see black, remote side loses picture' 'WARN'
            $err2 = 0; $rb2 = [uint32]0
            $ok2 = $f.ApplyDisplayAffinity($WDA_MONITOR, [ref]$err2, [ref]$rb2)
            if ($ok2) {
                $usedFlag = $WDA_MONITOR; $usedName = 'WDA_MONITOR(0x1) [fallback]'
                Write-Log "SetWindowDisplayAffinity(hwnd=$($f.HandleHex), WDA_MONITOR=0x1) => True, readback=0x$($rb2.ToString('X'))"
                $rb = $rb2
            }
            else {
                $usedName = 'NONE (both WDA_EXCLUDEFROMCAPTURE and WDA_MONITOR failed)'
                Write-Log "SetWindowDisplayAffinity(hwnd=$($f.HandleHex), WDA_MONITOR=0x1) => FALSE, GetLastError=$err2"  'ERROR'
                $rb = [uint32]0
            }
        }
    }
    $live = $f.ReadDisplayAffinity()
    Write-Log "effective display affinity for $($f.ScreenLabel) hwnd=$($f.HandleHex): requested=$usedFlag($usedName) liveReadback=0x$($live.ToString('X'))"
    $affinityRows.Add([pscustomobject]@{
        Screen    = $f.ScreenLabel
        Hwnd      = $f.HandleHex
        Bounds    = $boundsHex
        TopMost   = $f.TopMost
        Visible   = $f.Visible
        Requested = ('0x{0:X}' -f $usedFlag)
        UsedName  = $usedName
        LiveFlag  = ('0x{0:X}' -f $live)
        ExStyle   = ('0x{0:X8}' -f $f.ExStyleAfter)
        ClickThru = $f.ClickThroughApplied
    })
}

# 焦点不变量：显示之后前台窗口必须与显示之前完全一致
$fgAfter = [OverlayProbe]::GetForegroundWindow()
$fgSame = ($fgAfter -eq $fgBefore)
Write-Log "FOREGROUND-AFTER : $([OverlayProbe]::Describe($fgAfter))"
if ($fgSame) {
    Write-Log 'FOCUS-INVARIANT OK: foreground window unchanged by showing the overlay'
}
else {
    Write-Log "FOCUS-INVARIANT VIOLATED: $($fgBefore.ToInt64()) -> $($fgAfter.ToInt64())" 'ERROR'
}

# ---------------------------------------------------------------- 定时器：置顶自愈 + 时钟
$script:tick = 0
$script:lastCloseCount = 0
$script:stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$script:forms = $forms
$script:autoExit = $false

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000
$timer.Add_Tick({
    try {
        $script:tick++
        $now = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        foreach ($f in $script:forms) {
            $f.SetClock($now)
            $f.RaiseTopmost()
        }
        # 扩展样式自愈：外部把 TRANSPARENT/NOACTIVATE 抹掉时，下一秒补回（与置顶自愈同级）
        foreach ($f in $script:forms) {
            if ($f.IsHandleCreated -and -not $f.VerifyExStyle()) {
                $was = [RemoteOverlayForm]::ExStyleHex($f.ExStyleAfter)
                $null = $f.ApplyExStyle()
                Write-Log "EXSTYLE self-heal hwnd=$($f.HandleHex) was=$was now=$([RemoteOverlayForm]::ExStyleHex($f.ExStyleAfter)) applied=$($f.ClickThroughApplied)" 'WARN'
            }
        }
        # 可见性自愈：窗口被外部隐藏（或被 STARTUPINFO 的 SW_HIDE 顶替）时重新无激活显示
        foreach ($f in $script:forms) {
            if ($f.IsHandleCreated -and -not $f.IsVisibleNow) {
                $f.ShowNoActivate()
                Write-Log "VISIBILITY self-heal hwnd=$($f.HandleHex): window was hidden -> ShowWindow(SW_SHOWNOACTIVATE), visibleNow=$($f.IsVisibleNow)" 'WARN'
            }
        }
        # 关闭请求必须被挡住（Alt+F4 / WM_CLOSE）；挡住一次记一次，便于取证
        $totalClose = 0
        foreach ($f in $script:forms) { $totalClose += $f.CloseAttempts }
        if ($totalClose -ne $script:lastCloseCount) {
            $script:lastCloseCount = $totalClose
            $info = @($script:forms | ForEach-Object { $_.LastCloseInfo }) -join ' ; '
            Write-Log "close request blocked: total=$totalClose info=$info"
        }
        # 句柄兜底：万一窗口被意外销毁，重建并重设抓屏排除
        foreach ($f in $script:forms) {
            if (-not $f.IsHandleCreated) {
                Write-Log 'ERROR: overlay form lost its window handle -> re-showing + re-applying affinity' 'ERROR'
                $f.Show()
                $tmpErr = 0; $tmpRb = [uint32]0
                $null = $f.ApplyDisplayAffinity($WDA_EXCLUDEFROMCAPTURE, [ref]$tmpErr, [ref]$tmpRb)
                Write-Log "re-applied affinity on rebuilt hwnd=$($f.HandleHex) readback=0x$($f.ReadDisplayAffinity().ToString('X'))"
            }
        }
        if (($script:tick % 5) -eq 0) {
            Write-Log "heartbeat tick=$($script:tick) elapsed=$([math]::Round($script:stopwatch.Elapsed.TotalSeconds,1))s clock=$now aliveForms=$($script:forms.Count)"
        }
        if ($DurationSeconds -gt 0 -and $script:stopwatch.Elapsed.TotalSeconds -ge $DurationSeconds -and -not $script:autoExit) {
            $script:autoExit = $true
            Write-Log "DurationSeconds=$DurationSeconds reached -> auto exit"
            $timer.Stop()
            [System.Windows.Forms.Application]::ExitThread()
        }
    }
    catch {
        Write-Log "TIMER-EXCEPTION: $($_.Exception.GetType().FullName): $($_.Exception.Message)`n$($_.ScriptStackTrace)" 'ERROR'
    }
})
$timer.Start()

# ---------------------------------------------------------------- 输出摘要
$summary = [System.Collections.Generic.List[string]]::new()
$summary.Add('=== overlay active ===')
$summary.Add("pid=$PID  log=$LogFile  pidFile=$PidFile")
foreach ($n in $dpiNote) { $summary.Add("DPI: $n") }
$summary.Add("physical desktop: $($phys[0])x$($phys[1])   boundsMatchPhysical=$boundsMatchPhysical")
$summary.Add("click-through mode: $clickThroughMode   (-NoClickThrough=$([bool]$NoClickThrough))")
$summary.Add("focus invariant: fgBefore=$($fgBefore.ToInt64()) fgAfter=$($fgAfter.ToInt64()) identical=$fgSame")
$summary.Add(('{0,-14} {1,-12} {2,-22} {3,-8} {4,-8} {5,-12} {6,-12} {7,-10} {8}' -f 'SCREEN','HWND','BOUNDS','TOPMOST','VISIBLE','REQUESTED','LIVE_AFFINITY','EXSTYLE','CLICKTHRU'))
foreach ($r in $affinityRows) {
    $summary.Add(('{0,-14} {1,-12} {2,-22} {3,-8} {4,-8} {5,-12} {6,-12} {7,-10} {8}' -f $r.Screen, $r.Hwnd, $r.Bounds, $r.TopMost, $r.Visible, $r.Requested, $r.LiveFlag, $r.ExStyle, $r.ClickThru))
}
foreach ($r in $affinityRows) {
    $summary.Add("EXSTYLE-BITS $($r.Screen) $($r.ExStyle): $([RemoteOverlayForm]::DescribeExStyle([uint32]([Convert]::ToUInt32($r.ExStyle.Substring(2), 16))))")
}
foreach ($f in $forms) {
    $summary.Add("VISIBLE $($f.ScreenLabel) hwnd=$($f.HandleHex) isVisible=$($f.IsVisibleNow) layeredAlpha=$($f.LayeredAlpha) paints=$($f.PaintCount)")
}
foreach ($l in $summary) { Write-Log $l }

# ---------------------------------------------------------------- 消息循环
try {
    $ctx = New-Object System.Windows.Forms.ApplicationContext
    [System.Windows.Forms.Application]::Run($ctx)
}
catch {
    Write-Log "MESSAGE-LOOP-EXCEPTION: $($_.Exception.GetType().FullName): $($_.Exception.Message)`n$($_.ScriptStackTrace)" 'ERROR'
}

# ---------------------------------------------------------------- 收尾
try { $timer.Stop(); $timer.Dispose() } catch { }
foreach ($f in $forms) { try { $f.Dispose() } catch { } }
$stillMine = $false
if (Test-Path -LiteralPath $PidFile) {
    $v = (Get-Content -LiteralPath $PidFile -Raw -ErrorAction SilentlyContinue)
    if ($v -and $v.Trim() -eq [string]$PID) { $stillMine = $true }
}
if ($stillMine) { Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue }
try { $mutex.ReleaseMutex() } catch { }
try { $mutex.Dispose() } catch { }
Write-Log "=== overlay exit pid=$PID ticks=$script:tick elapsed=$([math]::Round($script:stopwatch.Elapsed.TotalSeconds,1))s pidFileRemoved=$stillMine ==="
exit 0
