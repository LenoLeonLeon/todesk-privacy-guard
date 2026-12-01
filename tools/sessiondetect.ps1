#Requires -Version 5.1
<#
  sessiondetect.ps1 - "am I being remote-controlled right now?" detector for ToDesk 5.2.3
  ---------------------------------------------------------------------------------------
  Contract (queried by the guardian daemon, do not change without telling it):
    pwsh sessiondetect.ps1 -Once               -> one single JSON line on stdout, exit 0
      {"ts":"HH:mm:ss","session":bool,"verdict":"idle|session_unknown|controlled|local_control",
       "score":0-100,"evidence":{...}}
    pwsh sessiondetect.ps1 -Replay <jsonl>     -> offline replay of probe*.jsonl, per-window verdict summary
    pwsh sessiondetect.ps1 -Reset              -> wipe the learned idle baseline
    pwsh sessiondetect.ps1 -Explain            -> print every raw signal value next to its threshold
    pwsh sessiondetect.ps1 -SelfTest           -> feed synthetic evidence vectors through the classifier
    pwsh sessiondetect.ps1 -RawDump <seconds>  -> live diagnosis: every Raw Input event with its
                                                  hDevice, its GetRawInputDeviceInfo path, and the
                                                  physical / null / unknown class it is judged as
    pwsh sessiondetect.ps1 -ResetSink          -> release the resident raw-input sink (registration + window)
  Optional knobs (all defaulted; the guardian does not pass them):
    -ObserveMs <0..1200>    override the per-poll collection interval (default: ONCE_DRAIN_MS once
                            the sink is resident, ONCE_COLD_OBSERVE_MS on the first call)
    -WarmupPolls <n>        polls after a NEW host process that may not answer `controlled`
  The raw-input sink is RESIDENT. The guardian calls this in-process (& sessiondetect.ps1 -Once), so
  C# statics survive between calls: the first call registers the sink and leaves it registered on a
  background pump thread, and every later call only DRAINS what arrived since the previous call.
  Coverage is therefore the whole poll interval, not one window inside it (the old per-poll
  register/pump/unregister cycle was open 400 ms of every 1500 ms - a 27% duty cycle that missed
  ~73% of a locally typing user's keystrokes). Read-only: registering for raw input is the only
  thing it does to the system, and it never persists anything but its own baseline/log files.

  evidence signals, in order of strength (see the constants block below for every threshold):
    1. RAW INPUT PROVENANCE  the ONLY thing that can produce `controlled`, and only when this poll
                             actually RECEIVED the event: either hDevice is NULL (=user-mode
                             injection: SendInput/UIA) or the device path is absent from the learned
                             idle device set (=driver-level virtual HID, e.g.
                             drivers\vHIDEx\ToDeskVhidEnhance.sys). Positive evidence or nothing.
    2. INPUT-CLOCK DIVERGENCE GetLastInputInfo advancing while no physical device delivered a
                             WM_INPUT. MEDIUM evidence only: it can raise the score of
                             session_unknown and can NEVER reach `controlled` by itself. HISTORY:
                             it could until 2026-11-29, and at 09:45:39 that blacked out a user who
                             was typing on his own keyboard (the sink had missed his keystrokes, so
                             the physical clock looked 8.96 h stale and the mismatch was read as
                             "someone else is driving"). A clock that moved is not a person.
    3. UIA TEXT             ToDesk window text containing 被控 wording. Optional: best effort,
                             hard timeout, skipped when the budget is short.
  Deliberately NOT used as "being controlled" evidence, although both were tried on the real box:
    - new public Established endpoint: proves A session exists, not its direction. Both the
      controlled window (14360->198.51.100.7:18999 P2P) and the local-control window
      (41412->198.51.100.8:443 relay) created new endpoints. Endpoint direction is not knowable.
    - Win32_Process Read/WriteTransferCount up-vs-down bias: those counters do not count socket
      traffic at all; measured read/s=0 and write/s=0 right through both real sessions.
  Reverse protection (two layers, both mandatory before `controlled` is allowed):
    - PHYSICAL_INPUT_WINDOW_MS: physical input this recent forces local_control/session=false,
      because a wrong "controlled" blackens the screen and locks the keyboard of a user who is
      merely driving another machine.
    - PHYSICAL_PRESENCE_MS: a wider HARD gate. Physical input this recent forbids `controlled`
      outright even when a poll's own listen window happens to see no physical event - a sparse
      typist can miss one 400 ms window without having left the machine.
  Liveness guards: `controlled` additionally requires (a) a session STRUCTURE (new ToDesk
  process or session window - a bare heartbeat endpoint is not evidence of an inbound session),
  (b) the warmup polls of a new host process to be over, (c) a learned baseline, and (d) a known
  physical-input clock. Failing any of them degrades to session_unknown, which the guardian does
  not act on. Deliberate trade: a machine whose physical clock was never learned can never report
  `controlled` - fail-safe beats a false blackout.
  Hysteresis: `controlled` needs CONTROLLED_STREAK_K consecutive polls of strong evidence; any
  poll without it (in particular any poll with physical input) resets the streak.
#>

[CmdletBinding()]
param(
  [switch]$Once,
  [string]$Replay,
  [switch]$Reset,
  [switch]$Explain,
  [switch]$SelfTest,
  [int]$RawDump = 0,
  [switch]$ResetSink,
  [int]$ObserveMs = 0,
  [int]$WarmupPolls = -1
)

# ============================================================================================
# CONSTANTS - every tunable lives here, each with the reason it holds that value.
# ============================================================================================

# --- sampling budget -------------------------------------------------------------------------
# A -Once must answer inside ONCE_BUDGET_MS. Measured on this box: Get-Process -Name 10-24 ms,
# GetExtendedTcpTable 2-6 ms, EnumWindows 3-8 ms, Get-Service ~12 ms, raw-input drain ~0 ms; the
# sink thread owns the collection so only the settle sleep below is chargered to the budget.
#
# WHY THE RESIDENT SINK REPLACED THE PER-POLL WINDOW (measured 2026-11-29, the 09:45:28 daemon):
# the old cycle registered the sink, listened 400 ms, then unregistered again. At a 1500 ms poll
# period that is a 27% duty cycle, so ~73% of a locally typing user's keystrokes were never seen:
# lastPhysicalMs went 8.96 h stale while the user was sitting at the keyboard, the input clock kept
# advancing, and the mismatch was read as "someone else is driving". A resident sink receives for
# the WHOLE interval, so there is no window to miss and the physical clock stays honest.
# ONCE_DRAIN_MS is now only the time we give the sink thread to settle before draining - the
# coverage comes from residence, not from this sleep.
$ONCE_DRAIN_MS           = 80    # resident path: settle before draining the sink queue
$ONCE_COLD_OBSERVE_MS    = 400   # first call in a process (nothing was collecting before it)
$ONCE_OBSERVE_MS         = $ONCE_DRAIN_MS  # name kept for -Explain/self-test display
$OBSERVE_MIN_MS          = 0     # 0 = "pick the default for this call"; any explicit value wins
$OBSERVE_MAX_MS          = 1200  # clamp: must stay under the guardian's 1.5 s poll period
$ONCE_BUDGET_MS          = 600   # contractual ceiling in the steady state (measured 150-210 ms)
$SINK_MAX_QUEUE          = 4096  # events buffered before the oldest are dropped (drain is 1/poll)
$UIA_HARD_TIMEOUT_MS     = 1500  # a single UIA read can block ~8 s on this box, so it is hard-capped
                                 # and abandoned mid-walk once the stopwatch passes this
$UIA_MIN_INTERVAL_MS     = 20000 # UIA is rate limited: at most one attempt per 20 s
$UIA_MAX_ELEMENTS        = 120   # descend at most this many descendants (never the whole subtree)
$UIA_MIN_BUDGET_LEFT_MS  = 900   # only start UIA when this much of the budget is still unused
                                 # (UIA is only reachable when the rest of the sample was fast)

# --- input clock divergence (signal 2) --------------------------------------------------------
$PHYSICAL_INPUT_WINDOW_MS = 5000 # physical input this recent => the user is at the machine
                                 # => local_control, never blacken. 5 s covers typing pauses.
$PHYSICAL_PRESENCE_MS     = 15000 # HARD gate: physical input this recent forbids `controlled`
                                 # outright. Wider than the verdet window on purpose - even a
                                 # 400 ms listen window misses a sparse typist, and the presence
                                 # memory is persisted in the baseline across polls, so a user who
                                 # is actually at the keyboard never loses this protection.
$DIVERGENCE_GAP_MS        = 300  # GetLastInputInfo must lead the last physical WM_INPUT by more
                                 # than this to count as divergence (absorbs message-queue jitter)
$SYSTEM_INPUT_ACTIVE_MS   = 15000 # only judge divergence while the system input is this fresh;
                                 # beyond it the input is old news and attribution is unreliable

# --- baseline self-learning / liveness guards -------------------------------------------------
$BASELINE_MIN_SAMPLES     = 3    # idle polls collected before a session may be reported at all;
                                 # below this every endpoint/process/window still looks foreign
$WARMUP_POLLS_DEFAULT     = 3    # polls a NEW host process must complete before `controlled` is
                                 # reachable (startup settle: endpoint churn + cold baseline)
$CONTROLLED_STREAK_K      = 2    # consecutive polls of strong evidence required for `controlled`
$ENDPOINT_PROMOTE_POLLS   = 3    # a new endpoint that keeps showing up with no other session
                                 # signal is folded into the baseline after this many polls
                                 # (ToDesk re-registering its heartbeat host must not look foreign)
$BASELINE_MAX_ENDPOINTS   = 24   # cap so a pathological net keeps the JSON small
$BASELINE_MAX_DEVICES     = 64

# --- what counts as a ToDesk process / session window -----------------------------------------
$TD_PROC_NAME_PATTERN     = '^(todesk|zagent)$'          # exact names only: measured ToDesk.exe
                                                          # service + UI + session child. todesk-mcp /
                                                          # ToDesk_Setup / updaters come and go on
                                                          # their own and must not look like a session
$SESSION_WIN_PATTERN      = '(?i)todesk|smile|client|desk'  # TODESK_CLIENT/ToDesk_Client, H-SMILE-FRAME

# --- gate A: ToDesk must actually be running (necessary, NEVER evidence on its own) ------------
# ToDesk.exe and ToDesk_Service stay resident whether or not anybody is connected, so "ToDesk is
# up" proves only that the machine COULD be controlled. It is a veto in one direction only: when
# ToDesk is not running, no remote control is possible, so the verdict is idle/score 0 whatever
# else was seen. It never adds score and never counts as a session.
$TD_SERVICE_NAME          = 'ToDesk_Service'
$TD_IDENTITY_REG_PATH     = 'HKLM:\SOFTWARE\ToDesk'      # DeviceName = this box's ToDesk name
$TD_IDENTITY_ALIAS_PATHS  = @(
  (Join-Path $env:LOCALAPPDATA 'ToDesk\devicealias.json'),  # measured on this box: deviceid here
  (Join-Path $env:APPDATA      'ToDesk\devicealias.json')
)

# --- gate B: session structure, strong vs weak -------------------------------------------------
# STRONG (b1/b2/b3) - each is a state the idle box does not have:
#   b1 new session process   : a ToDesk process COUNT above the idle baseline. Counted, not PID -
#                              ToDesk re-spawning itself with a new PID must not look like b1.
#   b2 TODESK_CLIENT window  : present during yesterday's real inbound session, absent while idle.
#   b3 peer-named H-SMILE-FRAME: title neither empty, nor "ToDesk", nor this box's own identity
#                              (DeviceName / deviceid / computer name). "PeerDevice" is such a peer name.
# WEAK (b4) - new Established endpoint AND new listening port. The idle box satisfies this all by
# itself (relay 198.51.100.10:8081/21343 plus new listen ports 9106/9108/...), so b4 can only ever
# raise the verdict to session_unknown and must never be treated as a session.
$TD_CLIENT_CLASS_NORM     = 'todeskclient'   # class names compared after stripping separators
$TD_PEER_CLASS_NORM       = 'hsmileframe'
$TD_WEAK_NEEDS_BOTH       = $true            # b4 requires a new endpoint AND a new listen port
# A peer-named H-SMILE-FRAME window is NOT automatically a session: measured 2026-11-29 10:01, this
# idle box shows a visible "H-SMILE-FRAME|PeerDevice" window permanently - it is the ToDesk main window
# still titled with the last peer it talked to. So b3 fires once and is then FOLDED INTO the learned
# window set, which is what makes it a "a session window APPEARED" signal instead of "a window
# exists". Adoption only happens on a poll with no positive evidence and no b1/b2, so a window that
# shows up together with injected input (a real session) is never adopted and keeps firing b3.
# With WIN_PROMOTE_POLLS = 1 a lingering peer window can hold b3 for one poll only, which alone can
# never reach `controlled` (that needs CONTROLLED_STREAK_K consecutive polls).
$WIN_PROMOTE_POLLS        = 1
# UIA is only ever MEDIUM evidence here, never sufficient on its own. Measured on this box, the
# only Chinese strings ToDesk exposes are settings and changelog prose - "允许控制本设备" is the
# label of a settings toggle, "1、新增主被控录屏功能" is a changelog line, "被控端功能..." describes
# an option. A keyword scan over those fakes a session out of text that is present while idle.
# So the pattern only accepts wording that can exist *only* during a live inbound session, and
# anything that smells of settings/help/changelog is rejected outright.
$UIA_CONTROLLED_PATTERN   = '正在被远程控制|正在被控制|已被远程控制|远程正在控制|对方正在控制|远程会话已建立|屏幕正在被|正在被查看'
$UIA_EXCLUDE_PATTERN      = '设置|功能|版本|更新|公告|说明|教程|帮助|新增|支持|、'
# A hit also has to contain real CJK: the probe recordings hold double-encoded runs where a
# Chinese pattern matches the broken bytes of U+FFFD sequences.
$UIA_CJK_PATTERN          = '[\u4e00-\u9fff]'

# --- score = "likelihood this machine is being controlled" (0-100) ----------------------------
$SCORE_IDLE               = 0    # no session-shaped signal at all
$SCORE_LOCAL_CAP          = 25   # session exists but the user's own hands explain it
$SCORE_UNKNOWN_BASE       = 40   # session exists, direction undecidable -> let the caller decide
$SCORE_UNKNOWN_PER_MED    = 8    # + per medium signal
$SCORE_CONTROLLED_BASE    = 70   # at least one strong "not the user's hands" signal
$SCORE_CONTROLLED_PER_MED = 7    # + per medium signal, capped at 100

$LOG_MAX_BYTES            = 262144  # sessiondetect.log is truncated past this so it cannot grow forever

$ScriptDir     = Split-Path -Parent $MyInvocation.MyCommand.Path
$BaselinePath  = Join-Path $ScriptDir 'session-baseline.json'
$LogPath       = Join-Path $ScriptDir 'sessiondetect.log'
$BaselineSchema = 2

# ============================================================================================
# NATIVE HELPERS (single Add-Type; ~5 ms warm)
# ============================================================================================
$NativeCs = @'
using System;
using System.Text;
using System.Net;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Diagnostics;
using System.Threading;

public static class TdSig
{
    // ---- TCP owner table (Get-NetTCPConnection takes ~805 ms and blows the budget) ----------
    [DllImport("iphlpapi.dll", SetLastError = true)]
    static extern uint GetExtendedTcpTable(IntPtr pTcpTable, ref int pdwSize, bool bOrder, int ulAf, int tableClass, uint reserved);
    const int AF_INET = 2, AF_INET6 = 23, TCP_TABLE_OWNER_PID_ALL = 5;
    const uint MIB_TCP_STATE_ESTAB = 5;
    const int ERROR_INSUFFICIENT_BUFFER = 122;

    public static List<string> TcpEstablished(HashSet<int> pids)
    {
        var res = new List<string>();
        try { ReadV4(pids, res); } catch { }
        try { ReadV6(pids, res); } catch { }
        return res;
    }

    static void ReadV4(HashSet<int> pids, List<string> res)
    {
        int size = 0;
        uint r = GetExtendedTcpTable(IntPtr.Zero, ref size, true, AF_INET, TCP_TABLE_OWNER_PID_ALL, 0);
        if (r != (uint)ERROR_INSUFFICIENT_BUFFER || size <= 0) return;
        IntPtr buf = Marshal.AllocHGlobal(size);
        try {
            r = GetExtendedTcpTable(buf, ref size, true, AF_INET, TCP_TABLE_OWNER_PID_ALL, 0);
            if (r != 0) return;
            int n = Marshal.ReadInt32(buf);
            for (int i = 0; i < n; i++) {
                IntPtr row = (IntPtr)((long)buf + 4 + i * 24);
                uint state = (uint)Marshal.ReadInt32(row, 0);
                if (state != MIB_TCP_STATE_ESTAB) continue;
                int lport = Ntohs((uint)Marshal.ReadInt32(row, 8));
                uint raddr = (uint)Marshal.ReadInt32(row, 12);
                int rport = Ntohs((uint)Marshal.ReadInt32(row, 16));
                int pid = Marshal.ReadInt32(row, 20);
                if (!pids.Contains(pid)) continue;
                var ip = new IPAddress(BitConverter.GetBytes(raddr));
                res.Add(pid + "|" + lport + "|" + ip + ":" + rport);
            }
        } finally { Marshal.FreeHGlobal(buf); }
    }

    static void ReadV6(HashSet<int> pids, List<string> res)
    {
        int size = 0;
        uint r = GetExtendedTcpTable(IntPtr.Zero, ref size, true, AF_INET6, TCP_TABLE_OWNER_PID_ALL, 0);
        if (r != (uint)ERROR_INSUFFICIENT_BUFFER || size <= 0) return;
        IntPtr buf = Marshal.AllocHGlobal(size);
        try {
            r = GetExtendedTcpTable(buf, ref size, true, AF_INET6, TCP_TABLE_OWNER_PID_ALL, 0);
            if (r != 0) return;
            int n = Marshal.ReadInt32(buf);
            for (int i = 0; i < n; i++) {
                IntPtr row = (IntPtr)((long)buf + 4 + i * 56);
                int lport = Ntohs((uint)Marshal.ReadInt32(row, 20));
                int rport = Ntohs((uint)Marshal.ReadInt32(row, 40));
                uint state = (uint)Marshal.ReadInt32(row, 44);
                int pid = Marshal.ReadInt32(row, 48);
                if (state != MIB_TCP_STATE_ESTAB || !pids.Contains(pid)) continue;
                var b = new byte[16]; Marshal.Copy((IntPtr)((long)row + 24), b, 0, 16);
                var ip = new IPAddress(b);
                if (ip.IsIPv4MappedToIPv6) ip = ip.MapToIPv4();
                res.Add(pid + "|" + lport + "|" + ip + ":" + rport);
            }
        } finally { Marshal.FreeHGlobal(buf); }
    }

    public static List<string> TcpListen(HashSet<int> pids)
    {
        var res = new List<string>();
        var all = new List<string>();
        try { ReadListenV4(pids, res); } catch { }
        return res;
    }
    static void ReadListenV4(HashSet<int> pids, List<string> res)
    {
        // TCP_TABLE_OWNER_PID_LISTENER = 3
        int size = 0;
        uint r = GetExtendedTcpTable(IntPtr.Zero, ref size, true, AF_INET, 3, 0);
        if (r != (uint)ERROR_INSUFFICIENT_BUFFER || size <= 0) return;
        IntPtr buf = Marshal.AllocHGlobal(size);
        try {
            r = GetExtendedTcpTable(buf, ref size, true, AF_INET, 3, 0);
            if (r != 0) return;
            int n = Marshal.ReadInt32(buf);
            for (int i = 0; i < n; i++) {
                IntPtr row = (IntPtr)((long)buf + 4 + i * 24);
                int lport = Ntohs((uint)Marshal.ReadInt32(row, 8));
                int pid = Marshal.ReadInt32(row, 20);
                if (!pids.Contains(pid)) continue;
                res.Add(lport.ToString());
            }
        } finally { Marshal.FreeHGlobal(buf); }
    }

    static int Ntohs(uint v) { return (int)(((v & 0xFF) << 8) | ((v >> 8) & 0xFF)); }

    // ---- windows ---------------------------------------------------------------------------
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);

    public static List<string> Windows(HashSet<int> pids)
    {
        var res = new List<string>();
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            uint pid; GetWindowThreadProcessId(h, out pid);
            if (!pids.Contains((int)pid)) return true;
            var t = new StringBuilder(512); GetWindowTextW(h, t, 512);
            var c = new StringBuilder(256); GetClassNameW(h, c, 256);
            res.Add(pid + "|" + (IsWindowVisible(h) ? "V" : "H") + "|" + c + "|" + t);
            return true;
        }, IntPtr.Zero);
        return res;
    }

    // ---- raw input -------------------------------------------------------------------------
    const int  WM_INPUT         = 0x00FF;
    const uint RID_INPUT        = 0x10000003;
    const uint RIDI_DEVICENAME  = 0x20000007;
    const uint RIM_TYPEMOUSE    = 0;
    const uint RIM_TYPEKEYBOARD = 1;
    const uint RIDEV_INPUTSINK  = 0x00000100;
    const uint RIDEV_REMOVE     = 0x00000001;
    static readonly IntPtr HWND_MESSAGE = (IntPtr)(-3);

    [StructLayout(LayoutKind.Sequential)] public struct RAWINPUTDEVICE { public ushort usUsagePage; public ushort usUsage; public uint dwFlags; public IntPtr hwndTarget; }
    [StructLayout(LayoutKind.Sequential)] struct RAWINPUTDEVICELIST { public IntPtr hDevice; public uint dwType; }
    [StructLayout(LayoutKind.Sequential)] struct RAWINPUTHEADER { public uint dwType; public uint dwSize; public IntPtr hDevice; public IntPtr wParam; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct WNDCLASSEX {
        public uint cbSize; public uint style; public IntPtr lpfnWndProc; public int cbClsExtra; public int cbWndExtra;
        public IntPtr hInstance; public IntPtr hIcon; public IntPtr hCursor; public IntPtr hbrBackground;
        public string lpszMenuName; public string lpszClassName; public IntPtr hIconSm; }
    [StructLayout(LayoutKind.Sequential)] struct POINT { public int x; public int y; }
    [StructLayout(LayoutKind.Sequential)] struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam; public IntPtr lParam; public uint time; public POINT pt; }
    [StructLayout(LayoutKind.Sequential)] struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }

    delegate IntPtr WndProcDelegate(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "RegisterClassExW")]
    static extern ushort RegisterClassEx(ref WNDCLASSEX c);
    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateWindowEx(uint ex, string cls, string name, uint style, int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr inst, IntPtr param);
    [DllImport("user32.dll")] static extern IntPtr DefWindowProc(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern bool DestroyWindow(IntPtr h);
    [DllImport("kernel32.dll")] static extern IntPtr GetModuleHandle(string n);
    [DllImport("user32.dll", SetLastError = true)] static extern bool RegisterRawInputDevices(RAWINPUTDEVICE[] d, uint n, uint size);
    [DllImport("user32.dll")] static extern uint GetRawInputData(IntPtr raw, uint cmd, IntPtr buf, ref uint size, uint headerSize);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern uint GetRawInputDeviceInfo(IntPtr dev, uint cmd, IntPtr data, ref uint size);
    [DllImport("user32.dll")] static extern uint GetRawInputDeviceList(IntPtr list, ref uint count, uint size);
    [DllImport("user32.dll")] static extern bool PeekMessage(out MSG m, IntPtr h, uint min, uint max, uint remove);
    [DllImport("user32.dll")] static extern bool TranslateMessage(ref MSG m);
    [DllImport("user32.dll")] static extern IntPtr DispatchMessage(ref MSG m);
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
    [DllImport("kernel32.dll")] static extern uint GetTickCount();

    // Resident sink state. These are STATICS of a type that Add-Type compiles once per process, so
    // the guardian's in-process `& sessiondetect.ps1 -Once` calls share them: the sink is created
    // on the first call and keeps receiving for the life of the daemon.
    static WndProcDelegate _proc;
    static IntPtr _hwnd = IntPtr.Zero;
    static bool _registered = false;
    static Thread _pumpThread = null;
    static volatile bool _stop = false;
    static int _lastDrainTick = 0;
    static int _dropped = 0;
    static readonly object _sync = new object();
    static readonly ManualResetEventSlim _threadDone = new ManualResetEventSlim(false);
    // "tick|kind|hdev|path" where path is a device path, "<NULL>" (hDevice==0, user-mode injection)
    // or "<UNREADABLE>" (a real hDevice whose name the driver would not hand over).
    static readonly List<string> _events = new List<string>();

    static string DevName(IntPtr dev)
    {
        if (dev == IntPtr.Zero) return null;              // user-mode injection (SendInput/UIA)
        uint size = 0;
        GetRawInputDeviceInfo(dev, RIDI_DEVICENAME, IntPtr.Zero, ref size);
        if (size == 0) return "";
        IntPtr b = Marshal.AllocHGlobal((int)size * 2);
        try {
            uint r = GetRawInputDeviceInfo(dev, RIDI_DEVICENAME, b, ref size);
            if (r == 0xFFFFFFFF || r == 0) return "";
            return Marshal.PtrToStringUni(b);
        } finally { Marshal.FreeHGlobal(b); }
    }

    /** every mouse/keyboard device path the HID stack currently exposes */
    public static List<string> DeviceList()
    {
        var res = new List<string>();
        uint n = 0, sz = (uint)Marshal.SizeOf(typeof(RAWINPUTDEVICELIST));
        GetRawInputDeviceList(IntPtr.Zero, ref n, sz);
        if (n == 0) return res;
        IntPtr buf = Marshal.AllocHGlobal((int)(n * sz));
        try {
            if (GetRawInputDeviceList(buf, ref n, sz) == 0xFFFFFFFF) return res;
            for (int i = 0; i < n; i++) {
                var d = (RAWINPUTDEVICELIST)Marshal.PtrToStructure((IntPtr)((long)buf + i * sz), typeof(RAWINPUTDEVICELIST));
                if (d.dwType != RIM_TYPEMOUSE && d.dwType != RIM_TYPEKEYBOARD) continue;
                string p = DevName(d.hDevice);
                if (!string.IsNullOrEmpty(p)) res.Add(p);
            }
        } finally { Marshal.FreeHGlobal(buf); }
        return res;
    }

    static IntPtr WndProc(IntPtr h, uint m, IntPtr w, IntPtr l)
    {
        if (m == WM_INPUT) { try { OnInput(l); } catch { } }
        return DefWindowProc(h, m, w, l);
    }

    static void OnInput(IntPtr raw)
    {
        uint hdrSize = (uint)Marshal.SizeOf(typeof(RAWINPUTHEADER));
        uint size = 0;
        GetRawInputData(raw, RID_INPUT, IntPtr.Zero, ref size, hdrSize);
        if (size == 0) return;
        IntPtr buf = Marshal.AllocHGlobal((int)size);
        try {
            if (GetRawInputData(raw, RID_INPUT, buf, ref size, hdrSize) == 0xFFFFFFFF) return;
            var hdr = (RAWINPUTHEADER)Marshal.PtrToStructure(buf, typeof(RAWINPUTHEADER));
            string dev;
            if (hdr.hDevice == IntPtr.Zero) dev = "<NULL>";
            else {
                string p = DevName(hdr.hDevice);
                dev = string.IsNullOrEmpty(p) ? "<UNREADABLE>" : p;
            }
            string kind = hdr.dwType == RIM_TYPEMOUSE ? "M" : (hdr.dwType == RIM_TYPEKEYBOARD ? "K" : "H");
            lock (_sync) {
                if (_events.Count >= 4096) { _events.RemoveAt(0); _dropped++; }
                _events.Add(GetTickCount().ToString() + "|" + kind + "|" + hdr.hDevice.ToInt64() + "|" + dev);
            }
        } finally { Marshal.FreeHGlobal(buf); }
    }

    static ManualResetEventSlim _ready = new ManualResetEventSlim(false);

    static void PumpLoop()
    {
        // This thread owns the sink window, so it must also be the one that pumps and destroys it:
        // WM_INPUT is POSTED to the queue of the thread that owns the window, and a later -Once call
        // is not guaranteed to run on that thread. Pumping here is what makes coverage continuous.
        _hwnd = CreateWindowEx(0, "TdSigRawSink", "tdsig", 0, 0, 0, 0, 0, HWND_MESSAGE, IntPtr.Zero, GetModuleHandle(null), IntPtr.Zero);
        _ready.Set();
        if (_hwnd == IntPtr.Zero) { _threadDone.Set(); return; }
        MSG msg;
        while (!_stop) {
            bool any = false;
            while (PeekMessage(out msg, IntPtr.Zero, 0, 0, 1)) { TranslateMessage(ref msg); DispatchMessage(ref msg); any = true; }
            if (!any) Thread.Sleep(4);
        }
        DestroyWindow(_hwnd);
        _hwnd = IntPtr.Zero;
        _threadDone.Set();
    }

    public static bool SinkResident { get { lock (_sync) { return _registered && _hwnd != IntPtr.Zero; } } }
    public static int LastDrainTick { get { return _lastDrainTick; } }

    /** idempotent: register window class + message window + raw-input sink once, keep them forever */
    public static string EnsureSink()
    {
        lock (_sync) {
            if (_registered && _hwnd != IntPtr.Zero) return "";
            const string cls = "TdSigRawSink";   // FIXED name: a per-call GUID leaked a class per poll
            if (_proc == null) {
                _proc = new WndProcDelegate(WndProc);
                var wc = new WNDCLASSEX();
                wc.cbSize = (uint)Marshal.SizeOf(typeof(WNDCLASSEX));
                wc.lpfnWndProc = Marshal.GetFunctionPointerForDelegate(_proc);
                wc.hInstance = GetModuleHandle(null);
                wc.lpszClassName = cls;
                if (RegisterClassEx(ref wc) == 0) {
                    int e = Marshal.GetLastWin32Error();
                    if (e != 1410) return "RegisterClassEx:" + e;   // 1410 = already registered
                }
                _stop = false;
            }
            if (_hwnd == IntPtr.Zero) {
                _ready.Reset();
                var t = new Thread(new ThreadStart(PumpLoop));
                t.IsBackground = true;      // never keeps the host process alive
                t.Name = "TdSigRawSink";
                _pumpThread = t;
                t.Start();
                _ready.Wait(2500);          // the window is created on that thread, not on this one
                if (_hwnd == IntPtr.Zero) return "CreateWindowEx:" + Marshal.GetLastWin32Error();
            }
            if (!_registered) {
                var devs = new RAWINPUTDEVICE[2];
                devs[0].usUsagePage = 0x01; devs[0].usUsage = 0x02; devs[0].dwFlags = RIDEV_INPUTSINK; devs[0].hwndTarget = _hwnd;
                devs[1].usUsagePage = 0x01; devs[1].usUsage = 0x06; devs[1].dwFlags = RIDEV_INPUTSINK; devs[1].hwndTarget = _hwnd;
                if (!RegisterRawInputDevices(devs, 2, (uint)Marshal.SizeOf(typeof(RAWINPUTDEVICE))))
                    return "RegisterRawInputDevices:" + Marshal.GetLastWin32Error();
                _registered = true;
            }
            return "";
        }
    }

    /** let the sink thread collect for ms; collection itself is continuous and needs no window */
    public static int Pump(int ms)
    {
        var sw = Stopwatch.StartNew();
        if (ms > 0) Thread.Sleep(ms);
        return (int)sw.ElapsedMilliseconds;
    }

    public static List<string> DrainRawEx()
    {
        lock (_sync) {
            var a = new List<string>(_events);
            _events.Clear();
            _lastDrainTick = (int)GetTickCount();
            return a;
        }
    }
    public static int Dropped { get { return _dropped; } }

    /** release the sink (registration + window + thread). Only -ResetSink / -RawDump call this. */
    public static void ReleaseSink()
    {
        bool had = false;
        lock (_sync) { had = (_pumpThread != null); _stop = true; }
        if (had) { try { _threadDone.Wait(1500); } catch { } }
        lock (_sync) {
            if (_registered) {
                var devs = new RAWINPUTDEVICE[2];
                devs[0].usUsagePage = 0x01; devs[0].usUsage = 0x02; devs[0].dwFlags = RIDEV_REMOVE; devs[0].hwndTarget = IntPtr.Zero;
                devs[1].usUsagePage = 0x01; devs[1].usUsage = 0x06; devs[1].dwFlags = RIDEV_REMOVE; devs[1].hwndTarget = IntPtr.Zero;
                try { RegisterRawInputDevices(devs, 2, (uint)Marshal.SizeOf(typeof(RAWINPUTDEVICE))); } catch { }
                _registered = false;
            }
            _hwnd = IntPtr.Zero;
            _events.Clear();
            _dropped = 0;
            _pumpThread = null;
            _stop = false;
            _threadDone.Reset();
        }
    }

    /** absolute unix-ms of the last system-wide input, the idle age, and the raw tick count */
    public static string LastInput()
    {
        var li = new LASTINPUTINFO();
        li.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
        if (!GetLastInputInfo(ref li)) return "";
        uint idle = GetTickCount() - li.dwTime;
        long ms = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - idle;
        return ms + "|" + idle + "|" + li.dwTime;
    }
}
'@

$addTypeSw = [Diagnostics.Stopwatch]::StartNew()
try { Add-Type -TypeDefinition $NativeCs -Language CSharp -ErrorAction Stop }
catch {
  # If the type already exists in this session Add-Type throws; that is harmless.
  if (-not ('TdSig' -as [type])) { Write-Error $_; exit 3 }
}
# Cold-start cost is reported, never hidden: on the FIRST -Once of a daemon process this is the C#
# compile plus the sink thread start, and the caller's budget must not be blamed on the sensor.
$addTypeMs = [int]$addTypeSw.ElapsedMilliseconds

# ============================================================================================
# small utilities
# ============================================================================================
function Get-NowMs { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
function Get-Stamp { (Get-Date).ToString('HH:mm:ss') }

function Write-Log([string]$line) {
  try {
    if ((Test-Path -LiteralPath $LogPath) -and (Get-Item -LiteralPath $LogPath).Length -gt $LOG_MAX_BYTES) {
      Set-Content -LiteralPath $LogPath -Value '' -Encoding utf8
    }
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
  } catch { }
}

function New-Baseline {
  [ordered]@{
    schema       = $BaselineSchema
    learnedAt    = (Get-Date).ToString('s')
    learnSamples = 0
    host         = $env:COMPUTERNAME
    procNames    = [ordered]@{}   # process-name -> highest instance count seen while idle
    procPids     = @()            # last idle pid set, only used to notice a full restart
    endpoints    = @()            # "ip:port" of remote Established peers seen while idle
    listenPorts  = @()
    winKeys      = @()            # "class|title" of ToDesk windows seen while idle
    physDevices  = @()            # raw-input device paths seen while idle
    runtime      = [ordered]@{
      lastPhysicalMs = 0          # unix-ms of the last WM_INPUT from a known physical device
      lastSystemMs   = 0          # unix-ms of the last system-wide input (GetLastInputInfo)
      lastUiaMs      = 0          # unix-ms of the last UIA attempt (rate limit)
      warmPid        = 0          # host process the warmup counter belongs to
      warmPidTime    = 0          # that host process's start time (guards against PID reuse)
      warmPolls      = 0          # polls that host process has completed
      strongStreak   = 0          # consecutive polls of strong evidence (hysteresis for `controlled`)
      epPending      = [ordered]@{}  # "ip:port" -> polls seen without other session evidence
      winPending     = [ordered]@{}  # "class|title" -> polls seen while nothing else pointed at a session
    }
  }
}

function Read-Baseline {
  if (-not (Test-Path -LiteralPath $BaselinePath)) { return $null }
  try {
    $o = Get-Content -LiteralPath $BaselinePath -Raw -Encoding utf8 | ConvertFrom-Json
    if (-not $o -or $o.schema -ne $BaselineSchema) { return $null }
    # ConvertFrom-Json gives PSCustomObject; hand back a plain ordered hashtable shape
    $b = New-Baseline
    $b.learnedAt = [string]$o.learnedAt
    $b.learnSamples = [int]$o.learnSamples
    $b.host = [string]$o.host
    if ($o.procNames) { foreach ($p in $o.procNames.PSObject.Properties) { $b.procNames[$p.Name] = [int]$p.Value } }
    if ($o.procPids)  { $b.procPids  = @($o.procPids) }
    if ($o.endpoints) { $b.endpoints = @($o.endpoints) }
    if ($o.listenPorts) { $b.listenPorts = @($o.listenPorts) }
    if ($o.winKeys)   { $b.winKeys   = @($o.winKeys) }
    if ($o.physDevices) { $b.physDevices = @($o.physDevices) }
    if ($o.runtime) {
      $b.runtime.lastPhysicalMs = [long]$o.runtime.lastPhysicalMs
      $b.runtime.lastSystemMs   = [long]$o.runtime.lastSystemMs
      $b.runtime.lastUiaMs      = [long]$o.runtime.lastUiaMs
      if ($null -ne $o.runtime.warmPid)      { $b.runtime.warmPid      = [int]$o.runtime.warmPid }
      if ($null -ne $o.runtime.warmPidTime)  { $b.runtime.warmPidTime  = [long]$o.runtime.warmPidTime }
      if ($null -ne $o.runtime.warmPolls)    { $b.runtime.warmPolls    = [int]$o.runtime.warmPolls }
      if ($null -ne $o.runtime.strongStreak) { $b.runtime.strongStreak = [int]$o.runtime.strongStreak }
      if ($o.runtime.epPending) { foreach ($p in $o.runtime.epPending.PSObject.Properties) { $b.runtime.epPending[$p.Name] = [int]$p.Value } }
      if ($o.runtime.winPending) { foreach ($p in $o.runtime.winPending.PSObject.Properties) { $b.runtime.winPending[$p.Name] = [int]$p.Value } }
    }
    return $b
  } catch { return $null }
}

function Save-Baseline($b) {
  try {
    if ($b.endpoints.Count -gt $BASELINE_MAX_ENDPOINTS) { $b.endpoints = @($b.endpoints | Select-Object -Last $BASELINE_MAX_ENDPOINTS) }
    if ($b.physDevices.Count -gt $BASELINE_MAX_DEVICES) { $b.physDevices = @($b.physDevices | Select-Object -Last $BASELINE_MAX_DEVICES) }
    ($b | ConvertTo-Json -Depth 8 -Compress) | Set-Content -LiteralPath $BaselinePath -Encoding utf8
  } catch { }
}

function Add-Unique($list, $values) {
  $out = [System.Collections.Generic.List[string]]::new()
  foreach ($v in $list) { if (-not $out.Contains([string]$v)) { $out.Add([string]$v) } }
  foreach ($v in $values) { if ($v -and -not $out.Contains([string]$v)) { $out.Add([string]$v) } }
  return ,$out.ToArray()
}

function Test-Loopback([string]$ip) {
  if (-not $ip) { return $true }
  if ($ip -eq '0.0.0.0' -or $ip -eq '::' -or $ip -eq '::1') { return $true }
  if ($ip -match '^127\.') { return $true }
  if ($ip -match '^(fe80|fc|fd)') { return $true }   # link-local / unique-local
  return $false
}

# ============================================================================================
# LIVE SAMPLING
# ============================================================================================
function Get-ToDeskServiceState {
  try {
    $svc = Get-Service -Name $TD_SERVICE_NAME -ErrorAction SilentlyContinue
    if (-not $svc) { return '未注册' }
    return [string]$svc.Status          # Running / Stopped / StartPending / ...
  } catch { return 'unknown' }
}

# The names this box answers to inside ToDesk. A ToDesk window titled with one of these is a window
# about THIS machine; a window titled with anything else is a window about a PEER (b3).
function Get-LocalIdentity {
  $id = [System.Collections.Generic.List[string]]::new()
  $id.Add($env:COMPUTERNAME)
  try {
    $v = (Get-ItemProperty -Path $TD_IDENTITY_REG_PATH -Name DeviceName -ErrorAction Stop).DeviceName
    if ($v) { $id.Add([string]$v) }
  } catch { }
  foreach ($p in $TD_IDENTITY_ALIAS_PATHS) {
    try {
      if (-not (Test-Path -LiteralPath $p)) { continue }
      $j = Get-Content -LiteralPath $p -Raw -Encoding utf8 | ConvertFrom-Json
      foreach ($row in @($j)) {
        if ($row.deviceid)   { $id.Add([string]$row.deviceid) }
        if ($row.defaultalias) { $id.Add([string]$row.defaultalias) }
      }
    } catch { }
  }
  return ,@($id | Where-Object { $_ } | Select-Object -Unique)
}

function Test-LocalIdentityTitle([string]$title, $identity) {
  if (-not $title) { return $false }
  $t = $title.Trim()
  foreach ($i in $identity) {
    if (-not $i) { continue }
    if ($t -eq $i) { return $true }
    if ($t.IndexOf($i, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
  }
  return $false
}

function Get-LiveSample {
  param([int]$Observe = 0)
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $s = [ordered]@{
    ok = $true; procNames = [ordered]@{}; pids = @(); procStarts = @()
    endpoints = @(); listenPorts = @(); winKeys = @(); winRaw = @(); devices = @(); rawEvents = @()
    systemInputMs = 0; systemIdleMs = -1; rawErr = ''
    sysTickBefore = 0; sysTickAfter = 0; inputDuringWindow = $false; observeMs = 0
    sinkMode = 'cold'; coldStartMs = 0; sincePrevCall = 0; prevDrainTick = 0; rawDropped = 0
    toDeskRunning = $false; toDeskService = ''
  }

  $procs = @(Get-Process -Name ToDesk, ZAgent -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match $TD_PROC_NAME_PATTERN })
  foreach ($p in $procs) {
    $n = $p.ProcessName
    if ($s.procNames.Contains($n)) { $s.procNames[$n] = $s.procNames[$n] + 1 } else { $s.procNames[$n] = 1 }
    $st = 0
    try { $st = [DateTimeOffset]$p.StartTime } catch { }
    $s.procStarts += ("{0}#{1}#{2}" -f $n, $p.Id, $st)
  }
  $s.pids = @($procs | ForEach-Object { [int]$_.Id })
  $s.toDeskRunning = ($s.pids.Count -gt 0)
  $s.toDeskService = Get-ToDeskServiceState

  $pidSet = [System.Collections.Generic.HashSet[int]]::new()
  foreach ($id in $s.pids) { [void]$pidSet.Add($id) }

  if ($pidSet.Count -gt 0) {
    try {
      foreach ($c in [TdSig]::TcpEstablished($pidSet)) { $s.endpoints += [string]$c }
      foreach ($l in [TdSig]::TcpListen($pidSet)) { $s.listenPorts += [string]$l }
      foreach ($w in [TdSig]::Windows($pidSet)) { $s.winRaw += [string]$w }
    } catch { $s.ok = $false }
  }

  # window key = "class|title"; remember only what could ever be a ToDesk conversation window
  $keys = [System.Collections.Generic.List[string]]::new()
  foreach ($w in $s.winRaw) {
    $parts = $w.Split('|')
    if ($parts.Count -lt 4) { continue }
    $cls = $parts[2]; $title = $parts[3]
    $k = "$cls|$title"
    if (-not $keys.Contains($k)) { $keys.Add($k) }
  }
  $s.winKeys = $keys.ToArray()

  try { $s.devices = @([TdSig]::DeviceList()) } catch { }

  # The input clock is sampled immediately before and after the drain. It is now only MEDIUM
  # evidence: an advancing clock with no physical WM_INPUT means "something moved the clock and we
  # did not see whose hand it was", which is exactly what a resident sink stops producing.
  $liBefore = [TdSig]::LastInput()
  if ($liBefore) { $s.sysTickBefore = [uint32]($liBefore.Split('|')[2]) }

  $prevTick = [int][TdSig]::LastDrainTick
  $s.prevDrainTick = $prevTick
  $cold = -not [TdSig]::SinkResident
  $s.sinkMode = $(if ($cold) { 'cold' } else { 'resident' })
  $coldSw = [Diagnostics.Stopwatch]::StartNew()
  $err = [TdSig]::EnsureSink()
  if ($cold) {
    # the compile that made the type exist, plus the registration/thread start
    $s.coldStartMs = [int]$coldSw.ElapsedMilliseconds + [int]$addTypeMs
  }
  if ($err) { $s.rawErr = $err }
  else {
    $win = $Observe
    if ($win -le 0) { $win = $(if ($cold) { $ONCE_COLD_OBSERVE_MS } else { $ONCE_DRAIN_MS }) }
    $s.observeMs = [int]$win
    [void][TdSig]::Pump($win)
    $s.rawEvents = @([TdSig]::DrainRawEx())
    $s.rawDropped = [int][TdSig]::Dropped
    $n = 0
    foreach ($ev in $s.rawEvents) {
      $tk = 0
      [void][int]::TryParse(($ev.Split('|', 4)[0]), [ref]$tk)
      if ($prevTick -le 0 -or $tk -gt $prevTick) { $n++ }
    }
    $s.sincePrevCall = $n
  }

  $li = [TdSig]::LastInput()
  if ($li) {
    $p = $li.Split('|')
    $s.systemInputMs = [long]$p[0]
    $s.systemIdleMs  = [int]$p[1]
    $s.sysTickAfter  = [uint32]$p[2]
  }
  if ($s.sysTickBefore -gt 0 -and $s.sysTickAfter -ne $s.sysTickBefore) { $s.inputDuringWindow = $true }

  $s.elapsedMs = [int]$sw.ElapsedMilliseconds
  return $s
}

# ============================================================================================
# DECISION
# ============================================================================================
function Get-Decision {
  param($Sample, $Baseline, [switch]$NoUia, [int]$Warmup = 0)

  $now = Get-NowMs
  $learnSamples = [int]$Baseline.learnSamples
  $bootstrap = ($learnSamples -lt $BASELINE_MIN_SAMPLES)
  $warmPolls = [int]$Baseline.runtime.warmPolls
  $inWarmup = ($Warmup -gt 0 -and $warmPolls -lt $Warmup)
  $prevStreak = [int]$Baseline.runtime.strongStreak

  # ---------- gate A: is ToDesk even here? ----------
  # A veto, never evidence. ToDesk.exe/ToDesk_Service stay resident between sessions, so "it is
  # running" says only that this box COULD be controlled. But if it is not running, no ToDesk
  # remote session can exist, and every other signal is noise from something else.
  $toDeskRunning = [bool]$Sample.toDeskRunning
  $serviceState = [string]$Sample.toDeskService

  # ---------- candidate signals (session-shaped, direction unknown) ----------
  $baseEp = @($Baseline.endpoints)
  $newEp = @()
  foreach ($e in $Sample.endpoints) {
    $p = $e.Split('|')
    if ($p.Count -lt 3) { continue }
    $ipPort = $p[2]
    $ip = ($ipPort -split ':')[0]
    if (Test-Loopback $ip) { continue }
    if ($baseEp -notcontains $ipPort) { if ($newEp -notcontains $ipPort) { $newEp += $ipPort } }
  }

  $basePorts = @($Baseline.listenPorts)
  $newListen = @()
  foreach ($l in $Sample.listenPorts) {
    if (-not $l) { continue }
    if ($basePorts -notcontains $l -and $newListen -notcontains $l) { $newListen += $l }
  }

  $newProcs = @()
  foreach ($n in $Sample.procNames.Keys) {
    $have = 0
    if ($Baseline.procNames.Contains($n)) { $have = [int]$Baseline.procNames[$n] }
    if ([int]$Sample.procNames[$n] -gt $have) { $newProcs += ("$n+{0}" -f ([int]$Sample.procNames[$n] - $have)) }
  }
  # "resident only" = the live process set is a subset of the idle set with no count growth. This is
  # the normal state of an idle box and must never be read as a session.
  $procMatched = ($newProcs.Count -eq 0 -and -not $bootstrap)
  foreach ($n in $Sample.procNames.Keys) { if (-not $Baseline.procNames.Contains($n)) { $procMatched = $false } }

  $baseWin = @($Baseline.winKeys)
  $newWins = @()
  foreach ($k in $Sample.winKeys) {
    if ($baseWin -contains $k) { continue }
    if ($k -match $SESSION_WIN_PATTERN) { $newWins += $k }
  }

  # ---------- gate B: structural evidence, strong (b1/b2/b3) vs weak (b4) ----------
  $pendingWins = $Baseline.runtime.winPending
  $clientWins = @()
  $peerWins   = @()
  $identity   = $null
  foreach ($w in $Sample.winRaw) {
    $p = $w.Split('|')
    if ($p.Count -lt 4) { continue }
    $cls = [string]$p[2]; $title = [string]$p[3]
    $norm = ($cls -replace '[^A-Za-z0-9]', '').ToLowerInvariant()
    if ($norm -eq $TD_CLIENT_CLASS_NORM) { $clientWins += ("{0}|{1}" -f $cls, $title); continue }
    if ($norm -eq $TD_PEER_CLASS_NORM) {
      $key = "$cls|$title"
      if ($baseWin -contains $key) { continue }          # learned while nothing was happening
      if ($pendingWins.Contains($key) -and [int]$pendingWins[$key] -ge $WIN_PROMOTE_POLLS) { continue }
      if ($null -eq $identity) { $identity = Get-LocalIdentity }
      $t = $title.Trim()
      if ($t -and ($t -ne 'ToDesk') -and (-not (Test-LocalIdentityTitle $t $identity))) {
        $peerWins += $t
      }
    }
  }

  $hits = @()
  if ($newProcs.Count -gt 0) { $hits += 'b1' }
  if ($clientWins.Count -gt 0) { $hits += 'b2' }
  if ($peerWins.Count -gt 0) { $hits += 'b3' }
  $weak = @()
  if ($newEp.Count -gt 0 -and $newListen.Count -gt 0) { $weak += 'b4' }

  $strongStructure = ($hits.Count -gt 0)     # this is what a session looks like; b4 is NOT
  $weakStructure   = ($weak.Count -gt 0)

  # ---------- input provenance: the ONLY route to `controlled` ----------
  $physSet = @($Baseline.physDevices)
  $physEventMs = 0
  $physEvents = 0
  $nullEvents = 0
  $unknownDevEvents = 0
  $unreadableEvents = 0
  $unknownDevs = @()
  foreach ($ev in $Sample.rawEvents) {
    $p = $ev.Split('|', 4)
    if ($p.Count -lt 4) { continue }
    $dev = $p[3]
    if ($dev -eq '<NULL>')       { $nullEvents++; continue }        # user-mode injection
    if ($dev -eq '<UNREADABLE>') { $unreadableEvents++; continue }  # real handle, no name: medium only
    if ($physSet -contains $dev) { $physEvents++; $physEventMs = $now; continue }
    $unknownDevEvents++
    if ($unknownDevs -notcontains $dev) { $unknownDevs += $dev }
  }

  # devices that are present but were never seen while idle (a driver-installed virtual HID is
  # always enumerated, so this alone is only a hint; it becomes strong with an event)
  $newDevices = @()
  foreach ($d in $Sample.devices) { if ($physSet -notcontains $d) { $newDevices += $d } }

  $lastPhys = [long]$Baseline.runtime.lastPhysicalMs
  if ($physEventMs -gt $lastPhys) { $lastPhys = $physEventMs }

  $physAgeMs = -1
  if ($lastPhys -gt 0) { $physAgeMs = $now - $lastPhys }
  $physKnown = ($physSet.Count -gt 0)

  # physical input this recent => the user's own hands => reverse protection (verdict level)
  $physicalRecent = ($physAgeMs -ge 0 -and $physAgeMs -le $PHYSICAL_INPUT_WINDOW_MS)
  # physical input this recent => `controlled` is forbidden outright, whatever this poll saw
  $physicalPresence = ($physAgeMs -ge 0 -and $physAgeMs -le $PHYSICAL_PRESENCE_MS)

  # POSITIVE EVIDENCE = an event this poll actually received whose provenance is not this machine's
  # own hardware. Nothing inferred from clocks may enter this variable - that inference is what
  # blacked out a user at 09:45:39 on 2026-11-29.
  $positiveEvidence = ($nullEvents -gt 0 -or $unknownDevEvents -gt 0)
  $nonPhysicalInput = $positiveEvidence

  # clock divergence: kept, deliberately demoted. It can raise the score of session_unknown and it
  # can never reach `controlled`.
  $clockAdvanced = ($Sample.inputDuringWindow -eq $true)
  $physIsStale = ($physAgeMs -lt 0 -or $physAgeMs -gt $DIVERGENCE_GAP_MS)
  $diverged = ($clockAdvanced -and $physEvents -eq 0 -and $Sample.rawErr -eq '' -and $physIsStale)
  $gapMs = 0
  if ($diverged) { $gapMs = $(if ($lastPhys -gt 0) { $now - $lastPhys } else { -1 }) }

  $inputActiveNoPhysical = (-not $diverged) -and ($Sample.systemIdleMs -ge 0) -and `
                           ($Sample.systemIdleMs -le $SYSTEM_INPUT_ACTIVE_MS) -and (-not $physicalRecent)

  # ---------- assemble ----------
  $session = ($strongStructure -or $weakStructure)
  $candCount = $newEp.Count + $newProcs.Count + $newWins.Count + $newListen.Count + $peerWins.Count + $clientWins.Count

  # ---------- liveness guards: any one of them forbids `controlled` ----------
  $guards = @()
  if ($inWarmup)            { $guards += 'warmup' }
  if ($bootstrap)           { $guards += 'baseline-learning' }
  if (-not $physKnown)      { $guards += 'no-physical-device-known' }
  if ($physAgeMs -lt 0)     { $guards += 'physical-clock-unknown' }
  elseif ($physicalPresence) { $guards += 'physical-input-present' }
  if (-not $strongStructure) { $guards += 'no-session-structure' }
  if (-not $positiveEvidence) { $guards += 'no-positive-evidence' }

  $strongNow = ($toDeskRunning -and $strongStructure -and $positiveEvidence -and ($guards.Count -eq 0))
  $streak = 0
  if ($strongNow) { $streak = $prevStreak + 1 }
  $controlledOk = ($strongNow -and $streak -ge $CONTROLLED_STREAK_K)

  $inputSource = 'none'
  if ($nullEvents -gt 0) { $inputSource = 'non_physical' }
  elseif ($unknownDevEvents -gt 0) { $inputSource = 'non_physical' }
  elseif ($physEvents -gt 0 -or $physicalRecent) { $inputSource = 'physical' }
  elseif ($clockAdvanced) { $inputSource = 'clock_only' }

  $ev = [ordered]@{
    newEndpoints     = @($newEp)
    newProcs         = @($newProcs)
    newWindows       = @($newWins)
    newListenPorts   = @($newListen)
    toDeskRunning    = $toDeskRunning
    toDeskPids       = @($Sample.pids)
    toDeskService    = $serviceState
    toDeskBaselineMatched = $procMatched
    sessionProcesses = @($newProcs)
    procStarts       = @($Sample.procStarts)
    structural       = [ordered]@{ strong = $strongStructure; hits = @($hits); weak = @($weak) }
    structuralStrong = $strongStructure
    structuralWeak   = $(if ($weakStructure) { 'b4' } else { '' })
    structuralDetail = [ordered]@{
      b1_newProcess  = @($newProcs)
      b2_clientWin   = @($clientWins | Select-Object -First 3)
      b3_peerWin     = @($peerWins | Select-Object -First 3)
      b4_endpoint    = @($newEp | Select-Object -First 4)
      b4_listenPort  = @($newListen | Select-Object -First 6)
    }
    nonPhysicalEvents = [ordered]@{ nullDev = $nullEvents; unknownDev = $unknownDevEvents }
    physAgeMs        = $physAgeMs
    sysIdleMs        = $Sample.systemIdleMs
    inputGapMs       = $gapMs
    rawEvents        = @($Sample.rawEvents).Count
    rawPhysical      = $physEvents
    rawNullDev       = $nullEvents
    rawUnknown       = $unknownDevEvents
    rawUnreadable    = $unreadableEvents
    rawDropped       = [int]$Sample.rawDropped
    sincePrevCall    = [int]$Sample.sincePrevCall
    inWinInput       = [bool]$clockAdvanced
    clockOnly        = [bool]$diverged
    positive         = [bool]$positiveEvidence
    inputSource      = $inputSource
    strongStreak     = $streak
    streakNeeded     = $CONTROLLED_STREAK_K
    guards           = $guards
    sinkMode         = [string]$Sample.sinkMode
    coldStartMs      = [int]$Sample.coldStartMs
    observeMs        = [int]$Sample.observeMs
    newDevices       = @($newDevices | Select-Object -First 3)
    uia              = 'skipped'
    io               = 'disabled'
    bootstrap        = $bootstrap
    warmupLeft       = $(if ($Warmup -gt 0) { [Math]::Max(0, $Warmup - $warmPolls) } else { 0 })
    learnSamples     = $learnSamples
    elapsedMs        = $Sample.elapsedMs
  }
  if ($Sample.rawErr) { $ev.rawErr = $Sample.rawErr }

  # GATE A: ToDesk is not running -> nothing to decide, and nothing may escalate. This is checked
  # before the baseline gate so an uninstalled/unloaded ToDesk can never be reported as a session.
  if (-not $toDeskRunning) {
    return [ordered]@{ session = $false; verdict = 'idle'; score = $SCORE_IDLE; streak = 0; evidence = $ev }
  }

  # With no baseline yet (first boot, or right after -Reset) every endpoint/process/window looks
  # foreign, so reporting a session would be a fabrication. Learn first, report from the next poll.
  if ($bootstrap) {
    return [ordered]@{ session = $false; verdict = 'idle'; score = $SCORE_IDLE; streak = 0; evidence = $ev }
  }

  if (-not $session) {
    return [ordered]@{ session = $false; verdict = 'idle'; score = $SCORE_IDLE; streak = 0; evidence = $ev }
  }

  if ($physicalRecent) {
    # never blacken a user who is at the keyboard; physical input beats every session signal
    return [ordered]@{ session = $false; verdict = 'local_control'; score = $SCORE_LOCAL_CAP; streak = 0; evidence = $ev }
  }

  if ($controlledOk) {
    $med = $hits.Count + [Math]::Min(2, $newEp.Count)
    if ($newDevices.Count -gt 0) { $med++ }
    $score = $SCORE_CONTROLLED_BASE + $SCORE_CONTROLLED_PER_MED * $med
    if ($score -gt 100) { $score = 100 }
    return [ordered]@{ session = $true; verdict = 'controlled'; score = $score; streak = $streak; evidence = $ev }
  }

  # Everything else is a session whose direction is not proven. Loud enough to watch, never enough
  # to blacken the screen.
  $med = $hits.Count + [Math]::Min(2, $newEp.Count)
  if ($newDevices.Count -gt 0) { $med++ }
  if ($inputActiveNoPhysical) { $med++ }
  if ($strongNow) { $med++ }   # one round of strong evidence short of the hysteresis
  if ($diverged) { $med++ }    # clock moved with nothing to attribute it to: worth watching only

  # optional, best effort, and only ever medium evidence
  if (-not $NoUia) {
    $uiaRes = Test-UiaControlled $Sample $ev
    $ev.uia = $uiaRes
    if ($uiaRes -eq 'hit') { $med++ }
  }

  $score = $SCORE_UNKNOWN_BASE + $SCORE_UNKNOWN_PER_MED * $med
  if ($score -gt ($SCORE_CONTROLLED_BASE - 1)) { $score = $SCORE_CONTROLLED_BASE - 1 }
  return [ordered]@{ session = $true; verdict = 'session_unknown'; score = $score; streak = $streak; evidence = $ev }
}

# UIA is best effort only: hard timeout, element cap, rate limited, never allowed to block.
function Test-UiaControlled($Sample, $ev) {
  try {
    if ($Sample.pids.Count -eq 0) { return 'no_window' }
    $now = Get-NowMs
    $lastUia = [long]$script:BaselineForUia.runtime.lastUiaMs
    if ($lastUia -gt 0 -and ($now - $lastUia) -lt $UIA_MIN_INTERVAL_MS) { return 'ratelimited' }
    if ($Sample.elapsedMs -gt ($ONCE_BUDGET_MS - $UIA_MIN_BUDGET_LEFT_MS)) { return 'no_budget' }

    $script:BaselineForUia.runtime.lastUiaMs = $now
    if (-not ('System.Windows.Automation.AutomationElement' -as [type])) {
      try {
        Add-Type -AssemblyName UIAutomationClient -ErrorAction Stop
        Add-Type -AssemblyName UIAutomationTypes -ErrorAction Stop
      } catch { return 'unavailable' }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $trueCond = [System.Windows.Automation.Condition]::TrueCondition
    foreach ($id in $Sample.pids) {
      if ($sw.ElapsedMilliseconds -gt $UIA_HARD_TIMEOUT_MS) { return 'timeout' }
      $cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ProcessIdProperty, [int]$id)
      $tops = $root.FindAll([System.Windows.Automation.TreeScope]::Children, $cond)
      foreach ($top in $tops) {
        if ($sw.ElapsedMilliseconds -gt $UIA_HARD_TIMEOUT_MS) { return 'timeout' }
        $els = $top.FindAll([System.Windows.Automation.TreeScope]::Descendants, $trueCond)
        $c = 0
        foreach ($e in $els) {
          if (++$c -gt $UIA_MAX_ELEMENTS) { break }
          if ($sw.ElapsedMilliseconds -gt $UIA_HARD_TIMEOUT_MS) { return 'timeout' }
          $t = ''
          try { $t = [string]$e.Current.Name } catch { continue }
          if (-not $t -or $t.Length -gt 200) { continue }
          $mm = [regex]::Match($t, $UIA_CONTROLLED_PATTERN)
          if ($mm.Success -and $mm.Value -match $UIA_CJK_PATTERN -and $t -notmatch $UIA_EXCLUDE_PATTERN) {
            $ev.uiaText = $t
            $ev.uiaMs = [int]$sw.ElapsedMilliseconds
            return 'hit'
          }
        }
      }
    }
    $ev.uiaMs = [int]$sw.ElapsedMilliseconds
    return 'miss'
  } catch { return 'error' }
}

# ============================================================================================
# BASELINE UPDATE (only ever learns from samples we judge idle)
# ============================================================================================
function Update-BaselineFromIdle($Baseline, $Sample, $Decision) {
  $Baseline.learnSamples = [int]$Baseline.learnSamples + 1
  $Baseline.learnedAt = (Get-Date).ToString('s')

  foreach ($n in $Sample.procNames.Keys) {
    $cur = 0
    if ($Baseline.procNames.Contains($n)) { $cur = [int]$Baseline.procNames[$n] }
    if ([int]$Sample.procNames[$n] -gt $cur) { $Baseline.procNames[$n] = [int]$Sample.procNames[$n] }
  }
  $Baseline.procPids = @($Sample.pids)

  $eps = @()
  foreach ($e in $Sample.endpoints) {
    $p = $e.Split('|')
    if ($p.Count -lt 3) { continue }
    $ip = ($p[2] -split ':')[0]
    if (Test-Loopback $ip) { continue }
    if ($eps -notcontains $p[2]) { $eps += $p[2] }
  }
  # Endpoints are NOT adopted here. An idle poll that adopts the very endpoint it just saw would
  # swallow b4 before it can ever be b4 (measured in replay: probe2 00:06:13 shows the endpoint,
  # 00:06:17 adds the listen port, and immediate adoption made the pair impossible to observe).
  # Update-BaselineRuntime owns endpoint adoption through epPending.
  $Baseline.listenPorts = Add-Unique $Baseline.listenPorts $Sample.listenPorts
  $Baseline.winKeys = Add-Unique $Baseline.winKeys $Sample.winKeys
  $Baseline.physDevices = Add-Unique $Baseline.physDevices $Sample.devices
}

function Update-BaselineRuntime($Baseline, $Sample, $Decision) {
  if ($Sample.systemInputMs -gt 0) { $Baseline.runtime.lastSystemMs = [long]$Sample.systemInputMs }
  $now = Get-NowMs
  foreach ($ev in $Sample.rawEvents) {
    $p = $ev.Split('|', 4)
    if ($p.Count -lt 4) { continue }
    $dev = $p[3]
    if ($dev -eq '<NULL>' -or $dev -eq '<UNREADABLE>') { continue }   # injected / unnameable: never "physical"
    if (@($Baseline.physDevices) -contains $dev) { $Baseline.runtime.lastPhysicalMs = $now }
  }

  # endpoint promotion: a foreign endpoint that keeps appearing with nothing else session-shaped is
  # ToDesk re-homing its own heartbeat/relay, not a stranger. Fold it in after ENDPOINT_PROMOTE_POLLS
  # polls. Gated on "nothing else is happening" so the endpoints of a REAL session are never adopted:
  # b4 must be able to survive long enough to be observed at all.
  $pending = [ordered]@{}
  if ($Decision.evidence.newEndpoints.Count -gt 0) {
    $otherEvidence = ((@($Decision.evidence.newProcs).Count + @($Decision.evidence.newWindows).Count) -gt 0) -or `
                     [bool]$Decision.evidence.structuralStrong
    foreach ($ep in $Decision.evidence.newEndpoints) {
      $n = 1
      if ($Baseline.runtime.epPending.Contains($ep)) { $n = [int]$Baseline.runtime.epPending[$ep] + 1 }
      if (-not $otherEvidence -and $n -ge $ENDPOINT_PROMOTE_POLLS) {
        $Baseline.endpoints = Add-Unique $Baseline.endpoints @($ep)
      } else { $pending[$ep] = $n }
    }
  }
  $Baseline.runtime.epPending = $pending

  # A newly seen session window is a session signal only while it is NEW. Adopt it into the learned
  # window set on a poll that shows nothing else session-shaped (no b1/b2, no positive evidence):
  # a peer-named window that merely lingers then stops firing b3, while a window that arrived WITH
  # injected input is never adopted and keeps firing for the whole session. Without this, ToDesk's
  # main window ("H-SMILE-FRAME|PeerDevice") is a permanent b3 on an idle box - measured 2026-11-29 10:01.
  $evr = $Decision.evidence
  $cleanForWins = ((-not $evr.positive) -and
                   (@($evr.structuralDetail.b1_newProcess).Count -eq 0) -and
                   (@($evr.structuralDetail.b2_clientWin).Count -eq 0))
  $wp = [ordered]@{}
  foreach ($k in @($evr.newWindows)) {
    if (-not $k) { continue }
    $n = 1
    if ($Baseline.runtime.winPending.Contains($k)) { $n = [int]$Baseline.runtime.winPending[$k] + 1 }
    if ($cleanForWins -and $n -ge $WIN_PROMOTE_POLLS) {
      $Baseline.winKeys = Add-Unique $Baseline.winKeys @($k)
    } else { $wp[$k] = $n }
  }
  $Baseline.runtime.winPending = $wp
}

# ============================================================================================
# MODE: -Reset
# ============================================================================================
if ($Reset) {
  try {
    if (Test-Path -LiteralPath $BaselinePath) { Remove-Item -LiteralPath $BaselinePath -Force }
    $msg = "{0} RESET baseline removed" -f (Get-Date).ToString('s')
    Write-Log $msg
    Write-Output $msg
    return
  } catch { Write-Error $_; exit 1 }
}

# ============================================================================================
# MODE: -Replay <jsonl>   (offline, in-memory baseline, touches no file on disk)
# ============================================================================================
function ConvertFrom-ReplayRow($o) {
  $r = [ordered]@{ t = [string]$o.t; procNames = [ordered]@{}; endpoints = @(); listenPorts = @(); winKeys = @(); uiaText = @() }

  foreach ($p in @($o.procs)) {
    if (-not $p) { continue }
    $n = ([string]$p).Split('#')[0]
    # the probes matched 'todesk|zagent' loosely and so recorded todesk-mcp / ToDesk_Setup; the live
    # detector only counts exact ToDesk/ZAgent names, and replay has to judge the same population
    if ($n -notmatch $TD_PROC_NAME_PATTERN) { continue }
    if ($r.procNames.Contains($n)) { $r.procNames[$n] = $r.procNames[$n] + 1 } else { $r.procNames[$n] = 1 }
  }

  # probe2/probe3 style: "pid|State|Lport|ip:port"
  foreach ($c in @($o.conn)) {
    if (-not $c) { continue }
    $k = ([string]$c).Split('|')
    if ($k.Count -ge 4) { $r.endpoints += ("{0}|{1}|{2}" -f $k[0], $k[2], $k[3]) }
  }
  # probe.ps1 style: "pid:State:ip:port"
  foreach ($c in @($o.tcp)) {
    if (-not $c) { continue }
    $k = ([string]$c).Split(':')
    if ($k.Count -ge 4) { $r.endpoints += ("{0}|{1}|{2}:{3}" -f $k[0], $k[1], $k[2], $k[3]) }
  }

  # probe2: "pid|V|class|title"   probe3/probe: "pid|title" or "name#pid:title"
  foreach ($w in @($o.wins)) {
    if (-not $w) { continue }
    $k = ([string]$w).Split('|')
    if ($k.Count -ge 4) { $r.winKeys += ("{0}|{1}" -f $k[2], $k[3]) }
  }
  foreach ($w in @($o.win)) {
    if (-not $w) { continue }
    $s = [string]$w
    if ($s -match ':') { $t = $s.Substring($s.IndexOf(':') + 1); $r.winKeys += ("?|{0}" -f $t) }
  }

  foreach ($u in @($o.uiaText)) { if ($u) { $r.uiaText += [string]$u } }

  # probe2/probe3 recorded listen ports as "pid|L<port>"; without them b4 (new endpoint AND new
  # listen port) could never fire in replay and the whole weak-evidence class would be invisible.
  foreach ($l in @($o.listen)) {
    if (-not $l) { continue }
    $v = ([string]$l).Split('|')[-1]
    $v = ($v -replace '^[Ll]', '').Trim()
    if ($v -and ($r.listenPorts -notcontains $v)) { $r.listenPorts += $v }
  }
  return $r
}

if ($Replay) {
  if (-not (Test-Path -LiteralPath $Replay)) { Write-Error "replay file not found: $Replay"; exit 2 }
  $rows = @()
  foreach ($line in (Get-Content -LiteralPath $Replay -Encoding utf8)) {
    if (-not $line -or -not $line.StartsWith('{')) { continue }
    try { $rows += (ConvertFrom-ReplayRow ($line | ConvertFrom-Json)) } catch { }
  }
  if ($rows.Count -eq 0) { Write-Error "no sample rows in $Replay"; exit 2 }

  # learn the baseline from the file's own head (the recordings all start idle), then walk it
  $memBaseline = New-Baseline
  $learnN = [Math]::Min(3, $rows.Count)
  for ($i = 0; $i -lt $learnN; $i++) {
    $memBaseline.learnSamples++
    $rr = $rows[$i]
    foreach ($n in $rr.procNames.Keys) { $memBaseline.procNames[$n] = [int]$rr.procNames[$n] }
    $eps = @()
    foreach ($e in $rr.endpoints) { $p = $e.Split('|'); if ($p.Count -ge 3 -and -not (Test-Loopback ($p[2] -split ':')[0])) { $eps += $p[2] } }
    $memBaseline.endpoints = Add-Unique $memBaseline.endpoints $eps
    $memBaseline.listenPorts = Add-Unique $memBaseline.listenPorts $rr.listenPorts
    $memBaseline.winKeys = Add-Unique $memBaseline.winKeys $rr.winKeys
  }
  if ($memBaseline.learnSamples -lt $BASELINE_MIN_SAMPLES) { $memBaseline.learnSamples = $BASELINE_MIN_SAMPLES }

  Write-Output ("# replay {0}  rows={1}  learned-from-first={2}  baselineProc={3}  baselineEp=[{4}]" -f `
    (Split-Path -Leaf $Replay), $rows.Count, $learnN,
    (($memBaseline.procNames.Keys | ForEach-Object { "$_x$($memBaseline.procNames[$_])" }) -join ','),
    ($memBaseline.endpoints -join ', '))

  $decisions = @()
  foreach ($rr in $rows) {
    $wraw = @()
    foreach ($k in $rr.winKeys) { $wraw += ('0|V|' + $k) }
    $sample = [ordered]@{
      ok = $true; procNames = $rr.procNames; pids = @(); procStarts = @()
      endpoints = $rr.endpoints; listenPorts = $rr.listenPorts
      winKeys = $rr.winKeys; winRaw = $wraw; devices = @(); rawEvents = @()
      systemInputMs = 0; systemIdleMs = -1; rawErr = ''; elapsedMs = 0
      sysTickBefore = 0; sysTickAfter = 0; inputDuringWindow = $false; observeMs = 0
      sinkMode = 'replay'; coldStartMs = 0; sincePrevCall = 0; prevDrainTick = 0; rawDropped = 0
      # a recording only exists if ToDesk was running; the row's own process list decides it
      toDeskRunning = ($rr.procNames.Count -gt 0); toDeskService = 'replay'
    }
    # replay has no raw-input sensor and our fake clock is the row timestamp, so the
    # input-clock signals degrade to "unavailable" instead of firing falsely
    $memBaseline.runtime.lastPhysicalMs = 0
    $d = Get-Decision -Sample $sample -Baseline $memBaseline -NoUia
    $memBaseline.runtime.strongStreak = [int]$d.streak
    # UIA text is medium evidence only (see the UIA_* constants): record it, never let it decide
    if ($rr.uiaText.Count -gt 0) {
      $hit = @($rr.uiaText | Where-Object {
          $mm = [regex]::Match([string]$_, $UIA_CONTROLLED_PATTERN)
          $mm.Success -and $mm.Value -match $UIA_CJK_PATTERN -and ([string]$_ -notmatch $UIA_EXCLUDE_PATTERN)
        })
      if ($d.verdict -ne 'idle' -and $d.verdict -ne 'local_control') {
        if ($hit.Count -gt 0) { $d.evidence.uia = 'hit'; $d.evidence.uiaText = $hit[0] }
        else { $d.evidence.uia = 'miss' }
      }
    }
    $decisions += [pscustomobject]@{ t = $rr.t; d = $d }
    if ($d.verdict -eq 'idle') { Update-BaselineFromIdle $memBaseline $sample $d }
    Update-BaselineRuntime $memBaseline $sample $d
  }

  # group consecutive non-idle samples into windows
  $windows = @(); $cur = @()
  foreach ($x in $decisions) {
    if ($x.d.verdict -ne 'idle') { $cur += $x }
    elseif ($cur.Count -gt 0) { $windows += ,$cur; $cur = @() }
  }
  if ($cur.Count -gt 0) { $windows += ,$cur }

  foreach ($w in $windows) {
    $verdicts = ($w | ForEach-Object { $_.d.verdict } | Group-Object | Sort-Object Count -Descending)
    $main = $verdicts[0].Name
    $maxScore = ($w | ForEach-Object { [int]$_.d.score } | Measure-Object -Maximum).Maximum
    $aggEp = @(); $aggProc = @(); $aggWin = @()
    foreach ($x in $w) {
      foreach ($e in $x.d.evidence.newEndpoints) { if ($aggEp -notcontains $e) { $aggEp += $e } }
      foreach ($e in $x.d.evidence.newProcs) { $aggProc += $e }
      foreach ($e in $x.d.evidence.newWindows) { if ($aggWin -notcontains $e) { $aggWin += $e } }
    }
    Write-Output ("[WINDOW] {0} -> {1}  samples={2}  verdict={3}  score={4}  mix={5}" -f `
      $w[0].t, $w[$w.Count - 1].t, $w.Count, $main, $maxScore,
      (($verdicts | ForEach-Object { "$($_.Name):$($_.Count)" }) -join '/'))
    Write-Output ("         evidence: newEndpoints=[{0}] newProcs=[{1}] newWindows=[{2}] inputSource={3}" -f `
      ($aggEp -join ', '),
      ((($aggProc | Sort-Object -Unique) -join ', ')),
      ($aggWin -join ', '),
      ($w[0].d.evidence.inputSource))
    if ($w[0].d.evidence.uiaText) { Write-Output ("         uiaText: {0}" -f $w[0].d.evidence.uiaText) }
  }

  $nSession = @($decisions | Where-Object { $_.d.session }).Count
  Write-Output ("[SUMMARY] samples={0} session={1} idle={2} windows={3} verdicts={4}" -f `
    $decisions.Count, $nSession, ($decisions.Count - $nSession), $windows.Count,
    ((($decisions | ForEach-Object { $_.d.verdict } | Group-Object | ForEach-Object { "$($_.Name):$($_.Count)" })) -join ' '))

  # per-second timeline of only the non-idle samples, so a window boundary can be checked by eye
  $prevIdle = $true
  foreach ($x in $decisions) {
    $isIdle = ($x.d.verdict -eq 'idle')
    if ($isIdle -ne $prevIdle) { Write-Output ("         edge {0} -> {1}" -f $x.t, $x.d.verdict) }
    $prevIdle = $isIdle
  }
  return
}

# ============================================================================================
# MODE: -Explain
# ============================================================================================
if ($Explain) {
  $b = Read-Baseline
  $fresh = $false
  if (-not $b) { $b = New-Baseline; $fresh = $true }
  $sample = Get-LiveSample
  $script:BaselineForUia = $b
  $d = Get-Decision -Sample $sample -Baseline $b
  $now = Get-NowMs

  Write-Output "sessiondetect.ps1 -Explain   $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')   host=$env:COMPUTERNAME"
  Write-Output ""
  Write-Output "BASELINE  $BaselinePath"
  Write-Output ("  schema={0} learnSamples={1} learnedAt={2} {3}" -f $b.schema, $b.learnSamples, $b.learnedAt, $(if ($fresh) { '(none yet -> would be created)' } else { '' }))
  Write-Output ("  procNames    {0}" -f (($b.procNames.Keys | ForEach-Object { "$_ x$($b.procNames[$_])" }) -join ', '))
  Write-Output ("  endpoints    {0}" -f ($b.endpoints -join ', '))
  Write-Output ("  listenPorts  {0}" -f ($b.listenPorts -join ', '))
  Write-Output ("  winKeys      {0}  (count={1})" -f (($b.winKeys | Select-Object -First 6) -join ' , '), $b.winKeys.Count)
  Write-Output ("  physDevices  {0}  (count={1})" -f (($b.physDevices | Select-Object -First 4) -join ' , '), $b.physDevices.Count)
  Write-Output ("  runtime      lastPhysicalMs={0} lastSystemMs={1} lastUiaMs={2} epPending={3}" -f `
    $b.runtime.lastPhysicalMs, $b.runtime.lastSystemMs, $b.runtime.lastUiaMs, $b.runtime.epPending.Count)
  Write-Output ""
  Write-Output "LIVE SAMPLE  (elapsed $($sample.elapsedMs) ms, sink=$($sample.sinkMode) coldStartMs=$($sample.coldStartMs) observe=$($sample.observeMs) sincePrevCall=$($sample.sincePrevCall))"
  Write-Output ("  toDeskRunning {0}   pids={1}   service={2}" -f $sample.toDeskRunning, ($sample.pids -join ','), $sample.toDeskService)
  Write-Output ("  procNames    {0}" -f (($sample.procNames.Keys | ForEach-Object { "$_ x$($sample.procNames[$_])" }) -join ', '))
  Write-Output ("  procStarts   {0}" -f (($sample.procStarts) -join ' , '))
  Write-Output ("  endpoints    {0}" -f ($sample.endpoints -join ', '))
  Write-Output ("  listenPorts  {0}" -f ($sample.listenPorts -join ', '))
  Write-Output ("  windows      {0}" -f $sample.winKeys.Count)
  foreach ($w in $sample.winRaw) { Write-Output ("    win  {0}" -f $w) }
  Write-Output ("  devices      {0}" -f $sample.devices.Count)
  Write-Output ("  localId      {0}" -f ((Get-LocalIdentity) -join ' , '))
  Write-Output ("  rawEvents    {0}  {1}" -f $sample.rawEvents.Count, (($sample.rawEvents | Select-Object -First 6) -join ' ; '))
  Write-Output ("  rawErr       {0}" -f $(if ($sample.rawErr) { $sample.rawErr } else { '(none)' }))
  Write-Output ("  systemInput  ms={0} idle={1} ms   clockAdvanced={2}" -f $sample.systemInputMs, $sample.systemIdleMs, $sample.inputDuringWindow)
  Write-Output ""
  Write-Output "DECISION"
  Write-Output ("  session={0} verdict={1} score={2}" -f $d.session, $d.verdict, $d.score)
  Write-Output ("  GATE A  toDeskRunning={0} service={1}  (veto only: never evidence)" -f $d.evidence.toDeskRunning, $d.evidence.toDeskService)
  Write-Output ("  GATE B  strong={0} hits=[{1}] weak=[{2}]" -f $d.evidence.structuralStrong, (($d.evidence.structural.hits) -join ','), $d.evidence.structuralWeak)
  Write-Output ("          b1 newProc=[{0}]  b2 clientWin=[{1}]" -f (($d.evidence.structuralDetail.b1_newProcess) -join ','), (($d.evidence.structuralDetail.b2_clientWin) -join ','))
  Write-Output ("          b3 peerWin=[{0}]" -f (($d.evidence.structuralDetail.b3_peerWin) -join ','))
  Write-Output ("          b4 endpoint=[{0}] listenPort=[{1}]  (WEAK: the idle box satisfies this)" -f (($d.evidence.structuralDetail.b4_endpoint) -join ','), (($d.evidence.structuralDetail.b4_listenPort) -join ','))
  Write-Output ("  GATE C  positive={0} nullDev={1} unknownDev={2} unreadable={3} clockOnly={4}" -f $d.evidence.positive, $d.evidence.nonPhysicalEvents.nullDev, $d.evidence.nonPhysicalEvents.unknownDev, $d.evidence.rawUnreadable, $d.evidence.clockOnly)
  Write-Output ("  toDeskBaselineMatched={0} sessionProcesses=[{1}]" -f $d.evidence.toDeskBaselineMatched, (($d.evidence.sessionProcesses) -join ','))
  foreach ($k in $d.evidence.Keys) {
    if ($k -eq 'structural' -or $k -eq 'structuralDetail' -or $k -eq 'nonPhysicalEvents') { continue }
    Write-Output ("  {0,-22} {1}" -f $k, ($d.evidence[$k] -join ', '))
  }
  Write-Output ""
  Write-Output "THRESHOLDS / WEIGHTS"
  Write-Output ("  ONCE_DRAIN_MS            = {0}   (resident: settle before draining; coverage is continuous)" -f $ONCE_DRAIN_MS)
  Write-Output ("  ONCE_COLD_OBSERVE_MS     = {0}   (first call in a process; nothing was collecting before it)" -f $ONCE_COLD_OBSERVE_MS)
  Write-Output ("  ONCE_BUDGET_MS           = {0}   (measured elapsed now {1}; coldStartMs={2})" -f $ONCE_BUDGET_MS, $sample.elapsedMs, $sample.coldStartMs)
  Write-Output ("  PHYSICAL_INPUT_WINDOW_MS = {0}   (physical input this fresh => local_control); physAge={1}" -f $PHYSICAL_INPUT_WINDOW_MS, $d.evidence.physAgeMs)
  Write-Output ("  PHYSICAL_PRESENCE_MS     = {0}   (physical input this fresh => `controlled` forbidden outright)" -f $PHYSICAL_PRESENCE_MS)
  Write-Output ("  DIVERGENCE_GAP_MS        = {0}   (system input must lead physical by more); gap={1}" -f $DIVERGENCE_GAP_MS, $d.evidence.inputGapMs)
  Write-Output ("  SYSTEM_INPUT_ACTIVE_MS   = {0}   (only judge while system input this fresh); sysIdle={1}" -f $SYSTEM_INPUT_ACTIVE_MS, $sample.systemIdleMs)
  Write-Output ("  BASELINE_MIN_SAMPLES     = {0}   (below this only learn, never report)" -f $BASELINE_MIN_SAMPLES)
  Write-Output ("  WARMUP_POLLS_DEFAULT     = {0}   (new host process: no `controlled` this many polls; -WarmupPolls)" -f $WARMUP_POLLS_DEFAULT)
  Write-Output ("  CONTROLLED_STREAK_K      = {0}   (consecutive strong polls required for `controlled`)" -f $CONTROLLED_STREAK_K)
  Write-Output ("  ENDPOINT_PROMOTE_POLLS   = {0}   (foreign endpoint folded in after this many bare polls)" -f $ENDPOINT_PROMOTE_POLLS)
  Write-Output ("  controlled rule          = gate A (ToDesk running) AND strong structure b1|b2|b3 AND a positive")
  Write-Output ("                             non-physical Raw Input event this poll AND {0} consecutive polls." -f $CONTROLLED_STREAK_K)
  Write-Output ("                             clock divergence and b4 are MEDIUM: session_unknown at most.")
  Write-Output ("  UIA: hard timeout {0} ms, rate {1} ms, max {2} elements, needs {3} ms budget left" -f $UIA_HARD_TIMEOUT_MS, $UIA_MIN_INTERVAL_MS, $UIA_MAX_ELEMENTS, $UIA_MIN_BUDGET_LEFT_MS)
  Write-Output ("  IO criterion (3b)        = DISABLED - Win32_Process Read/WriteTransferCount carry no socket bytes")
  return
}

# ============================================================================================
# MODE: -SelfTest   (offline classifier vectors; reads and writes no file, touches no UI)
# Every address, port, window title and device id in these vectors is synthetic
# (RFC 5737 documentation ranges) - none of them is the value of a real machine.
# ============================================================================================
if ($SelfTest) {
  $ST_MOUSE = '\\?\HID#SELFTEST-MOUSE&Col01#1&aaaa&0&0000#{884b96c3-56ef-11d1-bc8c-00a0c91405dd}'
  $ST_VHID  = '\\?\HID#VID_0000&PID_0000&MI_00#8&bbbb&0&0000#{884b96c3-56ef-11d1-bc8c-00a0c91405dd}'

  function New-TestBaseline {
    param([long]$LastPhysicalMs = 0, [int]$LearnSamples = 10, [int]$WarmPolls = 99, [string[]]$Devices)
    $b = New-Baseline
    $b.learnSamples = $LearnSamples
    $b.procNames['ToDesk'] = 1
    $b.procPids = @(111)
    $b.endpoints = @('203.0.113.45:443')
    $b.listenPorts = @('40000')
    $b.winKeys = @('H-SMILE-FRAME|PeerDevice')
    $b.physDevices = @($Devices)
    $b.runtime.lastPhysicalMs = $LastPhysicalMs
    $b.runtime.warmPolls = $WarmPolls
    $b.runtime.strongStreak = 0
    return $b
  }

  function New-TestSample {
    param(
      [string[]]$RawEvents = @(), [bool]$InputDuringWindow = $false, [int]$SysIdle = 600000,
      [string[]]$Endpoints = @(), [string[]]$ListenPorts = @(), [hashtable]$ProcNames = @{},
      [string[]]$WinKeys = @(), [string[]]$Devices = @(),
      [bool]$ToDeskRunning = $true, [string]$ToDeskService = 'Running')
    $raw = @()
    foreach ($k in $WinKeys) { $raw += ('0|V|' + $k) }
    [ordered]@{
      ok = $true; procNames = $ProcNames
      pids = $(if ($ToDeskRunning) { @(111) } else { @() })
      procStarts = $(if ($ToDeskRunning) { @('ToDesk#111#2026-11-29 00:43:46 +08:00') } else { @() })
      endpoints = $Endpoints; listenPorts = $ListenPorts
      winKeys = $WinKeys; winRaw = $raw; devices = $Devices; rawEvents = $RawEvents
      systemInputMs = 0; systemIdleMs = $SysIdle; rawErr = ''
      sysTickBefore = 0; sysTickAfter = 0; inputDuringWindow = $InputDuringWindow
      observeMs = $ONCE_OBSERVE_MS; elapsedMs = 0
      sinkMode = 'resident'; coldStartMs = 0; sincePrevCall = @($RawEvents).Count
      prevDrainTick = 0; rawDropped = 0
      toDeskRunning = $ToDeskRunning; toDeskService = $ToDeskService
    }
  }

  # event strings are "tick|kind|hDevice|path"; built in a loop, never with `+` in argument mode
  function New-EvList {
    param([string]$Path, [string]$Kind = 'M', [int]$Count = 6)
    $l = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $Count; $i++) { [void]$l.Add(('0|' + $Kind + '|0|' + $Path)) }
    return , @($l.ToArray())
  }

  # one poll, mirroring what -Once persists between polls (streak + warmup counter)
  function Step-Poll {
    param($B, $S, [int]$Warm = 0)
    $d = Get-Decision -Sample $S -Baseline $B -NoUia -Warmup $Warm
    $B.runtime.strongStreak = [int]$d.streak
    $B.runtime.warmPolls = [int]$B.runtime.warmPolls + 1
    return $d
  }

  $script:stFails = 0
  function Report-Group {
    param([string]$Id, [string]$Title, [string[]]$Verdicts, [string]$Expect, [string]$Rule)
    $ok = $true
    foreach ($v in $Verdicts) {
      if ($Expect -eq 'NOT_CONTROLLED') { if ($v -eq 'controlled') { $ok = $false } }
      elseif ($v -ne $Expect) { $ok = $false }
    }
    if (-not $ok) { $script:stFails++ }
    Write-Output ("[{0}] {1}" -f $Id, $Title)
    Write-Output ("     rule      : {0}" -f $Rule)
    Write-Output ("     rounds    : verdicts=[{0}]  expect={1}" -f ($Verdicts -join ', '), $Expect)
    Write-Output ("     result    : {0}" -f $(if ($ok) { 'PASS' } else { 'FAIL' }))
  }
  function Check-Bool {
    param([string]$Label, $Actual, $Expect)
    $ok = ([string]$Actual -eq [string]$Expect)
    if (-not $ok) { $script:stFails++ }
    Write-Output ("     {0,-30} : {1,-6} (expect {2,-6}) {3}" -f $Label, $Actual, $Expect, $(if ($ok) { 'ok' } else { 'FAIL' }))
  }
  function Check-Seq {
    param([string]$Id, [string]$Title, [string[]]$Verdicts, [string]$Rule)
    $ok = ($Verdicts[0] -ne 'controlled' -and $Verdicts[1] -eq 'controlled')
    if (-not $ok) { $script:stFails++ }
    Write-Output ("[{0}] {1}" -f $Id, $Title)
    Write-Output ("     rule      : {0}" -f $Rule)
    Write-Output ("     rounds    : verdicts=[{0}]  expect=round1 != controlled, round2 = controlled" -f ($Verdicts -join ', '))
    Write-Output ("     result    : {0}" -f $(if ($ok) { 'PASS' } else { 'FAIL' }))
  }

  $now = Get-NowMs
  $stale = $now - ($PHYSICAL_PRESENCE_MS + 45000)      # physical input far outside every window
  $ident = Get-LocalIdentity
  Write-Output ("SELFTEST vectors   identity=[{0}]   now={1}   K={2}" -f ($ident -join ' , '), $now, $CONTROLLED_STREAK_K)
  Write-Output ""

  # ==========================================================================================
  # A1 / G1   the 2026-11-29 09:45:39 false blackout, exactly
  # session candidates (b4 only: new relay endpoint + new listen port) + system input clock
  # advancing + ZERO raw events in the window. Verdict may never leave session_unknown.
  # ==========================================================================================
  $bA1 = New-TestBaseline -LastPhysicalMs $stale -Devices @($ST_MOUSE)
  $sA1 = New-TestSample -RawEvents @() -InputDuringWindow $true -SysIdle 16 -Devices @($ST_MOUSE) `
         -Endpoints @('111|52525|198.51.100.10:8081') -ListenPorts @('40000', '9106') `
         -ProcNames @{ ToDesk = 1 } -WinKeys @('H-SMILE-FRAME|PeerDevice')
  $vA1 = @(); $dA1 = $null
  for ($i = 0; $i -lt 4; $i++) { $dA1 = Step-Poll $bA1 $sA1 0; $vA1 += $dA1.verdict }
  Report-Group 'A1' 'candidates(b4 only) + system clock advancing + ZERO raw events' $vA1 'session_unknown' `
    'clock divergence is not evidence of a remote operator: it may reach session_unknown and never controlled'
  Write-Output ("     observed  : rawEvents={0} clockOnly={1} positive={2} inputSource={3} sysIdle={4}" -f `
    $dA1.evidence.rawEvents, $dA1.evidence.clockOnly, $dA1.evidence.positive, $dA1.evidence.inputSource, $dA1.evidence.sysIdleMs)
  Write-Output "[G1] same poll - the structure is WEAK, and that is why it is not a session"
  Check-Bool 'toDeskRunning'      $dA1.evidence.toDeskRunning    $true
  Check-Bool 'structuralStrong'   $dA1.evidence.structuralStrong $false
  Check-Bool 'structural.weak'    ($dA1.evidence.structural.weak -join ',') 'b4'
  Check-Bool 'structural.hits'    ($dA1.evidence.structural.hits -join ',') ''
  Check-Bool 'toDeskBaselineMatched' $dA1.evidence.toDeskBaselineMatched $true
  Write-Output ""

  # ==========================================================================================
  # A2 / G2   strong structure (b3 peer window) + NULL-device events -> controlled on round 2
  # ==========================================================================================
  $bA2 = New-TestBaseline -LastPhysicalMs $stale -Devices @($ST_MOUSE)
  $sA2 = New-TestSample -RawEvents (New-EvList -Path '<NULL>' -Count 6) -InputDuringWindow $true -SysIdle 15 `
         -Devices @($ST_MOUSE) -ProcNames @{ ToDesk = 1 } -WinKeys @('H-SMILE-FRAME|PeerDevice', 'H-SMILE-FRAME|PeerRemote')
  $vA2 = @(); $stA2 = @(); $dA2 = $null
  for ($i = 0; $i -lt 3; $i++) { $dA2 = Step-Poll $bA2 $sA2 0; $vA2 += $dA2.verdict; $stA2 += $dA2.streak }
  Check-Seq 'A2' 'b3 peer window + observed NULL-device (injected) events, no physical input' $vA2 `
    "controlled needs positive injection evidence AND strong structure AND $CONTROLLED_STREAK_K consecutive polls"
  Write-Output ("     streaks   : [{0}]   hits=[{1}]  nonPhysical={2}/{3}" -f ($stA2 -join ','), ($dA2.evidence.structural.hits -join ','), $dA2.evidence.nonPhysicalEvents.nullDev, $dA2.evidence.nonPhysicalEvents.unknownDev)
  Write-Output "[G2] same polls - structure is STRONG here (b3)"
  Check-Bool 'structuralStrong'   $dA2.evidence.structuralStrong $true
  Check-Bool 'structural.hits'    ($dA2.evidence.structural.hits -join ',') 'b3'
  Write-Output ""

  # ==========================================================================================
  # A3   strong structure + events from an UNKNOWN device path (virtual HID) -> controlled round 2
  # ==========================================================================================
  $bA3 = New-TestBaseline -LastPhysicalMs $stale -Devices @($ST_MOUSE)
  $sA3 = New-TestSample -RawEvents (New-EvList -Path $ST_VHID -Count 6) -InputDuringWindow $true -SysIdle 15 `
         -Devices @($ST_MOUSE) -ProcNames @{ ToDesk = 1 } -WinKeys @('H-SMILE-FRAME|PeerDevice', 'H-SMILE-FRAME|PeerRemote')
  $vA3 = @()
  for ($i = 0; $i -lt 3; $i++) { $vA3 += (Step-Poll $bA3 $sA3 0).verdict }
  Check-Seq 'A3' 'b3 peer window + events from an unknown device path (=virtual HID)' $vA3 `
    'a device path absent from the learned idle set is non-physical positive evidence'
  Write-Output ""

  # ==========================================================================================
  # A4 / G3   strong structure + PHYSICAL events -> local_control (the user's own hands)
  # ==========================================================================================
  $bA4 = New-TestBaseline -LastPhysicalMs $stale -Devices @($ST_MOUSE)
  $sA4 = New-TestSample -RawEvents (New-EvList -Path $ST_MOUSE -Kind 'K' -Count 2) -InputDuringWindow $false -SysIdle 20 `
         -Devices @($ST_MOUSE) -ProcNames @{ ToDesk = 1 } -WinKeys @('H-SMILE-FRAME|PeerDevice', 'H-SMILE-FRAME|PeerRemote')
  $vA4 = @()
  for ($i = 0; $i -lt 3; $i++) { $vA4 += (Step-Poll $bA4 $sA4 0).verdict }
  Report-Group 'A4' 'strong structure (b3) + PHYSICAL raw events' $vA4 'local_control' `
    'physical input inside PHYSICAL_INPUT_WINDOW_MS forces local_control/session=false'
  Write-Output ""

  # ==========================================================================================
  # A5   injected events but NO session structure at all -> idle (never controlled)
  # ==========================================================================================
  $bA5 = New-TestBaseline -LastPhysicalMs $stale -Devices @($ST_MOUSE)
  $sA5 = New-TestSample -RawEvents (New-EvList -Path '<NULL>' -Count 12) -InputDuringWindow $true -SysIdle 10 `
         -Devices @($ST_MOUSE) -ProcNames @{ ToDesk = 1 } -WinKeys @('H-SMILE-FRAME|PeerDevice')
  $vA5 = @()
  for ($i = 0; $i -lt 4; $i++) { $vA5 += (Step-Poll $bA5 $sA5 0).verdict }
  Report-Group 'A5' 'injected input but no session structure' $vA5 'idle' `
    'injection alone is never a reason to call a machine controlled, and b4 is absent here'
  Write-Output ""

  # ==========================================================================================
  # G4   ToDesk is NOT running -> idle/score 0 whatever else is on the wire
  # ==========================================================================================
  $bG4 = New-TestBaseline -LastPhysicalMs $stale -Devices @($ST_MOUSE)
  $sG4 = New-TestSample -RawEvents (New-EvList -Path '<NULL>' -Count 8) -InputDuringWindow $true -SysIdle 5 `
         -Devices @($ST_MOUSE) -ProcNames @{} -WinKeys @('H-SMILE-FRAME|PeerRemote', 'TODESK_CLIENT|ToDesk_Client') `
         -Endpoints @('111|52525|198.51.100.10:8081') -ListenPorts @('9106') -ToDeskRunning $false -ToDeskService 'Stopped'
  $vG4 = @(); $dG4 = $null; $scG4 = @()
  for ($i = 0; $i -lt 3; $i++) { $dG4 = Step-Poll $bG4 $sG4 0; $vG4 += $dG4.verdict; $scG4 += $dG4.score }
  Report-Group 'G4' 'ToDesk not running + every session/injection signal faked in' $vG4 'idle' `
    'gate A is a veto: no ToDesk process means no ToDesk remote session is possible'
  Write-Output ("     observed  : scores=[{0}] toDeskRunning={1} toDeskService={2}" -f ($scG4 -join ','), $dG4.evidence.toDeskRunning, $dG4.evidence.toDeskService)
  Check-Bool 'toDeskRunning' $dG4.evidence.toDeskRunning $false
  Check-Bool 'score'         $dG4.score 0
  Write-Output ""

  # ==========================================================================================
  # G5   resident process set == baseline + injected input -> never a session
  # ==========================================================================================
  $bG5 = New-TestBaseline -LastPhysicalMs $stale -Devices @($ST_MOUSE)
  $sG5 = New-TestSample -RawEvents (New-EvList -Path '<NULL>' -Count 8) -InputDuringWindow $true -SysIdle 12 `
         -Devices @($ST_MOUSE) -ProcNames @{ ToDesk = 1 } -WinKeys @('H-SMILE-FRAME|PeerDevice') `
         -Endpoints @('203.0.113.45:443') -ListenPorts @('40000')
  $vG5 = @(); $dG5 = $null
  for ($i = 0; $i -lt 4; $i++) { $dG5 = Step-Poll $bG5 $sG5 0; $vG5 += $dG5.verdict }
  Report-Group 'G5' 'resident-only process set (== baseline) + injected input' $vG5 'NOT_CONTROLLED' `
    'ToDesk being resident is a precondition, never evidence: same processes as idle = no session'
  Write-Output ("     observed  : toDeskBaselineMatched={0} sessionProcesses=[{1}] structuralStrong={2}" -f `
    $dG5.evidence.toDeskBaselineMatched, ($dG5.evidence.sessionProcesses -join ','), $dG5.evidence.structuralStrong)
  Check-Bool 'toDeskBaselineMatched' $dG5.evidence.toDeskBaselineMatched $true
  Check-Bool 'structuralStrong'      $dG5.evidence.structuralStrong $false
  Write-Output ""

  # ==========================================================================================
  # G6 / G7   b2 (TODESK_CLIENT window) and b1 (new session process) each work on their own
  # ==========================================================================================
  $bG6 = New-TestBaseline -LastPhysicalMs $stale -Devices @($ST_MOUSE)
  $sG6 = New-TestSample -RawEvents (New-EvList -Path '<NULL>' -Count 6) -InputDuringWindow $true -SysIdle 12 `
         -Devices @($ST_MOUSE) -ProcNames @{ ToDesk = 1 } -WinKeys @('H-SMILE-FRAME|PeerDevice', 'TODESK_CLIENT|ToDesk_Client')
  $vG6 = @()
  for ($i = 0; $i -lt 3; $i++) { $vG6 += (Step-Poll $bG6 $sG6 0).verdict }
  Check-Seq 'G6' 'b2 TODESK_CLIENT window + injected input' $vG6 'b2 is strong structure on its own'

  $bG7 = New-TestBaseline -LastPhysicalMs $stale -Devices @($ST_MOUSE)
  $sG7 = New-TestSample -RawEvents (New-EvList -Path '<NULL>' -Count 6) -InputDuringWindow $true -SysIdle 12 `
         -Devices @($ST_MOUSE) -ProcNames @{ ToDesk = 2 } -WinKeys @('H-SMILE-FRAME|PeerDevice')
  $vG7 = @()
  for ($i = 0; $i -lt 3; $i++) { $vG7 += (Step-Poll $bG7 $sG7 0).verdict }
  Check-Seq 'G7' 'b1 new session process (count above idle baseline) + injected input' $vG7 'b1 is strong structure on its own'
  Write-Output ""

  # ==========================================================================================
  # G8   strong structure (b3) + clock divergence + ZERO events  -> never controlled
  # this is the 09:45:39 shape WITH the peer window that was really on screen that morning
  # ==========================================================================================
  $bG8 = New-TestBaseline -LastPhysicalMs $stale -Devices @($ST_MOUSE)
  $sG8 = New-TestSample -RawEvents @() -InputDuringWindow $true -SysIdle 0 -Devices @($ST_MOUSE) `
         -ProcNames @{ ToDesk = 1 } -WinKeys @('H-SMILE-FRAME|PeerDevice', 'H-SMILE-FRAME|PeerRemote')
  $vG8 = @()
  for ($i = 0; $i -lt 5; $i++) { $vG8 += (Step-Poll $bG8 $sG8 0).verdict }
  Report-Group 'G8' 'strong structure (b3) + clock divergent + ZERO raw events' $vG8 'NOT_CONTROLLED' `
    'no positive non-physical event, no controlled - however well the clocks disagree'
  Write-Output ""

  # ==========================================================================================
  # legacy regressions: warmup, unknown physical clock, self (local identity) peer window
  # ==========================================================================================
  $bL1 = New-TestBaseline -LastPhysicalMs $stale -WarmPolls 0 -Devices @($ST_MOUSE)
  $sL1 = New-TestSample -RawEvents (New-EvList -Path '<NULL>' -Count 10) -InputDuringWindow $true -SysIdle 10 `
         -Devices @($ST_MOUSE) -ProcNames @{ ToDesk = 1 } -WinKeys @('H-SMILE-FRAME|PeerDevice', 'H-SMILE-FRAME|PeerRemote')
  $vL1 = @(); $gL1 = @()
  for ($i = 0; $i -lt $WARMUP_POLLS_DEFAULT; $i++) { $d = Step-Poll $bL1 $sL1 $WARMUP_POLLS_DEFAULT; $vL1 += $d.verdict; $gL1 += ($d.evidence.guards -join '|') }
  Report-Group 'L1' 'warmup polls of a new host process + full evidence' $vL1 'NOT_CONTROLLED' `
    ("the first {0} polls of a new host process may never answer controlled" -f $WARMUP_POLLS_DEFAULT)

  $bL2 = New-TestBaseline -LastPhysicalMs 0 -Devices @($ST_MOUSE)
  $vL2 = @()
  for ($i = 0; $i -lt 4; $i++) { $vL2 += (Step-Poll $bL2 $sL1 0).verdict }
  Report-Group 'L2' 'unknown physical clock (never saw a physical event)' $vL2 'NOT_CONTROLLED' `
    'a machine whose physical clock was never learned can never report controlled - fail safe'

  $bL3 = New-TestBaseline -LastPhysicalMs $stale -Devices @($ST_MOUSE)
  $sL3 = New-TestSample -RawEvents (New-EvList -Path '<NULL>' -Count 6) -InputDuringWindow $true -SysIdle 10 `
         -Devices @($ST_MOUSE) -ProcNames @{ ToDesk = 1 } -WinKeys @('H-SMILE-FRAME|PeerDevice', ('H-SMILE-FRAME|' + $ident[0]))
  $vL3 = @()
  for ($i = 0; $i -lt 3; $i++) { $vL3 += (Step-Poll $bL3 $sL3 0).verdict }
  Report-Group 'L3' 'H-SMILE-FRAME titled with THIS box own name + injection' $vL3 'NOT_CONTROLLED' `
    'a peer-name window (b3) must not fire on a window named after this machine itself'
  $dL3 = Get-Decision -Sample $sL3 -Baseline $bL3 -NoUia
  Check-Bool 'structuralStrong' $dL3.evidence.structuralStrong $false

  Write-Output ("SELFTEST {0}  fails={1}" -f $(if ($script:stFails -eq 0) { 'PASS' } else { 'FAIL' }), $script:stFails)
  if ($script:stFails -gt 0) { exit 1 }
  return
}

# ============================================================================================
# MODE: -ResetSink   (release the resident sink: registration, window, pump thread)
# ============================================================================================
if ($ResetSink) {
  $before = [TdSig]::SinkResident
  [TdSig]::ReleaseSink()
  $after = [TdSig]::SinkResident
  $msg = "{0} RESET-SINK residentBefore={1} residentAfter={2}" -f (Get-Date).ToString('s'), $before, $after
  Write-Log $msg
  Write-Output $msg
  return
}

# ============================================================================================
# MODE: -RawDump <seconds>   (live diagnosis: what the sink really sees, and how it is classified)
# ============================================================================================
if ($RawDump -gt 0) {
  $b = Read-Baseline
  $physSet = @()
  $learned = $false
  if ($b) { $physSet = @($b.physDevices); $learned = ($b.learnSamples -ge $BASELINE_MIN_SAMPLES) }
  $identity = Get-LocalIdentity

  $err = [TdSig]::EnsureSink()
  if ($err) { Write-Output ("rawdump SINK ERROR {0}" -f $err); exit 4 }

  $devs = @([TdSig]::DeviceList())
  Write-Output ("# rawdump  {0}  seconds={1}  baselineLearned={2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $RawDump, $learned)
  Write-Output ("# local identity: {0}" -f (($identity) -join ' , '))
  Write-Output ("# live devices ({0}) - inBaseline says whether an event from it would count as physical:" -f $devs.Count)
  foreach ($d in $devs) { Write-Output ("#   inBaseline={0,-5} {1}" -f ($physSet -contains $d), $d) }
  foreach ($d in $physSet) { if ($devs -notcontains $d) { Write-Output ("#   STALE-IN-BASELINE (not enumerated now): {0}" -f $d) } }
  Write-Output "# ---- events (tick = GetTickCount ms; hDevice 0 = NULL = user-mode injection) ----"

  $sw = [Diagnostics.Stopwatch]::StartNew()
  $n = 0
  while ($sw.Elapsed.TotalSeconds -lt $RawDump) {
    [void][TdSig]::Pump(100)
    foreach ($line in [TdSig]::DrainRawEx()) {
      $p = $line.Split('|', 4)
      if ($p.Count -lt 4) { continue }
      $dev = $p[3]
      $cls = 'unknown'
      if ($dev -eq '<NULL>')            { $cls = 'null' }        # SendInput / UIA
      elseif ($dev -eq '<UNREADABLE>')  { $cls = 'unreadable' }
      elseif ($physSet -contains $dev)  { $cls = 'physical' }
      $n++
      Write-Output ("  tick={0,-10} kind={1} hDevice={2,-12} class={3,-10} path={4}" -f $p[0], $p[1], $p[2], $cls, $dev)
    }
  }
  $dropped = [int][TdSig]::Dropped
  Write-Output ("# rawdump end  events={0}  dropped={1}  elapsedMs={2}" -f $n, $dropped, [int]$sw.ElapsedMilliseconds)
  [TdSig]::ReleaseSink()
  Write-Output ("# sink released: resident={0}" -f [TdSig]::SinkResident)
  return
}

# ============================================================================================
# MODE: -Once  (default behaviour; must emit exactly one JSON line on stdout)
# ============================================================================================
if (-not $Once) {
  [Console]::Error.WriteLine("usage: sessiondetect.ps1 -Once | -Replay <probe.jsonl> | -Reset | -Explain | -SelfTest | -RawDump <seconds> | -ResetSink")
  exit 2
}

$ts = Get-Stamp
try {
  # how long the sink is given to settle this poll; 0 = pick the default for this call (cold vs
  # resident). The observation itself is continuous now, so this is a settle time, not a window.
  $obs = $ObserveMs
  if ($obs -lt 0) { $obs = 0 }
  if ($obs -gt $OBSERVE_MAX_MS) { $obs = $OBSERVE_MAX_MS }

  $warm = $WarmupPolls
  if ($warm -lt 0) { $warm = $WARMUP_POLLS_DEFAULT }

  $b = Read-Baseline
  $freshBaseline = $false
  if (-not $b) { $b = New-Baseline; $freshBaseline = $true }

  # Warmup belongs to the PROCESS, not to the baseline file: the guardian calls this script
  # in-process, so a daemon restart keeps the same learning file but must re-earn its quiet
  # period (this is exactly the case that produced the 00:54:50 false positive: a baseline that
  # already looked "learned" plus a freshly started daemon). The process start time guards
  # against a recycled PID looking like the same host.
  $procStart = 0
  try { $procStart = ([DateTimeOffset](Get-Process -Id $PID).StartTime).ToUnixTimeSeconds() } catch { }
  if ([int]$b.runtime.warmPid -ne $PID -or [long]$b.runtime.warmPidTime -ne $procStart) {
    $b.runtime.warmPid = $PID
    $b.runtime.warmPidTime = $procStart
    $b.runtime.warmPolls = 0
    $b.runtime.strongStreak = 0
  }

  $script:BaselineForUia = $b

  $sample = Get-LiveSample -Observe $obs
  $d = Get-Decision -Sample $sample -Baseline $b -Warmup $warm

  if ($d.verdict -eq 'idle') { Update-BaselineFromIdle $b $sample $d }
  Update-BaselineRuntime $b $sample $d
  $b.runtime.strongStreak = [int]$d.streak
  $b.runtime.warmPolls = [int]$b.runtime.warmPolls + 1

  if ($freshBaseline) { $d.evidence.firstRun = $true }
  Save-Baseline $b

  $out = [ordered]@{
    ts      = $ts
    session = [bool]$d.session
    verdict = [string]$d.verdict
    score   = [int]$d.score
    evidence = $d.evidence
  }
  Write-Log ("{0} once verdict={1} session={2} score={3} elapsedMs={4} sink={5} cold={6} obs={7} todesk={8}/{9} strong={10} hits=[{11}] weak=[{12}] newEp={13} newProc={14} newLight={15} physAge={16} sysIdle={17} raw={18}/{19} null={20} unk={21} sincePrev={22} streak={23}/{24} warmLeft={25} guards=[{26}]" -f `
    (Get-Date).ToString('s'), $d.verdict, $d.session, $d.score, $sample.elapsedMs,
    $d.evidence.sinkMode, $d.evidence.coldStartMs, $obs,
    $d.evidence.toDeskRunning, $d.evidence.toDeskService, $d.evidence.structuralStrong,
    (($d.evidence.structural.hits) -join ','), $d.evidence.structuralWeak,
    $d.evidence.newEndpoints.Count, $d.evidence.newProcs.Count, $d.evidence.newListenPorts.Count,
    $d.evidence.physAgeMs, $d.evidence.sysIdleMs, $d.evidence.rawEvents, $d.evidence.inputSource,
    $d.evidence.rawNullDev, $d.evidence.rawUnknown, $d.evidence.sincePrevCall,
    $d.streak, $CONTROLLED_STREAK_K, $d.evidence.warmupLeft, ($d.evidence.guards -join ','))

  Write-Output ($out | ConvertTo-Json -Compress -Depth 6)
  return
}
catch {
  Write-Log ("{0} once FAILED {1}" -f (Get-Date).ToString('s'), $_.Exception.Message)
  # never break the caller's parser: degrade to "unknown, do not trust" instead of throwing
  $degraded = [ordered]@{
    ts       = $ts
    session  = $true
    verdict  = 'session_unknown'
    score    = $SCORE_UNKNOWN_BASE
    evidence = [ordered]@{ error = $_.Exception.Message; inputSource = 'unknown'; uia = 'skipped'; io = 'disabled' }
  }
  Write-Output ($degraded | ConvertTo-Json -Compress -Depth 6)
  return
}
