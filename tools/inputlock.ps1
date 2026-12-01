<#
.SYNOPSIS
  被远程操控期间禁用本地物理输入设备（键盘 / 鼠标 / 触摸板 / 触摸屏），并保证永远能自动恢复。

.DESCRIPTION
  四个动作：
    -List     枚举设备并给出归类（禁用候选 / 排除+理由 / 未归类），不做任何修改。
    -Apply    按 -List 的结论禁用设备。技术契约：先记账（device-state.json）→ 再禁用 → 立刻回写。
    -Restore  读 device-state.json 逐条 Enable-PnpDevice，逐条回写，全部校验通过后删除状态文件。幂等。
    -Query    只读查询当前锁定态，输出单行 JSON；不写台账、不写日志、不做任何修改。

  owner 语义（-Apply）：owner 是"这次锁定该持续多久"的锚点 —— owner 进程一消失，看门狗立刻 -Restore。
    -OwnerPid <int>  显式指定（上层守护必须传自己的 PID）：台账记录该 PID 与其自身 StartTime。
    未传 -OwnerPid    默认取父进程（CIM ParentProcessId）为 owner；取不到父进程则退化为自身 PID 并 WARN。
    台账字段 ownerSource 标明来源：explicit（显式）/ parent（父进程）/ self（退化到自身）。

  退出码：0 成功；2 参数错误（-Query 另含台账无法解析/为空）；
          3 已存在未恢复的禁用记录（拒绝重复 Apply）；
          4 过滤后候选为空（明确失败，不假成功）；5 部分失败。
          -Query 专用：0 locked=true；1 locked=false；2 参数/读取错误。

.NOTES
  两层封锁机制（本机实测结论，2026-11-29）：
    键盘   → 用户态低级键盘钩子（WH_KEYBOARD_LL）：吞非注入事件、放行注入事件。
             键盘设备树在本机无法用 PnP 禁用（OS 返回 0xE0000231 "Cannot disable critical system device"），
             详见下方"键盘封锁层"注释与 -List 输出。
    指针/触摸 → PnP 设备禁用（CmDisable/SetupDi 可用，DevNode 进入 Error/Problem 22）。
  不碰注册表、不装驱动、不改 ToDesk、不动计划任务。
#>
[CmdletBinding(DefaultParameterSetName = 'List')]
param(
    [Parameter(ParameterSetName = 'List')]   [switch]$List,
    # 只读：把"候选禁用集合"以单行 JSON 输出，供守护进程钉住期望台数（不写台账、不写日志、不动设备）
    [Parameter(ParameterSetName = 'List')]   [switch]$ListJson,
    [Parameter(ParameterSetName = 'Apply')]  [switch]$Apply,
    [Parameter(ParameterSetName = 'Restore')][switch]$Restore,
    [Parameter(ParameterSetName = 'Query')]  [switch]$Query,

    # 本次锁定的 owner 进程：看门狗监视它，它一消失就自动恢复。
    # 0 = 未传（默认取父进程）；显式传入时必须是活着的进程。
    [Parameter(ParameterSetName = 'Apply')]  [int]$OwnerPid = 0,

    # 只对指定 InstanceId 生效（必须是归类为"禁用"的候选），用于最小面自测
    [Parameter(ParameterSetName = 'Apply')]  [string[]]$Only = @(),
    # 0 = 全部候选；>0 = 只禁用前 N 个（安全自测硬上限 1）
    [Parameter(ParameterSetName = 'Apply')]  [int]$MaxDevices = 0,
    # 不自动拉起看门狗（自测时用，避免残留进程）
    [Parameter(ParameterSetName = 'Apply')]  [switch]$NoWatchdog,
    # 看门狗最长守候秒数（超过即 Restore 并退出）
    [Parameter(ParameterSetName = 'Apply')]  [int]$WatchdogTimeoutSec = 1800,
    # 恢复后单设备状态校验的轮询上限（秒）
    [Parameter(ParameterSetName = 'Restore')][int]$VerifyTimeoutSec = 20,

    # ---- 内部模式：键盘封锁层常驻体。由 -Apply 拉起，不要手动调用。
    # 键盘不能用 PnP 禁用（本机 OS 一律拒绝，见文件头 .NOTES），只能靠用户态低级键盘钩子。
    [Parameter(ParameterSetName = 'Hook')]   [switch]$HookBlock,
    [Parameter(ParameterSetName = 'Hook')]   [string]$HookReady = '',
    [Parameter(ParameterSetName = 'Hook')]   [string]$HookStop  = '',
    [Parameter(ParameterSetName = 'Hook')]   [string]$HookBeat  = '',
    [Parameter(ParameterSetName = 'Hook')]   [string]$HookState = '',
    # 仅机制自测：放行策略反转为"全部吞掉"，用来证明 return 1 真的能阻断投递到应用
    [Parameter(ParameterSetName = 'Hook')]   [switch]$HookSwallowAll
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

$ScriptDir      = Split-Path -Parent $MyInvocation.MyCommand.Path
$StatePath      = Join-Path $ScriptDir 'device-state.json'
$LogPath        = Join-Path $ScriptDir 'inputlock.log'
$WatchdogScript = Join-Path $ScriptDir 'watchdog.ps1'

# -ListJson 是严格只读的：整条日志通道静音（连"==== List ===="这种横幅也不许落盘）
$script:LogSilent = $false

# ---------------------------------------------------------------- 日志
function Write-Log {
    param([string]$Message, [string]$Level = 'INFO', [switch]$Echo)
    $line = '[{0}] [{1}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if (-not $script:LogSilent) { try { Add-Content -Path $LogPath -Value $line -Encoding utf8 } catch { } }
    if ($Echo) { Write-Host $line }
}

# ---------------------------------------------------------------- 设备归类
# 归类优先级 = 从"绝对排除"到"绝对禁用"，先命中先定案。
function Get-DeviceInventory {
    $all = @(Get-PnpDevice -ErrorAction SilentlyContinue)
    $rows = New-Object System.Collections.Generic.List[object]
    $skipped = 0

    foreach ($d in $all) {
        $cls = [string]$d.Class
        $st  = [string]$d.Status
        $fn  = [string]$d.FriendlyName
        $iid = [string]$d.InstanceId
        $svc = [string]$d.Service
        $hay = "$fn|$iid|$svc"

        $isRelevant = ($cls -in @('Keyboard', 'Mouse', 'HIDClass')) -or
                      ($hay -match '(?i)todesk') -or
                      ($iid -match '(?i)CONVERTEDDEVICE|BUTTONCONVERTER|ACPI0011|INT33D3|PNP0C0[CE]|FIXEDBUTTON')
        if (-not $isRelevant) { $skipped++; continue }

        $cat = ''; $why = ''; $pri = 99

        if ($hay -match '(?i)todesk') {
            $cat = 'Exclude'; $why = 'ToDesk 自身设备/服务：远程输入由 ToDesk 自己的内核组件注入，禁用它对本地安全无帮助，还会破坏远程控制'
        }
        elseif ($iid -match '(?i)CONVERTEDDEVICE|BUTTONCONVERTER|ACPI0011|INT33D3|PNP0C0[CE]|FIXEDBUTTON') {
            $cat = 'Exclude'; $why = '按钮转换器/电源键/指示灯类：禁用它会让电源键或功能按键失效（关机/睡眠都按不了）'
        }
        elseif ($st -ne 'OK') {
            $cat = 'Exclude'; $why = "未接入或状态异常(Status=$st)：当前不产生本地输入，禁用只会留下'将来插上就被永久禁用'的隐患"
        }
        elseif ($cls -eq 'Mouse') {
            $cat = 'Disable'; $why = '物理鼠标/触摸板指针集合（mouhid 直接注入指针）；本模块先锁键盘再锁指针，指针类可被 PnP 正常禁用'
            $pri = 1
        }
        elseif ($cls -eq 'HIDClass' -and $svc -in @('mouhid', 'AsusPTPDrv')) {
            $cat = 'Disable'; $why = "HID 触摸板功能集合（Service=$svc）"; $pri = 1
        }
        elseif ($cls -eq 'HIDClass' -and $fn -match '(?i)触摸|touch|手写笔|数字转换器|digitizer') {
            $cat = 'Disable'; $why = '触摸/手写输入集合（触摸屏/触摸板），物理触摸输入'; $pri = 2
        }
        elseif ($cls -eq 'Keyboard' -and $svc -in @('kbdhid', 'i8042prt')) {
            $cat = 'Disable'; $why = "物理键盘（Service=$svc 直接注入按键）；PnP 禁用被 OS 拒绝(0xE0000231)，改由 LL 键盘钩子封锁"; $pri = 3
        }
        elseif ($cls -eq 'HIDClass' -and $svc -eq 'kbdhid') {
            $cat = 'Disable'; $why = 'HID 键盘集合（kbdhid 直接注入按键）'; $pri = 3
        }
        elseif ($cls -eq 'HIDClass' -and $svc -eq 'MTConfig') {
            $cat = 'Exclude'; $why = '触摸板配置子设备（MTConfig）：不直接产生输入，禁用会拖坏触摸板精确设置'
        }
        elseif ($cls -eq 'HIDClass' -and ($svc -in @('hidi2c', 'HidUsb', 'mshidkmdf', 'mshidumdf', 'buttonconverter') -or $iid -match '(?i)^(USB|ACPI|BTHLE)\\')) {
            $cat = 'Exclude'; $why = 'HID 总线/复合父设备：禁用它会把键盘和触摸板一起带走，波及面过大（本模块改由子集合单独禁用）'
        }
        elseif ($cls -in @('Keyboard', 'Mouse', 'HIDClass')) {
            $cat = 'Unknown'; $why = '用途不明（HID 供应商定义/系统控制/用户控制集合）：无法确认是否承载输入，按保守原则不禁用'
        }
        else {
            $cat = 'Exclude'; $why = '非键盘/鼠标/触摸板类设备'
        }

        # 封锁层：键盘类在本机无法被 PnP 禁用（OS 拒绝，见文件头），只能用用户态低级键盘钩子
        $mech = $null; $layer = $null
        if ($cat -eq 'Disable') {
            if ($cls -eq 'Keyboard') {
                $mech = 'hook'
                $layer = '用户态LL键盘钩子：吞非注入事件，放行注入'
            }
            else {
                $mech = 'pnp'
                $layer = 'PnP 设备禁用（DevNode → Error/Problem22）'
            }
        }

        $rows.Add([pscustomobject]@{
            FriendlyName = $fn
            Class        = $cls
            Status       = $st
            InstanceId   = $iid
            Service      = $svc
            Category     = $cat
            Reason       = $why
            Priority     = $pri
            Mechanism    = $mech
            Layer        = $layer
        })
    }

    return [pscustomobject]@{ Rows = $rows; Total = $all.Count; Skipped = $skipped }
}

function Show-Inventory {
    param($Inv)

    $cands = @($Inv.Rows | Where-Object Category -eq 'Disable' | Sort-Object Priority, FriendlyName)
    $excl  = @($Inv.Rows | Where-Object Category -eq 'Exclude' | Sort-Object Reason, FriendlyName)
    $unk   = @($Inv.Rows | Where-Object Category -eq 'Unknown' | Sort-Object FriendlyName)

    Write-Host ''
    Write-Host ('=' * 118)
    Write-Host ("[表 1] 候选禁用设备（物理键盘 / 鼠标 / 触摸板 / 触摸屏）  共 {0} 个" -f $cands.Count)
    Write-Host ('=' * 118)
    if ($cands.Count -eq 0) {
        Write-Host '  (无)'
    }
    else {
        $cands | Select-Object @{n = '归类'; e = { '禁用' } }, @{n = 'FriendlyName'; e = { $_.FriendlyName } },
            Class, Status, @{n = '封锁层'; e = { $_.Layer } }, InstanceId, Reason |
            Format-Table -AutoSize -Wrap | Out-String -Width 340 | Write-Host

        $kb = @($cands | Where-Object Mechanism -eq 'hook')
        $pt = @($cands | Where-Object Mechanism -eq 'pnp')
        Write-Host ''
        Write-Host ("  封锁层汇总：键盘 {0} 个 → 用户态LL键盘钩子；指针/触摸 {1} 个 → PnP 设备禁用" -f $kb.Count, $pt.Count)
        if ($kb.Count -gt 0) {
            Write-Host '  键盘为何不用 PnP：本机 OS 对整条键盘设备树（键盘节点 / 其 HIDClass 父设备 / USB 复合根）一律拒绝禁用 ——'
            Write-Host '    Disable-PnpDevice → CIM 0x8004100C "不支持"；pnputil → "Cannot disable critical system device" (0xE0000231)；'
            Write-Host '    CM_Disable_DevNode → CONFIGRET 40；Stop-Service i8042prt → sc 1052 不允许停止。'
            Write-Host '  钩子语义：吞掉非注入事件（物理按键）、放行注入事件（SendInput / 远程工具 Win32 注入 / 任何内核态注入）。'
        }
    }

    Write-Host ('=' * 118)
    Write-Host ("[表 2] 排除设备（含排除理由）  共 {0} 个" -f $excl.Count)
    Write-Host ('=' * 118)
    if ($excl.Count -eq 0) {
        Write-Host '  (无)'
    }
    else {
        $excl | Select-Object @{n = '归类'; e = { '排除' } }, @{n = 'FriendlyName'; e = { $_.FriendlyName } },
            Class, Status, InstanceId, Reason |
            Format-Table -AutoSize -Wrap | Out-String -Width 300 | Write-Host
    }

    Write-Host ('=' * 118)
    Write-Host ("[表 3] 未归类（判断不准 → 保守不禁用）  共 {0} 个" -f $unk.Count)
    Write-Host ('=' * 118)
    if ($unk.Count -eq 0) {
        Write-Host '  (无)'
    }
    else {
        $unk | Select-Object @{n = '归类'; e = { '未归类' } }, @{n = 'FriendlyName'; e = { $_.FriendlyName } },
            Class, Status, InstanceId, Reason |
            Format-Table -AutoSize -Wrap | Out-String -Width 300 | Write-Host
    }

    Write-Host ('-' * 118)
    Write-Host ("清点：系统 PnP 设备共 {0} 个；与输入/ToDesk/按钮相关的 {1} 个已上表；其余 {2} 个非键鼠类设备忽略。" -f `
            $Inv.Total, $Inv.Rows.Count, $Inv.Skipped)
    Write-Host ("判据摘要：禁用={0} 排除={1} 未归类={2}" -f $cands.Count, $excl.Count, $unk.Count)

    # ---- ToDesk 侧现状（只读；本模块一律不碰）
    Write-Host ('=' * 118)
    Write-Host '[补充] ToDesk 侧组件现状（只读列出；本模块不禁用其设备、不改其服务/安装目录/配置）'
    Write-Host ('=' * 118)
    $svcs = @(Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '(?i)todesk|vhid' -or $_.DisplayName -match '(?i)todesk' })
    if ($svcs.Count -eq 0) { Write-Host '  (未发现 ToDesk 服务)' }
    else { $svcs | Select-Object Status, StartType, Name, DisplayName | Format-Table -AutoSize | Out-String -Width 200 | Write-Host }
    $proc = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '(?i)todesk|zagent' })
    Write-Host ("  ToDesk 进程：{0}" -f $(if ($proc.Count -eq 0) { '(无)' } else { ($proc | ForEach-Object { "$($_.ProcessName)#$($_.Id)" }) -join ', ' }))
    $tdDev = @($Inv.Rows | Where-Object { $_.Reason -like 'ToDesk*' })
    Write-Host ("  ToDesk PnP 设备：{0} 个（已列入表 2 排除：{1}）" -f $tdDev.Count, $(if ($tdDev.Count -eq 0) { '无' } else { ($tdDev | ForEach-Object { $_.FriendlyName }) -join ', ' }))
    Write-Host '  远程输入路径：ToDesk 走自身内核组件（drivers\vHIDEx\ToDeskVhidEnhance.sys 过滤器）注入，不吃本地物理设备 → 禁用本地键鼠不影响远程操作。'
}

# ---------------------------------------------------------------- -ListJson（只读）
# 目的：让守护进程在 -Start 时"钉住"期望台数。此前守护把期望台数取成台账条目数，
#       一旦某次枚举漏掉一台（例如新插键盘 / 设备状态瞬时异常被归入 Exclude），
#       台账条目数跟着变小 -> 5/5 也判"完整" = 静默假防护。
# 输出契约：单行 JSON（-Compress），含 candidateCount 与 candidates[]；
#           mechanism ∈ PnP | KeyboardHook（= -List 表 1 的"封锁层"口径）。
# 只读保证：不写 device-state.json、不写 inputlock.log（$script:LogSilent）、不动任何设备。
function Invoke-ListJsonCore {
    $inv = Get-DeviceInventory
    # 排序键固定为 Priority+InstanceId：同一台机器上多次调用必须得到同一顺序（哈希才稳定）
    $cands = @($inv.Rows | Where-Object Category -eq 'Disable' | Sort-Object Priority, InstanceId)

    $rows = @()
    foreach ($c in $cands) {
        $rows += [ordered]@{
            instanceId   = [string]$c.InstanceId
            class        = [string]$c.Class
            friendlyName = [string]$c.FriendlyName
            mechanism    = $(if ($c.Mechanism -eq 'hook') { 'KeyboardHook' } else { 'PnP' })
            service      = [string]$c.Service
        }
    }
    $pnp = @($rows | Where-Object { $_.mechanism -eq 'PnP' }).Count
    $kbd = @($rows | Where-Object { $_.mechanism -eq 'KeyboardHook' }).Count

    $res = [ordered]@{
        candidateCount   = $rows.Count
        candidates       = $rows
        mechanismSummary = [ordered]@{ PnP = $pnp; KeyboardHook = $kbd }
        totalPnpDevices  = [int]$inv.Total
        excludedCount    = @($inv.Rows | Where-Object Category -eq 'Exclude').Count
        unknownCount     = @($inv.Rows | Where-Object Category -eq 'Unknown').Count
        listAt           = (Get-Date).ToString('o')
        stateFile        = $StatePath
        stateExists      = (Test-Path -LiteralPath $StatePath)
    }
    # 返回对象而不是直接 Write-Output：调用处 `$r = Invoke-ListJsonCore` 会把管道输出一并吞进变量
    # （-Query 同样用 .Json + 调用处 Write-Output 的形态）
    return [pscustomobject]@{ Json = ($res | ConvertTo-Json -Depth 8 -Compress); Rc = 0 }
}

# ---------------------------------------------------------------- 键盘封锁层
# 为什么不走 PnP 禁用（本机实测，2026-11-29）：
#   两把物理键盘（ACPI\PNP0303 = i8042prt、HID\VID_1234&PID_5678&MI_02 = kbdhid）
#   以及它们的 HIDClass 父设备与 USB 复合根，禁用一律被 OS 拒绝：
#     Disable-PnpDevice / Win32_PnPEntity.Disable() → CIM 0x8004100C (WBEM_E_NOT_SUPPORTED, "不支持")
#     pnputil /disable-device                      → "Cannot disable critical system device" (0xE0000231)
#     cfgmgr32 CM_Disable_DevNode                  → CONFIGRET 40 (0x28)
#     setupapi DIF_PROPERTYCHANGE/DICS_DISABLE     → Win32 0xE0000231（GLOBAL 与 CONFIGSPECIFIC 都拒）
#     Stop-Service i8042prt                        → sc: 1052 "The requested control is not valid for this service"
#   阳性对照：同机 HID\VID_1234&PID_5678&MI_04（HIDClass，下方无 Keyboard 子设备）用同一套代码
#   DICS_DISABLE 一次成功（Problem=22 = CM_PROB_DISABLED）→ 证明拒绝是 OS 对键盘设备树的保护策略，不是代码问题。
#
# 所以键盘改由用户态低级键盘钩子（WH_KEYBOARD_LL）拦截：
#   * 非注入事件（真实物理按键）→ return 1，吞掉，应用层收不到；
#   * 注入事件（LLKHF_INJECTED / LLKHF_LOWER_IL_INJECTED）→ CallNextHookEx 放行。
# 后者正是 SendInput / keybd_event 的标记，也是 ToDesk 等远程工具走 Win32 注入时的标记，
# 因此"本地键盘失效、远程注入照常"可以同时成立。内核态注入压根不经过钩子，同样不受影响。
# 失败方向是安全的：钩子进程一死，钩子即刻消失，键盘立刻恢复（不像设备禁用会卡在禁用态）。

$HookGuardSource = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;

public static class KbdGuard
{
    const int WH_KEYBOARD_LL = 13;
    const uint LLKHF_INJECTED = 0x10;
    const uint LLKHF_LOWER_IL_INJECTED = 0x02;

    [StructLayout(LayoutKind.Sequential)]
    public struct KBDLLHOOKSTRUCT { public uint vkCode; public uint scanCode; public uint flags; public uint time; public IntPtr dwExtraInfo; }

    [StructLayout(LayoutKind.Sequential)]
    struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam; public IntPtr lParam; public uint time; public int ptX; public int ptY; }

    delegate IntPtr HookProc(int nCode, IntPtr wParam, IntPtr lParam);
    static HookProc _proc;
    static IntPtr _hook = IntPtr.Zero;
    static volatile int _swallowAll = 0;
    static long _seen, _swallowed, _passed;

    [DllImport("user32.dll", SetLastError = true)]
    static extern IntPtr SetWindowsHookEx(int idHook, HookProc lpfn, IntPtr hMod, uint dwThreadId);
    [DllImport("user32.dll", SetLastError = true)]
    static extern bool UnhookWindowsHookEx(IntPtr hhk);
    [DllImport("user32.dll")]
    static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")]
    static extern int GetMessage(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax);
    [DllImport("user32.dll")]
    static extern bool TranslateMessage(ref MSG lpMsg);
    [DllImport("user32.dll")]
    static extern IntPtr DispatchMessage(ref MSG lpMsg);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr GetModuleHandle(string lpModuleName);
    [DllImport("kernel32.dll")]
    static extern uint GetCurrentThreadId();

    static IntPtr Handler(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode < 0) return CallNextHookEx(_hook, nCode, wParam, lParam);
        Interlocked.Increment(ref _seen);
        KBDLLHOOKSTRUCT info = (KBDLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(KBDLLHOOKSTRUCT));
        bool injected = (info.flags & (LLKHF_INJECTED | LLKHF_LOWER_IL_INJECTED)) != 0;
        bool swallow = (_swallowAll != 0) || !injected;
        if (swallow) { Interlocked.Increment(ref _swallowed); return (IntPtr)1; }
        Interlocked.Increment(ref _passed);
        return CallNextHookEx(_hook, nCode, wParam, lParam);
    }

    public static string Install(int swallowAll)
    {
        _swallowAll = swallowAll;
        _proc = new HookProc(Handler);
        _hook = SetWindowsHookEx(WH_KEYBOARD_LL, _proc, GetModuleHandle(null), 0);
        if (_hook == IntPtr.Zero) return "FAIL err=" + Marshal.GetLastWin32Error();
        return "OK hHook=0x" + _hook.ToInt64().ToString("X") + " threadId=" + GetCurrentThreadId();
    }

    public static void Uninstall()
    {
        if (_hook != IntPtr.Zero) { UnhookWindowsHookEx(_hook); _hook = IntPtr.Zero; }
    }

    // 独立线程安装钩子并跑消息泵（钩子回调必须在装钩子的那个线程上泵）；主线程做握手、心跳、退出判定。
    public static int Run(string readyFile, string stopFile, string beatFile, string stateFile, int swallowAll)
    {
        string installResult = "NOT-STARTED";
        var ready = new ManualResetEventSlim(false);

        var t = new Thread(delegate()
        {
            installResult = Install(swallowAll);
            ready.Set();
            if (_hook == IntPtr.Zero) return;
            MSG msg;
            while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0)
            {
                TranslateMessage(ref msg);
                DispatchMessage(ref msg);
            }
        });
        t.IsBackground = true;
        t.Start();
        ready.Wait(8000);

        int pid = System.Diagnostics.Process.GetCurrentProcess().Id;
        try {
            File.WriteAllText(readyFile, "{\"pid\":" + pid + ",\"install\":\"" + installResult + "\",\"swallowAll\":" + swallowAll + "}");
        } catch { }
        if (_hook == IntPtr.Zero) return 5;

        while (true)
        {
            if (!string.IsNullOrEmpty(stopFile) && File.Exists(stopFile)) break;
            // 台账消失 = 已被 -Restore 清理 → 自杀，杜绝孤儿钩子把键盘永久锁死
            if (!string.IsNullOrEmpty(stateFile) && !File.Exists(stateFile)) break;
            try {
                File.WriteAllText(beatFile,
                    "{\"pid\":" + pid +
                    ",\"seen\":" + Interlocked.Read(ref _seen) +
                    ",\"swallowed\":" + Interlocked.Read(ref _swallowed) +
                    ",\"passed\":" + Interlocked.Read(ref _passed) +
                    ",\"swallowAll\":" + (_swallowAll != 0 ? 1 : 0) + "}");
            } catch { }
            Thread.Sleep(400);
        }
        Uninstall();
        return 0;
    }
}
'@

function Ensure-KbdGuard {
    if ('KbdGuard' -as [type]) { return }
    Add-Type -TypeDefinition $HookGuardSource -Language CSharp -ErrorAction Stop
}

# PID + 启动时间双重校验，防 PID 复用误杀
function Test-HookPid {
    param([int]$Id, $StartTime)
    if ($Id -le 0) { return $false }
    $p = Get-Process -Id $Id -ErrorAction SilentlyContinue
    if ($null -eq $p) { return $false }
    if ($null -ne $StartTime -and ([string]$StartTime).Trim() -ne '') {
        try {
            $rec = [datetime]::Parse([string]$StartTime)
            if ([math]::Abs(($p.StartTime - $rec).TotalSeconds) -gt 2) { return $false }
        } catch { }
    }
    return $true
}

function Get-HookBeat {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json) } catch { return $null }
}

# 拉起钩子常驻体：唯一成功的判据是它自己写出 ready 文件且安装成功
function Start-KbdHook {
    param([int]$WaitReadyMs = 12000, [switch]$SwallowAll)

    Ensure-KbdGuard
    $dir = Join-Path $env:TEMP ('inputlock-hook-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $ready = Join-Path $dir 'ready.json'
    $stop  = Join-Path $dir 'stop.flag'
    $beat  = Join-Path $dir 'beat.json'

    $res = [pscustomobject]@{
        Ok = $false; Pid = 0; StartTime = $null; Hook = $null; Install = $null
        Dir = $dir; ReadyFile = $ready; StopFile = $stop; BeatFile = $beat
        Policy = $(if ($SwallowAll) { 'swallow-all' } else { 'pass-injected' })
        Error = $null
    }

    try {
        $pwshPath = (Get-Process -Id $PID).Path
        $selfScript = Join-Path $ScriptDir 'inputlock.ps1'
        $argList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$selfScript`"",
            '-HookBlock', '-HookReady', "`"$ready`"", '-HookStop', "`"$stop`"", '-HookBeat', "`"$beat`"",
            '-HookState', "`"$StatePath`"")
        if ($SwallowAll) { $argList += '-HookSwallowAll' }
        $p = Start-Process -FilePath $pwshPath -ArgumentList $argList -PassThru -WindowStyle Hidden
        $res.Pid = $p.Id
        try { $res.StartTime = $p.StartTime.ToString('o') } catch { }

        $deadline = (Get-Date).AddMilliseconds($WaitReadyMs)
        do {
            Start-Sleep -Milliseconds 150
            if (Test-Path -LiteralPath $ready) { break }
            if ($p.HasExited) { break }
        } while ((Get-Date) -lt $deadline)

        if (Test-Path -LiteralPath $ready) {
            try {
                $r = Get-Content -LiteralPath $ready -Raw -Encoding utf8 | ConvertFrom-Json
                $res.Install = [string]$r.install
                $res.Ok = ([string]$r.install) -like 'OK*'
            } catch { $res.Error = "ready 文件无法解析：$($_.Exception.Message)" }
        }
        elseif ($p.HasExited) { $res.Error = "钩子进程提前退出（exit=$($p.ExitCode)）" }
        else { $res.Error = "等待 ready 超时（${WaitReadyMs}ms）" }
    }
    catch { $res.Error = $_.Exception.Message }

    if (-not $res.Ok) { $null = Stop-KbdHook -Hook $res }
    return $res
}

# 撤钩子：先给优雅退出旗标，超时再强杀，最后按 PID+启动时间确认进程已消失
function Stop-KbdHook {
    param($Hook)
    if ($null -eq $Hook) { return [pscustomobject]@{ Ok = $true; Killed = $false; Note = '无钩子记录' } }

    $pidVal = 0
    if ($null -ne $Hook.PSObject.Properties['pid'] -and $null -ne $Hook.pid) { $pidVal = [int]$Hook.pid }
    $startT = $null
    if ($null -ne $Hook.PSObject.Properties['startTime']) { $startT = $Hook.startTime }
    $stopF = $null
    if ($null -ne $Hook.PSObject.Properties['stopFile']) { $stopF = [string]$Hook.stopFile }
    $dirF = $null
    if ($null -ne $Hook.PSObject.Properties['dir']) { $dirF = [string]$Hook.dir }

    $killed = $false
    if ($pidVal -gt 0 -and (Test-HookPid -Id $pidVal -StartTime $startT)) {
        if ($stopF) { try { New-Item -ItemType File -Path $stopF -Force | Out-Null } catch { } }
        $deadline = (Get-Date).AddSeconds(4)
        do {
            if (-not (Test-HookPid -Id $pidVal -StartTime $startT)) { break }
            Start-Sleep -Milliseconds 200
        } while ((Get-Date) -lt $deadline)

        if (Test-HookPid -Id $pidVal -StartTime $startT) {
            try { Stop-Process -Id $pidVal -Force -ErrorAction Stop; $killed = $true } catch { }
            $deadline = (Get-Date).AddSeconds(4)
            do {
                if (-not (Test-HookPid -Id $pidVal -StartTime $startT)) { break }
                Start-Sleep -Milliseconds 200
            } while ((Get-Date) -lt $deadline)
        }
    }

    $gone = -not (Test-HookPid -Id $pidVal -StartTime $startT)
    if ($dirF -and (Test-Path -LiteralPath $dirF)) {
        try { Remove-Item -LiteralPath $dirF -Recurse -Force } catch { }
    }
    return [pscustomobject]@{ Ok = $gone; Killed = $killed; Pid = $pidVal; Note = $(if ($gone) { '钩子进程已退出' } else { '钩子进程仍存活' }) }
}

function Invoke-HookBlockCore {
    Ensure-KbdGuard
    if ([string]::IsNullOrWhiteSpace($HookReady)) { Write-Host '[Hook] 参数错误：缺少 -HookReady'; return 2 }
    $sw = 0
    if ($HookSwallowAll) { $sw = 1 }
    return [KbdGuard]::Run($HookReady, $HookStop, $HookBeat, $HookState, $sw)
}

# ---------------------------------------------------------------- 状态文件
function Read-State {
    $p = Read-StateEx
    return $p.State
}

function Read-StateEx {
    if (-not (Test-Path -LiteralPath $StatePath)) { return [pscustomobject]@{ Status = 'missing'; State = $null } }
    # 并发恢复下台账可能在 Test-Path 与读取之间被另一进程删掉：一律按 missing 处理，不能让它变成异常/损坏
    try { $raw = Get-Content -LiteralPath $StatePath -Raw -Encoding utf8 }
    catch { return [pscustomobject]@{ Status = 'missing'; State = $null } }
    if ([string]::IsNullOrWhiteSpace($raw)) { return [pscustomobject]@{ Status = 'empty'; State = $null } }
    try { return [pscustomobject]@{ Status = 'ok'; State = ($raw | ConvertFrom-Json) } }
    catch {
        if (-not (Test-Path -LiteralPath $StatePath)) { return [pscustomobject]@{ Status = 'missing'; State = $null } }
        return [pscustomobject]@{ Status = 'corrupt'; State = $null }
    }
}

function Save-State {
    param($State)
    # 必须用 Add-Member -Force：从 JSON 反序列化出来的对象可能没有 updatedAt 属性
    $State | Add-Member -NotePropertyName updatedAt -NotePropertyValue ((Get-Date).ToString('o')) -Force
    $State | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $StatePath -Encoding utf8
}

# 恢复链路里"回写失败"绝不能中断恢复本身：记账失败只降级为告警（下一次 -Restore 仍会重试同一设备）
function Save-StateSoft {
    param($State)
    try { Save-State -State $State }
    catch { Write-Log ("状态回写失败（已忽略，继续恢复）：{0}" -f $_.Exception.Message) 'ERROR' }
}

# 恢复期间专用回写：只在台账仍存在时写，绝不在并发删台之后把它"复活"（否则会留下无主台账）
# 返回 $false 表示台账已消失 —— 调用方据此认定"已被其它恢复者处理"
function Save-RestoreState {
    param($State)
    if (-not (Test-Path -LiteralPath $StatePath)) { return $false }
    try { Save-State -State $State } catch { }
    return $true
}

function Get-PendingEntries {
    param($State)
    if ($null -eq $State -or $null -eq $State.devices) { return @() }
    return @($State.devices | Where-Object { -not $_.Restored })
}

function Get-DeviceStatus {
    param([string]$InstanceId)
    $d = Get-PnpDevice -InstanceId $InstanceId -ErrorAction SilentlyContinue
    if ($null -eq $d) { return 'NotFound' }
    return [string]($d | Select-Object -First 1).Status
}

function Wait-DeviceStatus {
    param([string]$InstanceId, [string]$Want, [int]$TimeoutSec = 20)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    do {
        $s = Get-DeviceStatus -InstanceId $InstanceId
        if ($s -eq $Want) { return $s }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    return (Get-DeviceStatus -InstanceId $InstanceId)
}

# ---------------------------------------------------------------- owner 解析
# 取一个进程的"身份快照"：PID + StartTime（用于防 PID 复用）。任何一步失败都不抛异常。
function Get-ProcSnapshot {
    param([int]$Id)
    $p = $null
    try { $p = Get-Process -Id $Id -ErrorAction Stop } catch {
        return [pscustomobject]@{ Found = $false; Id = $Id; ProcessName = $null; StartTime = $null; Error = $_.Exception.Message }
    }
    $st = $null; $err = $null
    try { $st = $p.StartTime.ToString('o') } catch { $err = $_.Exception.Message }
    return [pscustomobject]@{ Found = $true; Id = $Id; ProcessName = $p.ProcessName; StartTime = $st; Error = $err }
}

# owner 解析优先级：显式 -OwnerPid → 父进程 → 自身（退化，必须 WARN）
function Resolve-OwnerIdentity {
    param([int]$ExplicitPid = 0)

    if ($ExplicitPid -gt 0) {
        $snap = Get-ProcSnapshot -Id $ExplicitPid
        if (-not $snap.Found) {
            return [pscustomobject]@{
                Pid = $ExplicitPid; ProcessName = $null; StartTime = $null; Source = 'explicit'; Ok = $false
                Note = ("-OwnerPid {0} 对应的进程不存在或不可读：{1}" -f $ExplicitPid, $snap.Error)
            }
        }
        $note = $null
        if ($snap.Error) { $note = "StartTime 读取失败（$($snap.Error)），防 PID 复用校验退化为仅看存在性" }
        return [pscustomobject]@{ Pid = $ExplicitPid; ProcessName = $snap.ProcessName; StartTime = $snap.StartTime; Source = 'explicit'; Ok = $true; Note = $note }
    }

    $parentPid = 0; $perr = $null
    try {
        $pi = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction Stop
        if ($null -ne $pi) { $parentPid = [int]$pi.ParentProcessId }
    }
    catch { $perr = "CIM 查询父进程失败：$($_.Exception.Message)" }

    if ($parentPid -gt 0 -and $parentPid -ne $PID -and $parentPid -ne 4) {
        $snap = Get-ProcSnapshot -Id $parentPid
        if ($snap.Found) {
            $note = $null
            if ($snap.Error) { $note = "StartTime 读取失败（$($snap.Error)），防 PID 复用校验退化为仅看存在性" }
            return [pscustomobject]@{ Pid = $parentPid; ProcessName = $snap.ProcessName; StartTime = $snap.StartTime; Source = 'parent'; Ok = $true; Note = $note }
        }
        $perr = "父进程 PID=$parentPid 已退出或不可读（$($snap.Error)）"
    }
    elseif ($null -eq $perr) {
        $perr = "无法取得有效父进程（ParentProcessId=$parentPid）"
    }

    $self = Get-ProcSnapshot -Id $PID
    return [pscustomobject]@{
        Pid = $PID; ProcessName = $self.ProcessName; StartTime = $self.StartTime; Source = 'self'; Ok = $true
        Note = ("退化为本进程自身：{0}" -f $perr)
    }
}

# owner 是否仍活着（含防 PID 复用：启动时间差 > 2s 视为已被别的进程复用）
function Test-OwnerAliveCore {
    param([int]$OwnerId, $OwnerStartTime)
    if ($OwnerId -le 0) { return $false }
    $p = Get-Process -Id $OwnerId -ErrorAction SilentlyContinue
    if ($null -eq $p) { return $false }
    if ($null -eq $OwnerStartTime -or ([string]$OwnerStartTime).Trim() -eq '') { return $true }
    $recorded = $null
    if ($OwnerStartTime -is [datetime]) { $recorded = $OwnerStartTime }
    else { try { $recorded = [datetime]::Parse([string]$OwnerStartTime) } catch { $recorded = $null } }
    if ($null -eq $recorded) { return $true }
    try { if ([math]::Abs(($p.StartTime - $recorded).TotalSeconds) -gt 2) { return $false } } catch { }
    return $true
}

# ---------------------------------------------------------------- Query（只读）
# 输出单行 JSON；绝不写台账、不写日志、不做任何修改。
# 返回 @{Json=<单行 JSON 字符串>; Rc=0 locked / 1 未锁定 / 2 读取错误}（不向管道输出结果码，避免与 JSON 混流）
function Invoke-QueryCore {
    $res = [ordered]@{
        locked       = $false
        count        = 0
        ownerPid     = $null
        ownerSource  = $null
        ownerProcess = $null
        ownerAlive   = $false
        keyboardLocked = $false
        hook         = $null
        devices      = @()
        stateFile    = $StatePath
        stateExists  = $false
        queryAt      = (Get-Date).ToString('o')
        error        = $null
    }

    $probe = $null
    try { $probe = Read-StateEx } catch {
        $res.error = "读取台账失败：$($_.Exception.Message)"
        return [pscustomobject]@{ Json = ($res | ConvertTo-Json -Depth 6 -Compress); Rc = 2 }
    }

    switch ($probe.Status) {
        'missing' { return [pscustomobject]@{ Json = ($res | ConvertTo-Json -Depth 6 -Compress); Rc = 1 } }
        'empty' {
            $res.stateExists = $true
            $res.error = '台账为空文件：无法判断锁定态（拒绝删除，请人工核对）'
            return [pscustomobject]@{ Json = ($res | ConvertTo-Json -Depth 6 -Compress); Rc = 2 }
        }
        'corrupt' {
            $res.stateExists = $true
            $res.error = '台账无法解析：无法判断锁定态（拒绝删除，请人工核对）'
            return [pscustomobject]@{ Json = ($res | ConvertTo-Json -Depth 6 -Compress); Rc = 2 }
        }
    }

    $state = $probe.State
    $res.stateExists = $true
    $pending = @(Get-PendingEntries -State $state)
    $res.count = $pending.Count
    $res.locked = ($pending.Count -gt 0)

    if ($null -ne $state.PSObject.Properties['ownerPid'] -and $null -ne $state.ownerPid) {
        $res.ownerPid = [int]$state.ownerPid
        $res.ownerAlive = Test-OwnerAliveCore -OwnerId $res.ownerPid -OwnerStartTime $state.ownerStartTime
    }
    if ($null -ne $state.PSObject.Properties['ownerSource'] -and $null -ne $state.ownerSource) {
        $res.ownerSource = [string]$state.ownerSource
    }
    else { $res.ownerSource = 'unknown' }
    if ($null -ne $state.PSObject.Properties['ownerProcess']) { $res.ownerProcess = $state.ownerProcess }

    $devList = @()
    foreach ($e in @($state.devices)) {
        if ($null -eq $e) { continue }
        $live = 'Unknown'
        try { $live = Get-DeviceStatus -InstanceId ([string]$e.InstanceId) } catch { }
        $devList += [pscustomobject]@{
            instanceId   = $e.InstanceId
            friendlyName = $e.FriendlyName
            class        = $e.Class
            statusBefore = $e.StatusBefore
            status       = $live
            disabled     = [bool]$e.Disabled
            restored     = [bool]$e.Restored
            pending      = (-not [bool]$e.Restored)
        }
    }
    $res.devices = @($devList)

    # 键盘封锁层的真实存活状态：台账写着锁了不算数，钩子进程活着才算数
    $hk = $null
    if ($null -ne $state.PSObject.Properties['hook'] -and $null -ne $state.hook) {
        $hPid = [int]$state.hook.pid
        $hAlive = Test-HookPid -Id $hPid -StartTime $state.hook.startTime
        $beat = Get-HookBeat -Path ([string]$state.hook.beatFile)
        $hk = [pscustomobject]@{
            pid       = $hPid
            alive     = $hAlive
            policy    = [string]$state.hook.policy
            install   = [string]$state.hook.install
            seen      = $(if ($beat) { [long]$beat.seen } else { $null })
            swallowed = $(if ($beat) { [long]$beat.swallowed } else { $null })
            passed    = $(if ($beat) { [long]$beat.passed } else { $null })
        }
    }
    $res.hook = $hk
    $res.keyboardLocked = ($null -ne $hk -and $hk.alive)

    # 若本次锁定含键盘条目，则"locked"必须同时要求键盘封锁层活着 —— 杜绝"台账说锁了、键盘其实还能用"
    $hasHookEntries = (@($state.devices | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['Mechanism'] -and $_.Mechanism -eq 'hook' }).Count -gt 0)
    if ($hasHookEntries -and -not $res.keyboardLocked) { $res.locked = $false }

    $rc = $(if ($res.locked) { 0 } else { 1 })
    return [pscustomobject]@{ Json = ($res | ConvertTo-Json -Depth 6 -Compress); Rc = $rc }
}

# ---------------------------------------------------------------- Restore
# 并发安全（本函数的核心约束）：两个恢复者同时跑是**正常场景** ——
#   todesk-privacy.ps1 -Stop 的恢复 与 守护自身 degraded 回滚 会撞车。
# 因此 -Restore 必须幂等：台账在任何时刻消失（读取中/逐条回写前/收尾删除时）一律按
#   "已被其它恢复者处理" → 成功(0)，只留一条 WARN，绝不复活台账、绝不抛未捕获异常。
# 并且任何未预期异常都必须收敛成约定退出码：
#   0 = 完整恢复成功（含幂等）；2 = 参数/台账损坏；5 = 有设备确实没恢复成功。
# 绝不允许以"未捕获异常 + rc=1"结束 —— 那会让上层 -Stop 误判失败而拒绝撤覆盖层。
function Invoke-RestoreCore {
    param([int]$VerifySec = 20)
    try {
        return Invoke-RestoreCoreBody -VerifySec $VerifySec
    }
    catch {
        $msg = $_.Exception.Message
        if (-not (Test-Path -LiteralPath $StatePath)) {
            Write-Host '[Restore] [WARN] 台账已被其它恢复者处理，本进程按幂等成功退出'
            Write-Log ("Restore: 恢复过程中台账消失（并发恢复），按幂等成功退出；原异常={0}" -f $msg) 'WARN'
            return 0
        }
        Write-Host ("[Restore] 失败（退出码 5）：恢复过程出现未预期异常：{0}" -f $msg)
        Write-Host ("[Restore] 台账已保留：{0} —— 可再跑一次 -Restore 重试" -f $StatePath)
        Write-Log ("Restore 未预期异常: {0}`n{1}" -f $msg, $_.ScriptStackTrace) 'ERROR'
        return 5
    }
}

function Invoke-RestoreCoreBody {
    param([int]$VerifySec = 20)

    $probe = Read-StateEx
    switch ($probe.Status) {
        'missing' {
            Write-Host '[Restore] [WARN] 台账已被其它恢复者处理，本进程按幂等成功退出'
            Write-Host '[Restore] 无 device-state.json —— 没有待恢复设备（幂等，退出码 0）'
            Write-Log 'Restore: 台账不存在（可能已被其它恢复者处理），按幂等成功退出' 'WARN'
            return 0
        }
        'empty' {
            try { if (Test-Path -LiteralPath $StatePath) { Remove-Item -LiteralPath $StatePath -Force -ErrorAction Stop } } catch { }
            Write-Host '[Restore] device-state.json 为空 —— 已删除（幂等，退出码 0）'
            Write-Log 'Restore: 状态文件为空，已删除'
            return 0
        }
        'corrupt' {
            if (-not (Test-Path -LiteralPath $StatePath)) {
                Write-Host '[Restore] [WARN] 台账已被其它恢复者处理，本进程按幂等成功退出'
                Write-Log 'Restore: 台账在解析期间消失（并发恢复），按幂等成功退出' 'WARN'
                return 0
            }
            Write-Host '[Restore] 失败（退出码 2）：device-state.json 无法解析，台账里的设备信息不可用。'
            Write-Host '[Restore] 拒绝自动处理，台账已原样保留作为证据（不会删除）。'
            Write-Host ('[Restore] 文件位置：{0} —— 请人工核对后用 Enable-PnpDevice 手工恢复。' -f $StatePath)
            Write-Log 'Restore: 状态文件损坏，拒绝删除并退出 2' 'ERROR'
            return 2
        }
    }
    $state = $probe.State
    $stateGone = $false          # 台账是否在恢复过程中被其它恢复者删掉

    $pending = Get-PendingEntries -State $state
    Write-Host ("[Restore] 状态文件: {0}" -f $StatePath)
    Write-Host ("[Restore] 记录 {0} 条，其中待恢复 {1} 条；ownerPid={2} ownerSource={3} createdAt={4}" -f `
            @($state.devices).Count, $pending.Count, $state.ownerPid, `
            $(if ($null -ne $state.PSObject.Properties['ownerSource'] -and $state.ownerSource) { $state.ownerSource } else { 'unknown' }), $state.createdAt)
    Write-Log ("Restore 开始: 记录 {0} 条, 待恢复 {1} 条, ownerPid={2}" -f @($state.devices).Count, $pending.Count, $state.ownerPid)

    # ---- 第 1 步：撤掉键盘封锁层（LL 钩子）。钩子进程一退，键盘立刻恢复 —— 这是最优先动作。
    $hookGone = $true
    $hookRecSeen = $false; $hookRecPid = 0; $hookRecStart = $null
    if ($null -ne $state.PSObject.Properties['hook'] -and $null -ne $state.hook) {
        $hookRecSeen = $true; $hookRecPid = [int]$state.hook.pid; $hookRecStart = $state.hook.startTime
        Write-Host ("[Restore] 撤键盘钩子：PID={0} dir={1}" -f $hookRecPid, $state.hook.dir)
        $hr = Stop-KbdHook -Hook $state.hook
        $hookGone = [bool]$hr.Ok
        $lvl = $(if ($hookGone) { 'INFO' } else { 'ERROR' })
        $suffix = $(if ($hr.Killed) { '（优雅退出超时，已强制结束）' } else { '' })
        Write-Host ("  [{0}]   键盘钩子：{1}{2}" -f $(if ($hookGone) { 'OK' } else { 'FAIL' }), $hr.Note, $suffix)
        Write-Log ("Restore 键盘钩子: {0} killed={1}" -f $hr.Note, $hr.Killed) $lvl
        if (-not $hookGone) {
            Write-Host ("  [FAIL] 钩子进程 PID={0} 仍在 → 键盘仍被锁。请手工 Stop-Process -Id {0} -Force 后再跑 -Restore。" -f $hookRecPid)
        }
        else { $state.hook = $null; if (-not (Save-RestoreState -State $state)) { $stateGone = $true } }
    }

    $fail = 0
    if (-not $hookGone) { $fail++ }

    foreach ($e in $pending) {
        # 键盘条目的"恢复"就是上面的撤钩子：设备本身从未被 PnP 改动过，不能对它调 Enable-PnpDevice
        if ($null -ne $e.PSObject.Properties['Mechanism'] -and $e.Mechanism -eq 'hook') {
            $e | Add-Member -NotePropertyName Restored -NotePropertyValue $hookGone -Force
            $e | Add-Member -NotePropertyName RestoreResult -NotePropertyValue $(if ($hookGone) { 'ok' } else { 'failed' }) -Force
            $e | Add-Member -NotePropertyName LastError -NotePropertyValue $(if ($hookGone) { $null } else { '钩子进程未退出，键盘仍被封锁' }) -Force
            if ($hookGone) { $e | Add-Member -NotePropertyName RestoredAt -NotePropertyValue ((Get-Date).ToString('o')) -Force }
            if (-not (Save-RestoreState -State $state)) { $stateGone = $true }
            continue
        }
        # 单条失败绝不能中断整轮恢复（否则剩下的设备就被永久禁用了）
        $ok = $false; $err = $null; $st = 'Unknown'
        try {
            $e | Add-Member -NotePropertyName RestoreAttemptAt -NotePropertyValue ((Get-Date).ToString('o')) -Force
            if (-not (Save-RestoreState -State $state)) { $stateGone = $true }   # 先记账（恢复意图）→ 再动作
            Enable-PnpDevice -InstanceId $e.InstanceId -Confirm:$false -ErrorAction Stop
            $ok = $true
        }
        catch { $err = $_.Exception.Message }

        try { $st = Wait-DeviceStatus -InstanceId $e.InstanceId -Want ([string]$e.StatusBefore) -TimeoutSec $VerifySec }
        catch { $st = 'Unknown' }

        # 完成判据看**设备实际状态**，不看 Enable 是否抛异常：
        # 并发恢复时另一进程可能已经把它启用，本侧 Enable 会抛"状态无效/已启用"，但设备其实已回原态。
        $good = ($st -eq [string]$e.StatusBefore) -or ($st -eq 'NotFound')
        $e | Add-Member -NotePropertyName RestoreResult -NotePropertyValue $(if ($good) { 'ok' } else { 'failed' }) -Force
        $e | Add-Member -NotePropertyName LastError -NotePropertyValue $err -Force
        $e | Add-Member -NotePropertyName Restored -NotePropertyValue $good -Force
        if ($good) { $e | Add-Member -NotePropertyName RestoredAt -NotePropertyValue ((Get-Date).ToString('o')) -Force }
        $e | Add-Member -NotePropertyName FinalStatus -NotePropertyValue $st -Force
        if (-not (Save-RestoreState -State $state)) { $stateGone = $true }   # 立刻回写

        if ($good) {
            $note = $(if (-not $ok -and $err) { '（Enable 报错但设备已是原态，判成功）' } else { '' })
            Write-Host ("  [OK]   已恢复 {0}{1}" -f $e.InstanceId, $note)
        }
        else {
            $fail++
            Write-Host ("  [FAIL] 恢复失败 {0}  当前状态={1}  错误: {2}" -f $e.InstanceId, $st, $err)
            Write-Log ("Restore 失败 {0} Status={1}: {2}" -f $e.InstanceId, $st, $err) 'ERROR'
        }
    }

    # ---- 校验表：全部条目 vs 禁用前状态
    Write-Host ''
    Write-Host ('=' * 118)
    Write-Host '[Restore] 校验表（对照 device-state.json 记录的禁用前 Status）'
    Write-Host ('=' * 118)
    $table = foreach ($e in @($state.devices)) {
        $mech = $(if ($null -ne $e.PSObject.Properties['Mechanism']) { [string]$e.Mechanism } else { 'pnp' })
        $devNow = Get-DeviceStatus -InstanceId $e.InstanceId
        if ($mech -eq 'hook') {
            $alive = $(if ($hookRecSeen) { Test-HookPid -Id $hookRecPid -StartTime $hookRecStart } else { $false })
            [pscustomobject]@{
                InstanceId   = $e.InstanceId
                FriendlyName = $e.FriendlyName
                '机制'        = 'LL键盘钩子'
                '禁前设备态'  = $e.StatusBefore
                '现在设备态'  = $devNow
                '封锁层现在'  = $(if (-not $hookRecSeen) { '无钩子记录' } elseif ($alive) { '钩子仍在（键盘仍被锁）' } else { '钩子已退出' })
                '结论'        = $(if (-not $alive) { 'PASS' } else { 'FAIL' })
            }
        }
        else {
            $pass = ($devNow -eq [string]$e.StatusBefore) -or ($devNow -eq 'NotFound')
            [pscustomobject]@{
                InstanceId   = $e.InstanceId
                FriendlyName = $e.FriendlyName
                '机制'        = 'PnP 禁用'
                '禁前设备态'  = $e.StatusBefore
                '现在设备态'  = $devNow
                '封锁层现在'  = $(if ($pass) { '设备已回原态' } else { '设备未回原态' })
                '结论'        = $(if ($pass) { 'PASS' } else { 'FAIL' })
            }
        }
    }
    $table | Format-Table -AutoSize | Out-String -Width 300 | Write-Host

    $bad = @($table | Where-Object { $_.'结论' -ne 'PASS' })
    if ($bad.Count -eq 0 -and $fail -eq 0) {
        $deleted = $false
        try {
            if (Test-Path -LiteralPath $StatePath) { Remove-Item -LiteralPath $StatePath -Force -ErrorAction Stop }
            $deleted = -not (Test-Path -LiteralPath $StatePath)
        }
        catch { $deleted = -not (Test-Path -LiteralPath $StatePath) }

        if ($stateGone) {
            Write-Host '[Restore] [WARN] 台账已被其它恢复者处理，本进程按幂等成功退出'
            Write-Log 'Restore: 台账已被其它恢复者处理（并发恢复），按幂等成功退出' 'WARN'
        }
        elseif (-not $deleted) {
            Write-Host ("[Restore] [WARN] 台账删除失败，已保留：{0}" -f $StatePath)
            Write-Log 'Restore: 台账删除失败（已保留）' 'WARN'
        }
        Write-Host ("[Restore] 全部 {0} 条已恢复且状态一致，台账已清除 → 零残留（退出码 0）" -f @($table).Count)
        Write-Log ("Restore 完成: {0} 条全部恢复，台账已清除" -f @($table).Count)
        return 0
    }

    Write-Host ("[Restore] 仍有 {0} 条未通过校验（退出码 5），台账保留以便重试（幂等，可再跑一次 -Restore）" -f $bad.Count)
    Write-Log ("Restore 未完成: {0} 条未通过校验，台账保留" -f $bad.Count) 'ERROR'
    return 5
}

# ---------------------------------------------------------------- Apply
function Invoke-ApplyCore {
    param([string[]]$OnlyIds, [int]$Max, [switch]$SkipWatchdog, [int]$WdogTimeout, [int]$OwnerPidArg = 0)

    # 全局安全检查：不存在未恢复的禁用记录
    $probe = Read-StateEx
    if ($probe.Status -eq 'corrupt') {
        Write-Host '[Apply] 拒绝执行：device-state.json 存在但无法解析 —— 里面可能记着尚未恢复的设备。'
        Write-Host ('[Apply] 本模块不会删除无法解析的台账，请人工检查后再操作：{0}' -f $StatePath)
        Write-Log 'Apply 被拒: 状态文件损坏无法解析' 'ERROR'
        return 3
    }
    $existing = $probe.State
    $pending = @(Get-PendingEntries -State $existing)
    if ($pending.Count -gt 0) {
        Write-Host ("[Apply] 拒绝执行：device-state.json 里还有 {0} 条未恢复的禁用记录。" -f $pending.Count)
        $pending | Select-Object InstanceId, FriendlyName, StatusBefore | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
        Write-Host '[Apply] 先执行  pwsh inputlock.ps1 -Restore  再重新 -Apply。'
        Write-Log ("Apply 被拒: 存在 {0} 条未恢复记录" -f $pending.Count) 'ERROR'
        return 3
    }
    if (Test-Path -LiteralPath $StatePath) {
        Remove-Item -LiteralPath $StatePath -Force
        Write-Log 'Apply: 清理了空的状态文件'
    }

    $inv = Get-DeviceInventory
    $cands = @($inv.Rows | Where-Object { $_.Category -eq 'Disable' -and $_.Status -eq 'OK' } | Sort-Object Priority, FriendlyName)

    if ($OnlyIds.Count -gt 0) {
        $picked = @()
        foreach ($id in $OnlyIds) {
            $hit = $cands | Where-Object { $_.InstanceId -eq $id }
            if ($null -eq $hit) {
                $known = $inv.Rows | Where-Object { $_.InstanceId -eq $id }
                $why = if ($null -ne $known) { "该设备归类为 $($known.Category)（$($known.Reason)），不是禁用候选" } else { '该 InstanceId 不在本机设备清单里' }
                Write-Host ("[Apply] 参数错误：-Only '{0}' 不可禁用 —— {1}" -f $id, $why)
                Write-Log ("Apply 参数错误: -Only {0} -> {1}" -f $id, $why) 'ERROR'
                return 2
            }
            $picked += $hit
        }
        $cands = @($picked)
    }

    if ($Max -gt 0) { $cands = @($cands | Select-Object -First $Max) }

    if ($cands.Count -eq 0) {
        Write-Host '[Apply] 失败：过滤后禁用候选为空（没有可封锁的物理键盘/鼠标/触摸板）。未做任何修改。'
        Write-Log 'Apply 失败: 候选为空' 'ERROR'
        return 4
    }

    # 按封锁层分组：键盘 → 用户态 LL 键盘钩子（PnP 走不通）；指针/触摸 → PnP 禁用
    $kbdCands = @($cands | Where-Object { $_.Mechanism -eq 'hook' })
    $pnpCands = @($cands | Where-Object { $_.Mechanism -eq 'pnp' })

    Write-Host ("[Apply] 本次封锁 {0} 个设备（键盘 {1} 个走 LL 钩子，指针/触摸 {2} 个走 PnP 禁用）；键盘层先上，键盘失败则整体放弃：" -f `
            $cands.Count, $kbdCands.Count, $pnpCands.Count)
    $cands | Select-Object @{n = '封锁层'; e = { $_.Layer } }, FriendlyName, Class, Status, InstanceId |
        Format-Table -AutoSize | Out-String -Width 260 | Write-Host

    # ---- owner 解析（必须在动任何设备之前定案：显式 PID 不存活属参数错误）
    $owner = Resolve-OwnerIdentity -ExplicitPid $OwnerPidArg
    if (-not $owner.Ok) {
        Write-Host ("[Apply] 参数错误：{0}" -f $owner.Note)
        Write-Host '[Apply] 未做任何修改。'
        Write-Log ("Apply 参数错误: {0}" -f $owner.Note) 'ERROR'
        return 2
    }
    if ($owner.Source -eq 'self') {
        Write-Host ("[Apply] [WARN] ownerSource=self：{0}" -f $owner.Note)
        Write-Host '[Apply] [WARN] 退化后果：本进程 -Apply 返回后即退出，看门狗会立刻判 owner-exit 并自动 -Restore（设备很快被重新启用）。'
        Write-Host '[Apply] [WARN] 上层守护请显式传 -OwnerPid <守护自己的 PID>，否则锁定不会持续。'
        Write-Log ("Apply ownerSource=self（退化）: {0}" -f $owner.Note) 'WARN'
    }
    elseif ($owner.Note) { Write-Log ("Apply owner 备注: {0}" -f $owner.Note) 'WARN' }

    # ---- 先记账：一次性写入完整台账（含禁用前 Status）→ 再逐层封锁
    $state = [pscustomobject]@{
        version        = 2
        script         = 'inputlock.ps1'
        ownerPid       = $owner.Pid
        ownerProcess   = $owner.ProcessName
        ownerStartTime = $owner.StartTime
        ownerSource    = $owner.Source
        ownerNote      = $owner.Note
        machine        = $env:COMPUTERNAME
        createdAt      = (Get-Date).ToString('o')
        updatedAt      = $null
        watchdogPid    = $null
        hook           = $null
        devices        = @()
    }
    $devs = @()
    foreach ($c in $cands) {
        $devs += [pscustomobject]@{
            InstanceId    = $c.InstanceId
            FriendlyName  = $c.FriendlyName
            Class         = $c.Class
            Service       = $c.Service
            StatusBefore  = $c.Status
            Mechanism     = $c.Mechanism
            Layer         = $c.Layer
            Disabled      = $false
            DisabledAt    = $null
            Restored      = $false
            RestoredAt    = $null
            RestoreResult = $null
            LastError     = $null
        }
    }
    $state.devices = $devs
    Save-State -State $state
    Write-Host ("[Apply] 台账已写入: {0}（{1} 条）" -f $StatePath, $devs.Count)
    Write-Host ("[Apply] owner 解析: ownerSource={0} ownerPid={1} process={2} startTime={3}" -f `
            $owner.Source, $owner.Pid, $owner.ProcessName, $(if ($owner.StartTime) { $owner.StartTime } else { '(未取到)' }))
    Write-Log ("Apply 台账写入: {0} 条, ownerPid={1} ownerSource={2}" -f $devs.Count, $owner.Pid, $owner.Source)

    $fail = 0

    # ---- 第 1 步：键盘封锁层（产品核心需求）
    # 失败即整体放弃并清理台账：绝不留下"指针已禁、键盘还能用"的混合态。
    if ($kbdCands.Count -gt 0) {
        Write-Host '[Apply] 拉起 LL 键盘钩子（吞非注入事件、放行注入事件）…'
        $hook = Start-KbdHook
        if ($hook.Ok) {
            $state.hook = [pscustomobject]@{
                pid         = $hook.Pid
                startTime   = $hook.StartTime
                policy      = $hook.Policy
                install     = $hook.Install
                dir         = $hook.Dir
                readyFile   = $hook.ReadyFile
                stopFile    = $hook.StopFile
                beatFile    = $hook.BeatFile
                installedAt = (Get-Date).ToString('o')
            }
            $nowIso = (Get-Date).ToString('o')
            foreach ($e in @($state.devices | Where-Object { $_.Mechanism -eq 'hook' })) {
                $e.Disabled = $true; $e.DisabledAt = $nowIso; $e.LastError = $null
            }
            Save-State -State $state
            Write-Host ("  [OK]   键盘封锁已生效：钩子 PID={0} {1} 策略={2}" -f $hook.Pid, $hook.Install, $hook.Policy)
            Write-Log ("键盘钩子安装成功 pid={0} {1}" -f $hook.Pid, $hook.Install)
        }
        else {
            $msg = $(if ($hook.Error) { $hook.Error } else { '安装未知失败' })
            Write-Host ("  [FAIL] 键盘封锁失败：{0}" -f $msg)
            Write-Log ("键盘钩子安装失败: {0}" -f $msg) 'ERROR'
            Write-Host '[Apply] 键盘未锁住 → 放弃指针封锁（不做半套），未改动任何 PnP 设备。'
            Write-Host '[Apply] 已清理台账，零残留。'
            try { Remove-Item -LiteralPath $StatePath -Force -ErrorAction SilentlyContinue } catch { }
            return 5
        }
    }

    # ---- 第 2 步：指针/触摸 PnP 禁用（失败不致命，但计入 $fail，绝不假成功）
    foreach ($e in @($state.devices | Where-Object { $_.Mechanism -eq 'pnp' })) {
        Save-State -State $state
        try {
            Disable-PnpDevice -InstanceId $e.InstanceId -Confirm:$false -ErrorAction Stop
            $e.Disabled = $true
            $e.DisabledAt = (Get-Date).ToString('o')
            $e.LastError = $null
            $st = Wait-DeviceStatus -InstanceId $e.InstanceId -Want 'Error' -TimeoutSec 8
            Write-Host ("  [OK]   已禁用 {0}  ({1}) → Status={2}" -f $e.InstanceId, $e.FriendlyName, $st)
            Write-Log ("禁用成功 {0} Status={1}" -f $e.InstanceId, $st)
        }
        catch {
            $fail++
            $e.LastError = $_.Exception.Message
            Write-Host ("  [FAIL] 禁用失败 {0}  错误: {1}" -f $e.InstanceId, $e.LastError)
            Write-Log ("禁用失败 {0}: {1}" -f $e.InstanceId, $e.LastError) 'ERROR'
        }
        Save-StateSoft -State $state
    }

    # ---- 收尾复核键盘封锁层：钩子进程死了就等于没锁（这是"rc=0 却未锁"的唯一防线）
    if ($kbdCands.Count -gt 0 -and $null -ne $state.hook) {
        $alive = Test-HookPid -Id ([int]$state.hook.pid) -StartTime $state.hook.startTime
        if (-not $alive) {
            $fail++
            Write-Host '  [FAIL] 键盘钩子进程在收尾复核时已退出 → 键盘实际未锁住'
            Write-Log '键盘钩子收尾复核：进程已退出' 'ERROR'
        }
        else {
            $beat = Get-HookBeat -Path $state.hook.beatFile
            Write-Host ("  [OK]   键盘钩子复核：进程存活 PID={0}；计数 seen={1} swallowed={2} passed={3}" -f `
                    $state.hook.pid, $(if ($beat) { $beat.seen } else { '?' }), `
                $(if ($beat) { $beat.swallowed } else { '?' }), $(if ($beat) { $beat.passed } else { '?' }))
        }
    }

    # ---- 拉起看门狗（默认开）；owner 是解析后的 owner，不是本进程
    if (-not $SkipWatchdog) {
        Write-Host ("[Apply] 看门狗将监视 PID {0}（ownerSource={1}, process={2}）—— 该进程消失即自动 -Restore" -f `
                $owner.Pid, $owner.Source, $owner.ProcessName)
        if (-not (Test-Path -LiteralPath $WatchdogScript)) {
            Write-Host ("[Apply] 警告：看门狗脚本不存在，未能启动（{0}）" -f $WatchdogScript)
            Write-Log "看门狗脚本缺失: $WatchdogScript" 'ERROR'
        }
        else {
            try {
                $pwshPath = (Get-Process -Id $PID).Path
                $argList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$WatchdogScript`"",
                    '-OwnerPid', $owner.Pid, '-TimeoutSec', $WdogTimeout)
                $wp = Start-Process -FilePath $pwshPath -ArgumentList $argList -PassThru -WindowStyle Hidden
                $state.watchdogPid = $wp.Id
                Save-State -State $state
                Write-Host ("[Apply] 看门狗已启动 PID={0}（监视 ownerPid={1}, TimeoutSec={2}，最长 {3}s 后强制恢复）" -f `
                        $wp.Id, $owner.Pid, $WdogTimeout, ($WdogTimeout + 60))
                Write-Log ("看门狗启动 PID={0} 监视 ownerPid={1} ownerSource={2} timeout={3}" -f $wp.Id, $owner.Pid, $owner.Source, $WdogTimeout)
            }
            catch {
                Write-Host ("[Apply] 警告：看门狗启动失败: {0}" -f $_.Exception.Message)
                Write-Log ("看门狗启动失败: {0}" -f $_.Exception.Message) 'ERROR'
            }
        }
    }
    else {
        Write-Host '[Apply] -NoWatchdog：本次未启动看门狗（自测模式，请务必自己 -Restore）'
        Write-Log 'Apply 使用 -NoWatchdog'
    }

    # ---- 成功判据必须是"键盘真的锁住了"，而不是"没报错"
    $kbLocked = $false
    if ($kbdCands.Count -gt 0 -and $null -ne $state.hook) {
        $kbLocked = Test-HookPid -Id ([int]$state.hook.pid) -StartTime $state.hook.startTime
    }
    Write-Host ''
    Write-Host ("[Apply] 完成：成功 {0}，失败 {1}；keyboardLocked={2}；状态文件 {3}" -f `
            (@($state.devices | Where-Object Disabled).Count), $fail, $kbLocked, $StatePath)
    Write-Host '[Apply] 恢复命令：pwsh inputlock.ps1 -Restore'
    Write-Log ("Apply 完成: 成功 {0} 失败 {1} keyboardLocked={2}" -f (@($state.devices | Where-Object Disabled).Count), $fail, $kbLocked)
    if ($fail -gt 0) { return 5 }
    if ($kbdCands.Count -gt 0 -and -not $kbLocked) { return 5 }
    return 0
}

# ---------------------------------------------------------------- 入口
$code = 0
try {
    if ($HookBlock) {
        # 内部模式：由 -Apply 拉起的键盘封锁层常驻体；此处阻塞直到收到停止信号或台账消失
        $code = Invoke-HookBlockCore
    }
    elseif ($ListJson) {
        # 只读：整条日志通道静音，绝不写台账/日志（守护 -Start 时用它钉住期望台数）
        $script:LogSilent = $true
        $lj = Invoke-ListJsonCore
        Write-Output $lj.Json
        $code = $lj.Rc
    }
    elseif ($Query) {
        # 只读：不写台账、不写日志、不修改任何状态
        $qr = Invoke-QueryCore
        Write-Output $qr.Json
        $code = $qr.Rc
    }
    elseif ($Apply) {
        Write-Log '==== Apply 开始 ===='
        $code = Invoke-ApplyCore -OnlyIds $Only -Max $MaxDevices -SkipWatchdog:$NoWatchdog -WdogTimeout $WatchdogTimeoutSec -OwnerPidArg $OwnerPid
    }
    elseif ($Restore) {
        Write-Log '==== Restore 开始 ===='
        $code = Invoke-RestoreCore -VerifySec $VerifyTimeoutSec
    }
    else {
        if (-not $List) { Write-Host '(未指定动作，默认按 -List 执行)' }
        Write-Log '==== List ===='
        $inv = Get-DeviceInventory
        Show-Inventory -Inv $inv
        Write-Host ("[List] 状态文件: {0}" -f $(if (Test-Path -LiteralPath $StatePath) { "存在（$StatePath）" } else { '不存在（零残留）' }))
        $code = 0
    }
}
catch {
    if ($Query) {
        Write-Host ("[inputlock] -Query 读取失败: {0}" -f $_.Exception.Message)
        $code = 2
    }
    elseif ($Restore) {
        # 防御性兜底：-Restore 内部已有自己的 try/catch，这里是第二道。
        # 绝不能让恢复以 rc=1 结束 —— 上层 -Stop 会把 rc=1 当成失败而拒绝撤覆盖层。
        if (-not (Test-Path -LiteralPath $StatePath)) {
            Write-Host '[inputlock] [WARN] 台账已被其它恢复者处理，本进程按幂等成功退出'
            Write-Host ("[inputlock] 原异常（已忽略）: {0}" -f $_.Exception.Message)
            Write-Log ("Restore 顶层兜底: 台账消失，按幂等成功退出；原异常={0}" -f $_.Exception.Message) 'WARN'
            $code = 0
        }
        else {
            Write-Host ("[inputlock] -Restore 失败（退出码 5）：{0}" -f $_.Exception.Message)
            Write-Log ("Restore 顶层兜底未预期异常: {0}`n{1}" -f $_.Exception.Message, $_.ScriptStackTrace) 'ERROR'
            $code = 5
        }
    }
    else {
        Write-Host ("[inputlock] 未捕获异常: {0}" -f $_.Exception.Message)
        Write-Log ("未捕获异常: {0}`n{1}" -f $_.Exception.Message, $_.ScriptStackTrace) 'ERROR'
        $code = 1
    }
}

if (-not $Query -and -not $ListJson) { Write-Log ("==== 退出码 {0} ====" -f $code) }
exit $code
