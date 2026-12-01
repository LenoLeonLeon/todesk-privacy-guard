#Requires -Version 7.0
<#
.SYNOPSIS
  ToDesk 防窥屏整合守护（状态机）：sessiondetect.ps1 -> overlay.ps1 + inputlock.ps1

.DESCRIPTION
  把两个已交付模块串成一个完整产品：
    detector 判定"正在被远程操控" -> 黑屏覆盖层 + 禁用本地物理键鼠
    detector 判定"会话结束/本地操作" -> 先恢复键鼠、再撤覆盖层
    detector 缺失/崩溃/超时/输出非法 -> 记日志、保持当前状态、不误锁；连续失败按"未知"处理
    锁定期间覆盖层被杀 -> 重新拉起（有次数上限）
    锁定态判断一律走 inputlock.ps1 -Query（只读单行 JSON：rc=0 锁定 / 1 未锁定 / 2 台账空或损坏或读失败），
    不再自己猜台账文件名与字段。

  三层兜底（针对"守护被硬杀"这一最坏情况）：
    1) inputlock -Apply 显式带 -OwnerPid <本守护 PID>，其自带 watchdog.ps1 监视本守护；
       守护消失后 watchdog 在 ~3.4s 内自动 -Restore，设备不会被永久禁用。
    2) 覆盖层进程被登记进一个 KILL_ON_JOB_CLOSE 的 Job Object：本守护进程一消失，
       Windows 立刻回收覆盖层，屏幕不会永久黑住。
    3) Query rc=1（未锁定）但状态机认为 locked -> 重新 -Apply 自愈；
       Query rc=2（台账空/损坏/读失败）只告警，绝不删台账、绝不擅自 Apply。

  detector 调用方式：默认同进程 `& $DetectorPath -Once`（~200ms，pwsh 启动那 1.1s 省掉了）；
  -DetectorIsolation 切回外部进程 + 超时 kill 的旧路径（排障用，每次多约 1.2s）。

  用法：
    pwsh todesk-privacy.ps1 -Start            常驻守护（单实例 Mutex）
    pwsh todesk-privacy.ps1 -Stop             先恢复键鼠、再撤覆盖层，最后结束守护进程
    pwsh todesk-privacy.ps1 -Status           打印当前状态（只读）
    pwsh todesk-privacy.ps1 -Simulate "idle,controlled,controlled,idle"   状态机演练（默认不真执行）
    pwsh todesk-privacy.ps1 -Simulate "..." -Real                         演练并真执行动作（危险）

  测试/排障参数（默认都不给，生产不需要）：
    -ApplyOnly '<InstanceId>'   只把该设备转给 inputlock -Apply -Only（有界真实验收用，禁用面=1 台）
    -DetectorIsolation          detector 退回外部进程调用（带超时 kill）

  -DryRun：任何动作（overlay -Show/-Hide、inputlock -Apply/-Restore）只打印不执行。
  -Simulate 默认即 DryRun 语义；要真执行须显式加 -Real。

  状态机（每个轮询周期）：
    controlled 第 1..V-1 次       -> 只记日志，屏幕零变化（V = -VeilAtStreak，默认 2）
    controlled 第 V..N-1 次       -> VEIL：overlay -Show（只遮挡，绝不碰键鼠）
    controlled 第 N 次            -> LOCKED：inputlock -Apply（N = -ConfirmStreak，默认 3）
    session_unknown（会话仍在，没人输入）-> HOLD：距最后 controlled 不足 -HoldLockSec（默认 20s）保持锁定不动
    idle（会话已结束）                    -> HOLD 只留 -HoldIdleSec（默认 3s）吃瞬时抖动，超过立刻 Restore->Hide
    verdict=local_control                 -> 一律立即解锁（用户在本机操作，优先级高于两档 HOLD）
    verdict=local_control/unknown -> 不锁定；若已 LOCKED 且连续 N 次（默认 3）非 controlled 则解锁
    detector 失败（1..N-1 次）     -> hold：不动作，保持当前状态
    detector 连续失败 >= N（默认 5）-> 视为 session_unknown，进入 60s 冷却后自动重新调用

  **锁定是全有或全无**（严禁假防护）：inputlock -Apply 之后必须用 -Query 校验真实锁定面。
    期望 N 台 = -Query 台账条目数（= Apply 时枚举的候选集合；也可用 -ExpectedDeviceCount 钉住）。
    完整 = rc==0 且 count>=N 且 disabled=true 的台数==N 且 每台 status=='Error'。
    任一不成立（含 Apply rc=5 部分失败 / rc=4 无候选 / rc=2 参数错）-> 立即回滚成 degraded，绝不维持 locked。

  degraded（锁定不完整 / 锁态不可判定）—— 绝不维持半锁：
    动作顺序（固定）：inputlock -Restore（失败也继续）-> overlay -Hide -> state=degraded
                      -> [ERROR] "锁定不完整：期望 N 台，实际 M 台，已回滚"
                      -> 退避 -DegradedBackoffSec（默认 60s）
    退避期内即使 detector 报 controlled 也不再尝试锁定；退避结束后重新走一次完整锁定流程（仍要过完整性校验）。
    -Query rc=2（台账为空/损坏/读失败）同样不宣称 locked：不删台账、不动设备，直接降级并退避。
    -Status 会显示 degraded 与最近一次失败原因（期望/实际台数、Apply rc、退避剩余）。

  -Stop 的杀伤面：-Start 时把自身登记进 todesk-privacy.pid（PID + 启动时间 + 命令行哈希）。
    -Stop 优先按 pid 文件精确匹配（三项校验通过才结束）；无 pid 文件时降级为命令行匹配但必须告警，
    且只有唯一匹配才动；多个匹配默认不动并退出码 4，需 -Force 才显式结束全部匹配。

  本脚本只调用同目录的 overlay.ps1 / inputlock.ps1 / sessiondetect.ps1，不改它们，也不改注册表/系统设置。

.EXAMPLE
  pwsh todesk-privacy.ps1 -Simulate "idle,controlled,controlled,idle" -DryRun
#>
[CmdletBinding(DefaultParameterSetName = 'Status')]
param(
    [Parameter(ParameterSetName = 'Start')]   [switch]$Start,
    [Parameter(ParameterSetName = 'Stop')]    [switch]$Stop,
    [Parameter(ParameterSetName = 'Status')]  [switch]$Status,
    [Parameter(ParameterSetName = 'Simulate')][string]$Simulate,

    # 任何动作只打印不执行
    [switch]$DryRun,
    # 配合 -Simulate 时允许真执行（默认关闭，避免误禁设备）
    [switch]$Real,
    # -Stop：命令行匹配到多个守护进程时，显式允许把"全部匹配"结束（默认多匹配即拒绝）
    [switch]$Force,

    # 轮询间隔（毫秒），需求 1-2 秒
    [int]$PollMs = 1500,
    # 非 controlled 连续多少次触发防卡死解锁
    [int]$UnlockAfterNonControlled = 3,
    # 锁定期间覆盖层消失后最多连续重拉几次
    [int]$MaxOverlayRespawn = 3,
    # overlay -Show 起进程后等待就绪的秒数
    [int]$OverlayReadyTimeoutSec = 6,

    # 单次 detector 调用超时（秒）
    [int]$DetectorTimeoutSec = 8,
    # detector 连续失败多少次后按"未知"处理
    [int]$DetectorFailThreshold = 5,
    # 进入"未知"后多久重新尝试调用 detector（秒）
    [int]$DetectorCooldownSec = 60,

    # inputlock -Apply 失败后的退避秒数（避免每轮刷屏重试）
    [int]$ApplyRetryBackoffSec = 30,

    # degraded（锁定不完整/不可判定）的退避秒数：期间即使 detector 报 controlled 也不再尝试锁定
    [int]$DegradedBackoffSec = 60,
    # 期望锁定的设备台数（0 = 自动：取 -Query 台账条目数；台账为空时退回 -ApplyOnly 的 1 台）
    [int]$ExpectedDeviceCount = 0,

    # detector 脚本路径（默认同目录 sessiondetect.ps1；测试可指向桩脚本）
    [string]$DetectorPath = '',

    # 排障用：detector 改回"外部进程 + 超时 kill"的旧路径（默认同进程调用，~200ms）
    [switch]$DetectorIsolation,

    # 有界验收用：把单个 InstanceId 转给 inputlock -Apply -Only（默认不给 = 全量候选）
    [string]$ApplyOnly = '',

    # 渐进锁定：滑动时间窗长度（秒）。门槛计的是"最近 N 秒内出现过几轮 controlled"，
    #   不是"连续几轮" —— 真人打字是断续的（敲 1s 停 2s），严格连续计数在高频轮询下几乎凑不满。
    #   每轮 controlled 记一个时间戳；超过本窗口的旧记录自动剔除（非 controlled 轮不清零，只让窗口自然过期）。
    [int]$ConfirmWindowSec = 10,

    # 渐进锁定：窗口内累计到几次 controlled 才真的 Apply 设备（1 = 旧行为「第一次就锁」；默认 3）
    #   第 n 次才进 stage=full（Apply 设备）；n 之前最多只遮挡。
    [int]$ConfirmStreak = 3,

    # 渐进锁定：连续第几次 controlled 才上覆盖层（黑屏）（默认 2）。—— 现在计的是窗口内累计轮数
    #   低于该次数（默认就是第 1 次）：屏幕零变化，只记一行日志 —— 单次误报不再让用户看到黑屏。
    #   1 = 旧行为（第 1 次就遮挡）；必须 1 <= VeilAtStreak <= ConfirmStreak。
    #   等于 ConfirmStreak 时黑屏与锁同时发生（没有"只遮挡"的中间态）。
    [int]$VeilAtStreak = 2,

    # 锁定迟滞（防"闪黑/闪亮"）· 档 1：session_unknown（会话结构仍在，只是没人输入 —— 远程在停顿/看屏幕）
    #   距最后一次 controlled 不足这么多秒时保持锁定不动（不解锁、不撤覆盖层、不 Restore）。
    #   0 = 关闭这一档。
    #   本参数只作用于 session_unknown；idle（会话结构已消失 = 会话真的结束）走 -HoldIdleSec 的短窗口。
    [int]$HoldLockSec = 20,

    # 锁定迟滞 · 档 2：idle（ToDesk 会话窗/会话进程都消失了 = 会话已结束）
    #   会话结束就该尽快还屏 —— 这里只留几秒吃掉瞬时抖动，超过就立即 Restore->Hide。
    #   0 = 关闭这一档（idle 立刻解锁，等同无迟滞）。
    [int]$HoldIdleSec = 3,

    # 容忍开关（默认 0 = 严格「全有或全无」）：k>0 时「已封锁 >= N-k」也判 locked，
    #   但必须 [WARN] 写明缺哪几台，并在 status.json 标 partialLock=true + missing[]。
    [int]$AllowPartialLock = 0
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

# ---------------------------------------------------------------- 路径与常量
$ScriptDir = $PSScriptRoot
if ([string]::IsNullOrEmpty($ScriptDir)) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }

$OverlayScript   = Join-Path $ScriptDir 'overlay.ps1'
$InputLockScript = Join-Path $ScriptDir 'inputlock.ps1'
$LedgerPath      = Join-Path $ScriptDir 'device-state.json'
$OverlayPidFile  = Join-Path $ScriptDir 'overlay.pid'
$GuardPidFile    = Join-Path $ScriptDir 'todesk-privacy.pid'
$LogFile         = Join-Path $ScriptDir 'todesk-privacy.log'
$ExpectedPinPath = Join-Path $ScriptDir 'todesk-privacy.expected.json'
$LogRotateBytes  = 2MB
$MutexName       = 'Local\ToDeskPrivacyGuard'

# 用户可见的状态文件（degraded 必须让用户看得见，不能只写日志）
$LocalAppData    = $env:LOCALAPPDATA
if ([string]::IsNullOrWhiteSpace($LocalAppData)) { $LocalAppData = [IO.Path]::GetTempPath() }
$StatusDir       = Join-Path $LocalAppData 'ToDeskPrivacy'
$StatusJsonPath  = Join-Path $StatusDir 'status.json'

if ([string]::IsNullOrWhiteSpace($DetectorPath)) { $DetectorPath = Join-Path $ScriptDir 'sessiondetect.ps1' }

$KnownVerdicts = @('idle', 'session_unknown', 'controlled', 'local_control')

# ---------------------------------------------------------------- 参数校验（防御式）
if ($PollMs -lt 250 -or $PollMs -gt 60000)    { Write-Host "[参数错误] -PollMs 必须在 250..60000 毫秒之间（收到 $PollMs）"; exit 2 }
if ($UnlockAfterNonControlled -lt 1)          { Write-Host "[参数错误] -UnlockAfterNonControlled 必须 >= 1"; exit 2 }
if ($MaxOverlayRespawn -lt 0)                 { Write-Host "[参数错误] -MaxOverlayRespawn 必须 >= 0"; exit 2 }
if ($DetectorTimeoutSec -lt 1 -or $DetectorTimeoutSec -gt 300) { Write-Host "[参数错误] -DetectorTimeoutSec 必须在 1..300"; exit 2 }
if ($DetectorFailThreshold -lt 1)             { Write-Host "[参数错误] -DetectorFailThreshold 必须 >= 1"; exit 2 }
if ($DetectorCooldownSec -lt 0)               { Write-Host "[参数错误] -DetectorCooldownSec 必须 >= 0"; exit 2 }
if ($DegradedBackoffSec -lt 1 -or $DegradedBackoffSec -gt 3600) { Write-Host "[参数错误] -DegradedBackoffSec 必须在 1..3600 秒之间（收到 $DegradedBackoffSec）"; exit 2 }
if ($ExpectedDeviceCount -lt 0 -or $ExpectedDeviceCount -gt 200) { Write-Host "[参数错误] -ExpectedDeviceCount 必须在 0..200 之间（收到 $ExpectedDeviceCount）"; exit 2 }
if ($ConfirmStreak -lt 1 -or $ConfirmStreak -gt 100) { Write-Host "[参数错误] -ConfirmStreak 必须在 1..100 之间（收到 $ConfirmStreak）"; exit 2 }
if ($ConfirmWindowSec -lt 1 -or $ConfirmWindowSec -gt 3600) {
    Write-Host "[参数错误] -ConfirmWindowSec 必须在 1..3600 秒之间（收到 $ConfirmWindowSec）：它是 controlled 累计的时间窗，取 0 会让计数永远无效、永不锁定"
    exit 2
}
if ($VeilAtStreak -lt 1 -or $VeilAtStreak -gt 100) { Write-Host "[参数错误] -VeilAtStreak 必须在 1..100 之间（收到 $VeilAtStreak）"; exit 2 }
# -ConfirmStreak 1 = 首次确认就 Apply：「先遮挡再锁」的中间态不存在，遮挡门槛必须跟着塌到 1。
if ($ConfirmStreak -eq 1 -and $VeilAtStreak -ne 1) {
    Write-Host ("[参数约束] -ConfirmStreak 1 -> -VeilAtStreak 自动约束为 1（首次确认即上覆盖层并 Apply，等同旧行为；收到 $VeilAtStreak）")
    $VeilAtStreak = 1
}
if ($VeilAtStreak -gt $ConfirmStreak) {
    Write-Host "[参数错误] -VeilAtStreak（$VeilAtStreak）必须 <= -ConfirmStreak（$ConfirmStreak）：遮挡门槛不能晚于设备锁定门槛"
    exit 2
}
if ($HoldLockSec -lt 0 -or $HoldLockSec -gt 3600) { Write-Host "[参数错误] -HoldLockSec 必须在 0..3600 秒之间（收到 $HoldLockSec）"; exit 2 }
if ($HoldIdleSec -lt 0 -or $HoldIdleSec -gt 3600) { Write-Host "[参数错误] -HoldIdleSec 必须在 0..3600 秒之间（收到 $HoldIdleSec）"; exit 2 }
if ($AllowPartialLock -lt 0 -or $AllowPartialLock -gt 200) { Write-Host "[参数错误] -AllowPartialLock 必须在 0..200 之间（收到 $AllowPartialLock）"; exit 2 }

$SimMode = -not [string]::IsNullOrWhiteSpace($Simulate)
if ($DryRun)                       { $script:DryRunNow = $true }
elseif ($SimMode)                  { $script:DryRunNow = -not $Real }
else                               { $script:DryRunNow = $false }

# ---------------------------------------------------------------- 运行时状态
$script:State             = 'idle'    # idle | locked | unknown | degraded
$script:LockedAt          = $null
$script:LastVerdict       = ''
$script:NonControlled     = 0
$script:FailStreak        = 0
$script:CooldownUntil     = $null
$script:OverlayRespawn    = 0
$script:NextApplyAttempt  = $null
$script:ActionSeq         = 0
$script:Actions           = New-Object System.Collections.Generic.List[object]
$script:StepLabel         = ''
# degraded（锁定不完整）簿记：理由 + 退避截止，供 -Status 与退避判定使用
$script:DegradedAt        = $null
$script:DegradedUntil     = $null
$script:DegradedExpected  = 0
$script:DegradedActual    = 0
$script:DegradedApplyRc   = $null
$script:DegradedReason    = ''
$script:DegradedRetrySeq  = $null   # 退避期满后重新锁定流程的首个动作序号
$script:DegradedNoRollback = $false  # true = rc=2 锁态不可判定：不 Restore/不 Hide

# ---- 期望台数钉住（消除"静默假防护"）------------------------------------------------
# 缺陷：期望台数 N 曾经取成"台账条目数"，某一轮枚举漏掉 1 台时 N 跟着变小 -> 5/5 也判"完整"。
# 现在 -Start 时调 inputlock.ps1 -ListJson 钉住候选台数并落盘 todesk-privacy.expected.json，
# 此后每轮完整性校验都用这个钉住值；运行中候选集合变了也不许降低 N（取 max(钉住, 当前)）。
$script:PinnedExpected   = 0        # 钉住的候选台数（0 = 未钉住 -> 退回旧行为并 WARN）
$script:PinnedHash       = ''       # 钉住时候选集合的哈希（instanceId|class|mechanism 排序后 SHA256）
$script:PinnedAt         = ''
$script:PinDrift         = $false   # 运行中候选集合发生变化
$script:CandidateNow      = 0       # 最近一次探测到的当前候选台数
$script:CandidateHashNow  = ''
$script:EffectiveExpected = 0       # 漂移时取 max(钉住, 当前)
$script:LastCandidateProbe = $null  # 候选探测节流用（Get-PnpDevice ~700ms，不能每轮都跑）
$script:UnpinnedWarned    = $false

# ---- 渐进锁定（stage）--------------------------------------------------------------
# idle/unknown --controlled x1..(n-1)--> veil（只上覆盖层，绝不碰键鼠）
#              --controlled x n--------> full（inputlock -Apply 真正禁用设备）
$script:ControlledStreak = 0        # 窗口内 controlled 轮数（由 ControlledHits 滑动窗口派生，不再"连续清零"）
$script:ControlledHits   = New-Object System.Collections.Generic.List[datetime]   # 每轮 controlled 的时间戳
$script:MaxControlledWindow = 0     # 演练期间窗口内轮数的峰值（报告用）
$script:LockStage        = ''       # '' | 'veil' | 'full'
$script:StageHistory     = @()      # 演练/排障用：每次 stage 变化的记录
# ---- 锁定迟滞（hold）----------------------------------------------------------------
# 锚点 = 最后一次 controlled 的时刻；只有 hold 判定用它（见 Get-LogicNow / Test-HoldLock）。
$script:LastControlledAt = $null
$script:HoldCount        = 0        # 累计"被迟滞拦住"的轮数（-Simulate 报告用）
$script:HoldCountUnknown = 0        # 其中 session_unknown 档
$script:HoldCountIdle    = 0        # 其中 idle 档
$script:SimClockBase     = $null    # $null = 用真实时钟；-Simulate @elapsed=N 时启用模拟时钟
$script:SimElapsedSec    = 0.0

# ---- degraded 的用户可见性（status.json + 通知）----------------------------------
$script:DegradedActive   = $false   # true = 处于 degraded 且"恢复通知"还没发（保证只弹一次）
$script:LastNotify       = ''
$script:PartialLock      = $false   # 本次 locked 是否由 -AllowPartialLock 容忍而来
$script:PartialMissing   = @()
# 模拟态（仅在 -Simulate 下使用；真实模式下所有探测都走真实产物）
$script:SimOverlay        = $false
$script:SimLedger         = $false
$script:SimApplyRc        = $null
$script:SimRestoreRc      = $null
$script:SimQueryRc        = $null
# 模拟台账：候选总数（期望台数）与其中"确实被禁用"的台数
$script:SimCandidateTotal = 6
$script:SimDisabledCount  = 0
$script:SimQueryCountFix  = $null   # @querycount=N：伪造"实际只有 N 台被禁用"
$script:SimLedgerTotal    = $null   # @ledgertotal=N：伪造"台账里只有 N 条记录"（= 某次枚举漏掉一台）
$script:SimKbdClass      = 0        # @kbdclass=N：最后 N 台按 class='Keyboard'（键盘封锁层）建模
$script:SimHookDead       = $false   # @hook=dead：伪造"台账有钩子记录但钩子进程已死"
# 覆盖层 Job Object（KILL_ON_JOB_CLOSE）：守护进程消失时由内核回收覆盖层
$script:JobHandle         = [IntPtr]::Zero
$script:JobKillOnClose    = $false
# detector 调用方式：inproc（默认，同进程）| child（-DetectorIsolation，外部进程）
$script:DetectorMode      = if ($DetectorIsolation) { 'child' } else { 'inproc' }

# ---------------------------------------------------------------- 日志（2MB 轮转）
function Invoke-LogRotation {
    try {
        if (-not (Test-Path -LiteralPath $LogFile)) { return }
        $len = (Get-Item -LiteralPath $LogFile -ErrorAction Stop).Length
        if ($len -le $LogRotateBytes) { return }
        $rot = $LogFile + '.1'
        if (Test-Path -LiteralPath $rot) { Remove-Item -LiteralPath $rot -Force -ErrorAction SilentlyContinue }
        Move-Item -LiteralPath $LogFile -Destination $rot -Force -ErrorAction Stop
    }
    catch { }
}

function Write-TPLog {
    param([string]$Message, [string]$Level = 'INFO')
    Invoke-LogRotation
    $v = if ([string]::IsNullOrEmpty($script:LastVerdict)) { '-' } else { $script:LastVerdict }
    $line = '{0} [{1}] state={2} verdict={3} :: {4}' -f `
        (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Level, $script:State, $v, $Message
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding utf8 } catch { }
    try { Write-Host $line } catch { }
}

# ---------------------------------------------------------------- 进程/外部调用辅助
# stage 变化记录：既进日志，也进 -Simulate 的时间线摘要
function Add-StageHistory {
    param([string]$To, [string]$Why)
    $script:LockStage = $To
    $rec = [pscustomobject]@{ Step = $script:StepLabel; Stage = $To; Why = $Why; At = (Get-Date).ToString('HH:mm:ss') }
    $script:StageHistory += $rec
    Write-TPLog ("STAGE 变化 -> {0}（{1}）step={2}" -f $To, $Why, $(if ($script:StepLabel) { $script:StepLabel } else { '-' })) 'INFO'
    return $rec
}

# ---------------------------------------------------------------- 锁定迟滞（hold）
# 只有 hold 判定用这个时钟：-Simulate 下 @elapsed=<秒> 推进模拟时钟（否则一帧就跑完，20s 窗口无法证明）。
function Get-LogicNow {
    if ($null -ne $script:SimClockBase) { return $script:SimClockBase.AddSeconds([double]$script:SimElapsedSec) }
    return (Get-Date)
}

# 距最后一次 controlled 是否仍在指定窗口内（窗口内 = 不许解锁）。
# 两档共用这一个判定，只是窗口长度不同：
#   session_unknown（会话进行中/没人输入）-> -HoldLockSec（默认 20s，吃掉停顿）
#   idle（会话已结束）                    -> -HoldIdleSec（默认 3s，只吃瞬时抖动）
function Test-HoldLock {
    param([int]$WindowSec, [string]$Tier = '')
    $res = [pscustomobject]@{ Enabled = ($WindowSec -gt 0); Active = $false; RemainSec = 0; ElapsedSec = -1; WindowSec = [int]$WindowSec; Tier = $Tier }
    if (-not $res.Enabled) { return $res }
    if ($null -eq $script:LastControlledAt) { return $res }
    $el = ((Get-LogicNow) - [datetime]$script:LastControlledAt).TotalSeconds
    if ($el -lt 0) { $el = 0 }
    $res.ElapsedSec = [int][Math]::Floor($el)
    $rem = [double]$WindowSec - $el
    if ($rem -gt 0) {
        $res.Active = $true
        $res.RemainSec = [int][Math]::Ceiling($rem)
    }
    return $res
}

function Write-HoldLog {
    param($Hold, [string]$Verdict, [string]$Origin)
    if ($Hold.Tier -eq 'idle') { $script:HoldCountIdle++ } else { $script:HoldCountUnknown++ }
    $script:HoldCount++
    $tierText = if ($Hold.Tier -eq 'idle') { 'idle 档' } else { 'session_unknown 档' }
    Write-TPLog ("HOLD[{0}] 保持锁定：距最后 controlled 还有 {1}s（窗口 {2}s，verdict={3}，已过 {4}s，{5}）：不解锁、不撤覆盖层、不 Restore" -f `
            $tierText, $Hold.RemainSec, $Hold.WindowSec, $Verdict, $Hold.ElapsedSec, $Origin) 'INFO'
    Write-Host ("      [HOLD] {0} 保持锁定：距最后 controlled 还有 {1}s（窗口 {2}s）" -f $tierText, $Hold.RemainSec, $Hold.WindowSec) -ForegroundColor Yellow
}

# ---------------------------------------------------------------- controlled 滑动时间窗
# 门槛不再数"连续几轮"：真人打字是断续的（敲一下、停两秒），1.5s 轮询下"连续 3 轮 = 4.5s 不停输入"
# 几乎凑不满（真机 11:07 就是这么永远回到第 1 次的）。
# 现在每轮 controlled 记一个时间戳，只数"最近 -ConfirmWindowSec 秒内的轮数"：
#   - 非 controlled（session_unknown / idle / local_control）【不清零】，只靠窗口自然过期；
#   - 这样"断断续续的输入"能累加，"几秒内零星几次误报"也照样会累加（见报告里的残余风险）。
function Update-ControlledWindow {
    $now = Get-LogicNow
    $expired = @()
    foreach ($t in $script:ControlledHits) {
        if (($now - $t).TotalSeconds -gt [double]$ConfirmWindowSec) { $expired += $t }
    }
    foreach ($t in $expired) { [void]$script:ControlledHits.Remove($t) }
    $script:ControlledStreak = $script:ControlledHits.Count
    if ($script:ControlledStreak -gt $script:MaxControlledWindow) { $script:MaxControlledWindow = $script:ControlledStreak }
    return $script:ControlledStreak
}

function Add-ControlledHit {
    $now = Get-LogicNow
    $script:ControlledHits.Add([datetime]$now)
    $script:LastControlledAt = $now
    return (Update-ControlledWindow)
}

function Get-PwshExe {
    $p = ''
    try { $p = (Get-Process -Id $PID).Path } catch { }
    if ($p -and (Test-Path -LiteralPath $p) -and ([IO.Path]::GetFileName($p) -match '^(pwsh|powershell)\.exe$')) { return $p }
    return 'pwsh.exe'
}
# 以子进程方式跑一个脚本并强制超时（detector 超时/动作超时都走这里）
function Invoke-ChildScript {
    param(
        [string]$ScriptPath,
        [string[]]$ScriptArgs = @(),
        [int]$TimeoutSec = 180
    )
    $exe = Get-PwshExe
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $exe
    foreach ($a in (@('-NoProfile', '-NoLogo', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath) + $ScriptArgs)) {
        $psi.ArgumentList.Add([string]$a)
    }
    $psi.UseShellExecute        = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.CreateNoWindow         = $true

    $proc = [System.Diagnostics.Process]::Start($psi)
    $tOut = $proc.StandardOutput.ReadToEndAsync()
    $tErr = $proc.StandardError.ReadToEndAsync()
    $exited = $proc.WaitForExit([int]($TimeoutSec * 1000))
    if (-not $exited) {
        try { $proc.Kill($true) } catch { }
        try { [void]$proc.WaitForExit(3000) } catch { }
        $partial = ''
        try { if ($tOut.Wait(1000)) { $partial = $tOut.Result } } catch { }
        return [pscustomobject]@{ TimedOut = $true; ExitCode = -9; StdOut = $partial; StdErr = '' }
    }
    try { [void]$tOut.Wait(5000) } catch { }
    try { [void]$tErr.Wait(5000) } catch { }
    $out = ''
    $err = ''
    try { $out = $tOut.Result } catch { }
    try { $err = $tErr.Result } catch { }
    return [pscustomobject]@{ TimedOut = $false; ExitCode = $proc.ExitCode; StdOut = $out; StdErr = $err }
}

# 守护自身进程（用于 -Stop 校验与 -Status 统计）
function Get-GuardProcessList {
    Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object {
            $_.CommandLine -and
            ($_.CommandLine -match 'todesk-privacy\.ps1') -and
            ($_.CommandLine -match '(?<![\w-])-Start(\s|$)')
        }
}

# 命令行哈希：用于"PID 被复用"与"命令行被改写"的双重识别
function Get-CmdLineHash {
    param([string]$Text)
    try {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $bytes = [Text.Encoding]::UTF8.GetBytes([string]$Text)
        return ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
    }
    catch { return '' }
}

# 取一个进程的身份三元组（PID / 启动时间 / 命令行哈希）
function Get-ProcessIdentity {
    param([int]$ProcessId)
    $p = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction SilentlyContinue
    if (-not $p) { return $null }
    $start = $null
    try { $start = (Get-Process -Id $ProcessId -ErrorAction Stop).StartTime } catch { }
    return [pscustomobject]@{
        Pid         = [int]$ProcessId
        Name        = [string]$p.Name
        CommandLine = [string]$p.CommandLine
        StartTime   = $start
        CmdHash     = (Get-CmdLineHash ([string]$p.CommandLine))
    }
}

function Get-ProcStartTime {
    param([int]$ProcessId)
    try { return (Get-Process -Id $ProcessId -ErrorAction Stop).StartTime } catch { return $null }
}

function Write-GuardPidFile {
    $id = Get-ProcessIdentity -ProcessId $PID
    if ($null -eq $id) { return }
    $obj = [ordered]@{
        pid         = $PID
        startTime   = $(if ($id.StartTime) { $id.StartTime.ToString('o') } else { $null })
        cmdHash     = $id.CmdHash
        commandLine = $id.CommandLine
        startedAt   = (Get-Date).ToString('o')
        script      = 'todesk-privacy.ps1'
        version     = 1
    }
    try { Set-Content -LiteralPath $GuardPidFile -Value ($obj | ConvertTo-Json -Compress) -Encoding utf8 }
    catch { Write-TPLog ("写 pid 文件失败：{0}（-Stop 将退化为命令行匹配）" -f $_.Exception.Message) 'WARN' }
}

function Read-GuardPidFile {
    if (-not (Test-Path -LiteralPath $GuardPidFile)) { return $null }
    try { $raw = Get-Content -LiteralPath $GuardPidFile -Raw -ErrorAction Stop } catch { return $null }
    try { $o = $raw | ConvertFrom-Json -ErrorAction Stop } catch { return $null }
    if ($null -eq $o -or $null -eq $o.PSObject.Properties['pid']) { return $null }
    return $o
}

function Remove-GuardPidFile {
    try {
        if (Test-Path -LiteralPath $GuardPidFile) { Remove-Item -LiteralPath $GuardPidFile -Force -ErrorAction Stop }
    }
    catch { }
}

# pid 文件核对：进程存活 + 是 pwsh + 命令行哈希一致 + 启动时间一致（±2s）
function Test-GuardPidMatch {
    param($Rec)
    if ($null -eq $Rec) { return [pscustomobject]@{ Ok = $false; Why = '无 pid 记录'; Identity = $null } }
    $id = Get-ProcessIdentity -ProcessId ([int]$Rec.pid)
    if ($null -eq $id) { return [pscustomobject]@{ Ok = $false; Why = ("pid={0} 已不存在（stale pid 文件）" -f $Rec.pid); Identity = $null } }
    if ($id.Name -notmatch '^(pwsh|powershell)\.exe$') {
        return [pscustomobject]@{ Ok = $false; Why = ("pid={0} 不是 pwsh（name={1}）" -f $Rec.pid, $id.Name); Identity = $id }
    }
    if ($Rec.cmdHash -and $id.CmdHash -ne [string]$Rec.cmdHash) {
        return [pscustomobject]@{ Ok = $false; Why = ("pid={0} 命令行哈希不一致（PID 被复用或命令行不同）" -f $Rec.pid); Identity = $id }
    }
    if ($Rec.startTime) {
        try {
            $want = [datetime]::Parse([string]$Rec.startTime)
            if ($null -eq $id.StartTime) { return [pscustomobject]@{ Ok = $false; Why = ("pid={0} 取不到启动时间（无法核对）" -f $Rec.pid); Identity = $id } }
            if ([math]::Abs(($id.StartTime - $want).TotalSeconds) -gt 2) {
                return [pscustomobject]@{ Ok = $false; Why = ("pid={0} 启动时间不一致（记录 {1:HH:mm:ss} / 实际 {2:HH:mm:ss}，PID 被复用）" -f $Rec.pid, $want, $id.StartTime); Identity = $id }
            }
        }
        catch { }
    }
    return [pscustomobject]@{ Ok = $true; Why = ''; Identity = $id }
}

# 覆盖层存活判定：pid 文件 + 进程名 + 命令行三重校验
function Get-OverlayInfo {
    $info = [pscustomobject]@{ Alive = $false; Pid = 0; Detail = 'overlay.pid 不存在'; Command = '' }
    if ($script:SimMode) { $info.Alive = $script:SimOverlay; $info.Detail = '模拟态'; return $info }
    if (-not (Test-Path -LiteralPath $OverlayPidFile)) { return $info }
    $raw = ''
    try { $raw = Get-Content -LiteralPath $OverlayPidFile -Raw -ErrorAction SilentlyContinue } catch { }
    $txt = if ($null -ne $raw) { ([string]$raw).Trim() } else { '' }
    $targetPid = 0
    if (-not [int]::TryParse($txt, [ref]$targetPid)) { $info.Detail = "overlay.pid 内容非法: '$txt'"; return $info }
    $p = Get-CimInstance Win32_Process -Filter "ProcessId=$targetPid" -ErrorAction SilentlyContinue
    if (-not $p) { $info.Pid = $targetPid; $info.Detail = "pid=$targetPid 已不存在（stale pid 文件）"; return $info }
    $info.Pid = $targetPid
    $info.Command = [string]$p.CommandLine
    if ($p.Name -notmatch '^(pwsh|powershell)\.exe$') { $info.Detail = "pid=$targetPid 不是 pwsh（name=$($p.Name)）"; return $info }
    if ($p.CommandLine -notmatch '(?<![\w-])overlay\.ps1') { $info.Detail = "pid=$targetPid 命令行不含 overlay.ps1"; return $info }
    $info.Alive = $true
    $info.Detail = "pid=$targetPid 存活（overlay.ps1）"
    return $info
}

# ---------------------------------------------------------------- 锁态唯一权威：inputlock.ps1 -Query
# 只读单行 JSON，退出码 0=锁定 / 1=未锁定 / 2=台账空或损坏或读失败。不写台账、不写日志。
# 同进程调用（~120ms）：inputlock 末尾的 exit 在 PS7 里只结束它自己的脚本作用域，
# 不会带走本守护（已实测：函数内 + 循环内调用均存活，$LASTEXITCODE 正确）。
function Get-QueryState {
    $res = [pscustomobject]@{
        Rc = 2; Locked = $false; Count = 0; OwnerPid = 0; OwnerAlive = $false
        OwnerSource = ''; Error = ''; Raw = ''
        # 真实锁定面：台账条目（= Apply 时枚举的候选集合）与逐条实况
        Devices = @(); Total = 0; DisabledCount = 0; ErrorStatusCount = 0
        # 键盘封锁层（inputlock ≥2：键盘改由用户态 LL 钩子封锁，PnP 会被 OS 拒绝）
        KeyboardLocked = $false; HookPresent = $false; HookAlive = $false; HookPolicy = ''
    }

    if ($script:SimMode) {
        # 台账条目数（Apply 时枚举的候选集合）默认 = 候选总数；@ledgertotal=N 可让它更小，
        # 用来复现"枚举漏掉一台"这一本轮要修掉的缺陷
        $total = if ($null -ne $script:SimLedgerTotal) { [int]$script:SimLedgerTotal } else { [int]$script:SimCandidateTotal }
        if ($total -lt 0) { $total = 0 }
        $present = [bool]$script:SimLedger
        $disabled = [int]$script:SimDisabledCount
        # @querycount=N：无论 Apply 声称什么，-Query 看到的就是"N 台真的被禁用"
        if ($null -ne $script:SimQueryCountFix) {
            $present = $true
            $disabled = [int]$script:SimQueryCountFix
        }
        if ($disabled -gt $total) { $disabled = $total }
        if ($disabled -lt 0) { $disabled = 0 }

        $rc = if ($null -ne $script:SimQueryRc) { [int]$script:SimQueryRc } else { if ($present) { 0 } else { 1 } }
        if (@(0, 1, 2) -notcontains $rc) { $rc = 2 }
        $res.Rc          = $rc
        $res.Locked      = ($rc -eq 0)
        $res.Count       = if ($rc -eq 0) { $total } else { 0 }
        $res.OwnerPid    = if ($rc -eq 0) { $PID } else { 0 }
        $res.OwnerAlive  = ($rc -eq 0)
        $res.OwnerSource = if ($rc -eq 0) { 'sim' } else { '' }
        $res.Error       = if ($rc -eq 2) { '模拟：台账为空/损坏/读取失败' } else { '' }
        $res.Raw         = 'sim'
        if ($rc -eq 0 -or $rc -eq 2) {
            $devs = @()
            $kbdFrom = $total - [int]$script:SimKbdClass + 1     # 最后 SimKbdClass 台 = 键盘
            for ($i = 1; $i -le $total; $i++) {
                $off = ($i -le $disabled)
                $isKbd = ([int]$script:SimKbdClass -gt 0 -and $i -ge $kbdFrom)
                $devs += [pscustomobject]@{
                    instanceId = ("SIM\DEV{0:D2}" -f $i)
                    class      = $(if ($isKbd) { 'Keyboard' } else { 'Mouse' })
                    disabled   = $off
                    # 键盘类走 LL 钩子：台账写 disabled=true，但 PnP Status 保持 OK（真实机实测如此，
                    # 否则模拟出来的形状和真实机器不一致，测不出规则(6)那类误判）
                    status     = $(if ($isKbd) { 'OK' } elseif ($off) { 'Error' } else { 'OK' })
                    pending    = $true
                    restored   = $false
                }
            }
            # 键盘面：台账里有键盘条目时，钩子活着才算"键盘已封锁"
            $hasKbd = ([int]$script:SimKbdClass -gt 0)
            $res.HookPresent = ($hasKbd -or [bool]$script:SimHookDead)
            $res.HookAlive = ($hasKbd -and -not [bool]$script:SimHookDead)
            $res.KeyboardLocked = $res.HookAlive
            $res.Devices = $devs
            $res.Total   = $total
            $res.DisabledCount = $disabled
            $res.ErrorStatusCount = $disabled
        }
        return $res
    }

    if (-not (Test-Path -LiteralPath $InputLockScript)) {
        $res.Error = ("inputlock.ps1 缺失：{0}" -f $InputLockScript)
        return $res
    }

    $items = @()
    $code = 0
    $prevPref = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        # 注意：绝不能在这里写 `$LASTEXITCODE = 0` —— 那会在本函数作用域里造一个局部副本，
        # 遮蔽全局自动变量，之后读到的永远是 0（实测踩过：导致 Query 恒判"已锁定"、跳过 -Apply）。
        $items = @(& $InputLockScript -Query 2>&1)
        $code = [int]$LASTEXITCODE
    }
    catch {
        $res.Error = ("调用 -Query 抛异常：{0}" -f $_.Exception.Message)
        return $res
    }
    finally { $ErrorActionPreference = $prevPref }

    # 从后往前挑"能解析成对象且带 locked 字段"的那一行（忽略可能的 stderr 噪声）
    $obj = $null
    $json = ''
    for ($i = $items.Count - 1; $i -ge 0; $i--) {
        $s = ''
        try { $s = ([string]$items[$i]).Trim() } catch { continue }
        if (-not $s.StartsWith('{')) { continue }
        $o = $null
        try { $o = $s | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($null -eq $o) { continue }
        if ($null -eq $o.PSObject.Properties['locked']) { continue }
        $obj = $o; $json = $s; break
    }
    $res.Raw = $json
    if ($null -eq $obj) {
        $res.Rc = 2
        $res.Error = ("-Query 未输出可解析 JSON（退出码 {0}）" -f $code)
        return $res
    }
    if (@(0, 1, 2) -notcontains $code) {
        $res.Error = ("-Query 退出码非法（{0}）-> 按 2 处理" -f $code)
        $code = 2
    }
    $res.Rc      = $code
    $res.Locked  = [bool]$obj.locked
    try { $res.Count = [int]$obj.count } catch { }
    try { if ($null -ne $obj.ownerPid) { $res.OwnerPid = [int]$obj.ownerPid } } catch { }
    try { $res.OwnerAlive = [bool]$obj.ownerAlive } catch { }
    try { if ($obj.ownerSource) { $res.OwnerSource = [string]$obj.ownerSource } } catch { }
    try { if ($obj.error) { $res.Error = [string]$obj.error } } catch { }

    # 逐条展开 devices[]：disabled（台账声称已禁用）/ status（实况）/ pending（未恢复）
    $devs = @()
    $disabledN = 0
    $errN = 0
    foreach ($d in @($obj.devices)) {
        if ($null -eq $d) { continue }
        $off = $false
        try { $off = [bool]$d.disabled } catch { }
        $st = ''
        try { if ($null -ne $d.status) { $st = [string]$d.status } } catch { }
        if ($off) { $disabledN++ }
        if ($st -eq 'Error') { $errN++ }
        $cls = ''
        try { if ($null -ne $d.class) { $cls = [string]$d.class } } catch { }
        $devs += [pscustomobject]@{
            instanceId = [string]$d.instanceId
            class      = $cls
            disabled   = $off
            status     = $st
            pending    = $(try { [bool]$d.pending } catch { $true })
            restored   = $(try { [bool]$d.restored } catch { $false })
        }
    }
    # 键盘封锁层：台账写着锁了不算数，只有钩子进程活着才算数（与 inputlock -Query 同语义）
    try { if ($null -ne $obj.PSObject.Properties['keyboardLocked']) { $res.KeyboardLocked = [bool]$obj.keyboardLocked } } catch { }
    try {
        if ($null -ne $obj.PSObject.Properties['hook'] -and $null -ne $obj.hook) {
            $res.HookPresent = $true
            if ($null -ne $obj.hook.PSObject.Properties['alive']) { $res.HookAlive = [bool]$obj.hook.alive }
            if ($null -ne $obj.hook.PSObject.Properties['policy'] -and $null -ne $obj.hook.policy) { $res.HookPolicy = [string]$obj.hook.policy }
        }
    } catch { }
    $res.Devices = $devs
    $res.Total = $devs.Count
    $res.DisabledCount = $disabledN
    $res.ErrorStatusCount = $errN
    return $res
}

function Format-QueryState {
    param($Q)
    switch ($Q.Rc) {
        0 { return ("rc=0 locked={0} count={1} ownerPid={2} ownerAlive={3} ownerSource={4} keyboardLocked={5}" -f `
                    $Q.Locked, $Q.Count, $Q.OwnerPid, $Q.OwnerAlive, $(if ($Q.OwnerSource) { $Q.OwnerSource } else { '-' }), $Q.KeyboardLocked) }
        1 { return 'rc=1 locked=false（无未恢复记录）' }
        default { return ("rc=2 异常：{0}" -f $(if ($Q.Error) { $Q.Error } else { '(无 error 字段)' })) }
    }
}

# ---------------------------------------------------------------- 候选集合 / 期望台数钉住
# 哈希口径：把候选按 instanceId 排序，取 "instanceId|class|mechanism" 三要素（+PnP/KeyboardHook 归属），
# 逐行拼接后 SHA256。这三样正好决定"锁定面长什么样"：插拔一台键鼠、某台设备的封锁层归类变了，
# 哈希都会变；friendlyName 这类展示字段故意不计入（改个显示名不该让钉住值失效）。
function Get-CandidateHash {
    param($Candidates)
    $lines = @()
    foreach ($c in @($Candidates)) {
        if ($null -eq $c) { continue }
        $lines += ('{0}|{1}|{2}' -f [string]$c.instanceId, [string]$c.class, [string]$c.mechanism)
    }
    $text = (@($lines | Sort-Object) -join "`n")
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text)) } finally { $sha.Dispose() }
    return (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
}

function New-SimCandidateSet {
    param([int]$Total, [int]$Kbd)
    $rows = @()
    for ($i = 1; $i -le $Total; $i++) {
        $isKbd = ($Kbd -gt 0 -and $i -gt ($Total - $Kbd))
        $rows += [pscustomobject]@{
            instanceId = ("SIM\DEV{0:D2}" -f $i)
            class      = $(if ($isKbd) { 'Keyboard' } else { 'Mouse' })
            mechanism  = $(if ($isKbd) { 'KeyboardHook' } else { 'PnP' })
        }
    }
    return $rows
}

# 只读探测候选集合：模拟态用建模数据；真实态调 inputlock.ps1 -ListJson（该模式不写台账/日志）
function Get-CandidateSnapshot {
    if ($script:SimMode) {
        $rows = @(New-SimCandidateSet -Total ([int]$script:SimCandidateTotal) -Kbd ([int]$script:SimKbdClass))
        return [pscustomobject]@{ Ok = $true; Count = $rows.Count; Hash = (Get-CandidateHash -Candidates $rows); Candidates = $rows; Detail = 'sim' }
    }
    if (-not (Test-Path -LiteralPath $InputLockScript)) {
        return [pscustomobject]@{ Ok = $false; Count = 0; Hash = ''; Candidates = @(); Detail = ("inputlock.ps1 缺失：{0}" -f $InputLockScript) }
    }

    $items = @()
    $code = 0
    $prevPref = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $items = @(& $InputLockScript -ListJson 2>&1)
        $code = [int]$LASTEXITCODE
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Count = 0; Hash = ''; Candidates = @(); Detail = ("调用 -ListJson 抛异常：{0}" -f $_.Exception.Message) }
    }
    finally { $ErrorActionPreference = $prevPref }

    $obj = $null
    for ($i = $items.Count - 1; $i -ge 0; $i--) {
        $s = ''
        try { $s = ([string]$items[$i]).Trim() } catch { continue }
        if (-not $s.StartsWith('{')) { continue }
        $o = $null
        try { $o = $s | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($null -eq $o) { continue }
        if ($null -eq $o.PSObject.Properties['candidateCount']) { continue }
        $obj = $o; break
    }
    if ($null -eq $obj) {
        return [pscustomobject]@{ Ok = $false; Count = 0; Hash = ''; Candidates = @(); Detail = ("-ListJson 未输出可解析 JSON（退出码 {0}）" -f $code) }
    }
    $rows = @()
    foreach ($c in @($obj.candidates)) {
        if ($null -eq $c) { continue }
        $rows += [pscustomobject]@{
            instanceId   = [string]$c.instanceId
            class        = [string]$c.class
            mechanism    = [string]$c.mechanism
            friendlyName = $(if ($null -ne $c.friendlyName) { [string]$c.friendlyName } else { '' })
        }
    }
    $cnt = $rows.Count
    try { $cnt = [int]$obj.candidateCount } catch { }
    return [pscustomobject]@{
        Ok = $true; Count = $cnt; Hash = (Get-CandidateHash -Candidates $rows); Candidates = $rows
        Detail = ("inputlock -ListJson rc={0}，{1} 台" -f $code, $cnt)
    }
}

# 把 expected.json 里的钉住值装进脚本状态（只读命令如 -Status 也需要它，
# 否则会以"未钉住"的口径去算期望台数，既发 WARN 又给出错的完整性结论）
function Import-ExpectedPin {
    if ($script:PinnedExpected -gt 0) { return $true }
    $p = Read-ExpectedPin
    if ($null -eq $p -or $p.Pinned -le 0) { return $false }
    $script:PinnedExpected    = [int]$p.Pinned
    $script:PinnedHash        = [string]$p.Hash
    $script:PinnedAt          = [string]$p.At
    $script:EffectiveExpected = [int]$p.Pinned
    return $true
}

function Read-ExpectedPin {
    if (-not (Test-Path -LiteralPath $ExpectedPinPath)) { return $null }
    try {
        $o = (Get-Content -LiteralPath $ExpectedPinPath -Raw -Encoding utf8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop)
    }
    catch { return $null }
    if ($null -eq $o -or $null -eq $o.PSObject.Properties['pinnedExpected']) { return $null }
    return [pscustomobject]@{
        Pinned = [int]$o.pinnedExpected
        Hash   = $(if ($null -ne $o.PSObject.Properties['candidateHash'] -and $null -ne $o.candidateHash) { [string]$o.candidateHash } else { '' })
        At     = $(if ($null -ne $o.PSObject.Properties['pinnedAt'] -and $null -ne $o.pinnedAt) { [string]$o.pinnedAt } else { '' })
    }
}

function Write-ExpectedPin {
    param([int]$Count, [string]$Hash, $Candidates, [string]$Source)
    if ($script:DryRunNow) {
        Write-Host ("      [PIN] DRYRUN：将钉住期望台数 {0} 台（哈希 {1}…）-> 不落盘 {2}" -f `
                $Count, $Hash.Substring(0, [Math]::Min(12, $Hash.Length)), $ExpectedPinPath) -ForegroundColor Yellow
        return $false
    }
    $obj = [ordered]@{
        pinnedExpected = $Count
        candidateHash  = $Hash
        pinnedAt       = (Get-Date).ToString('o')
        source         = $Source
        schema         = 1
        candidates     = @($Candidates)
    }
    try {
        [IO.File]::WriteAllText($ExpectedPinPath, ($obj | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding($false)))
        return $true
    }
    catch {
        Write-TPLog ("钉住值落盘失败（{0}）：{1} -> 本次仍在内存里用 {2} 台，但下次重启会退回旧行为" -f `
                $ExpectedPinPath, $_.Exception.Message, $Count) 'ERROR'
        return $false
    }
}

function Initialize-ExpectedPin {
    $snap = Get-CandidateSnapshot
    if (-not $snap.Ok) {
        $script:PinnedExpected = 0
        Write-TPLog ("期望台数钉住失败：{0} -> 退回旧行为（期望台数取台账条目数）。注意：这会让「枚举漏掉一台」重新变成静默假防护" -f $snap.Detail) 'ERROR'
        Write-Host ("  [PIN] 失败：{0}" -f $snap.Detail) -ForegroundColor Red
        Write-Host '        期望台数退回「台账条目数」（危险路径，见日志）' -ForegroundColor Red
        return $false
    }
    $script:PinnedExpected     = [int]$snap.Count
    $script:PinnedHash         = [string]$snap.Hash
    $script:PinnedAt           = (Get-Date).ToString('o')
    $script:CandidateNow       = [int]$snap.Count
    $script:CandidateHashNow   = [string]$snap.Hash
    $script:LastCandidateProbe = Get-Date
    $script:PinDrift           = $false
    $script:EffectiveExpected  = [int]$snap.Count

    $written = Write-ExpectedPin -Count $script:PinnedExpected -Hash $script:PinnedHash -Candidates $snap.Candidates -Source 'inputlock.ps1 -ListJson'
    $shortHash = $script:PinnedHash.Substring(0, [Math]::Min(16, $script:PinnedHash.Length))
    $kb = @($snap.Candidates | Where-Object { $_.mechanism -eq 'KeyboardHook' }).Count
    Write-TPLog ("期望台数已钉住：{0} 台（KeyboardHook {1} 台 + PnP {2} 台）；候选哈希={3}；采集时间={4}；落盘={5}（{6}）" -f `
            $script:PinnedExpected, $kb, ($script:PinnedExpected - $kb), $shortHash, $script:PinnedAt, `
        $(if ($written) { '成功' } else { '失败' }), $ExpectedPinPath) 'INFO'
    Write-Host ("  [PIN] 期望台数钉住 = {0} 台（候选哈希 {1}…）-> {2}" -f `
            $script:PinnedExpected, $shortHash, $(if ($written) { $ExpectedPinPath } else { '内存中（落盘失败）' })) -ForegroundColor Cyan
    return $true
}

# 运行中候选集合变化检测：节流 10s（Get-PnpDevice 本体约 700ms，不能每轮都跑）。
# 规则：哈希变了就记 WARN，并且【绝不降低 N】—— 按 max(钉住值, 当前值) 处理。
function Update-ExpectedPinDrift {
    if ($script:PinnedExpected -le 0) { return }
    $now = Get-Date
    if ($null -ne $script:LastCandidateProbe) {
        if (($now - $script:LastCandidateProbe).TotalSeconds -lt 10) { return }
    }
    $script:LastCandidateProbe = $now

    $snap = Get-CandidateSnapshot
    if (-not $snap.Ok) {
        Write-TPLog ("候选集合复检失败（已钉住的期望台数 {0} 台不受影响）：{1}" -f $script:PinnedExpected, $snap.Detail) 'WARN'
        return
    }
    $script:CandidateNow     = [int]$snap.Count
    $script:CandidateHashNow = [string]$snap.Hash

    if ($snap.Hash -eq $script:PinnedHash) {
        if ($script:PinDrift) { Write-TPLog ("候选集合已回到钉住时的形态（{0} 台，哈希一致）-> 解除漂移标记" -f $snap.Count) 'INFO' }
        $script:PinDrift = $false
        $script:EffectiveExpected = [int]$script:PinnedExpected
        return
    }

    $eff = [Math]::Max([int]$script:PinnedExpected, [int]$snap.Count)
    $wasDrift = $script:PinDrift
    $script:PinDrift = $true
    $script:EffectiveExpected = $eff
    if ($wasDrift -and $snap.Hash -eq $script:LastDriftSig) { return }   # 同一形态不重复刷 WARN
    $script:LastDriftSig = [string]$snap.Hash

    $shPinned = $script:PinnedHash.Substring(0, [Math]::Min(12, $script:PinnedHash.Length))
    $shNow = $snap.Hash.Substring(0, [Math]::Min(12, $snap.Hash.Length))
    $driftMsg = ("[WARN] 运行中候选集合发生变化：钉住 {0} 台（哈希 {1}…）-> 当前 {2} 台（哈希 {3}…）。" +
        "按规则不降低期望台数：本次完整性校验用 max(钉住 {0}, 当前 {2}) = {4} 台。" +
        "若当前台数多于钉住值（例如新插了键盘），需要重启守护重新钉住：pwsh todesk-privacy.ps1 -Stop 然后 -Start；本进程不会自动重启。")
    Write-TPLog ($driftMsg -f $script:PinnedExpected, $shPinned, $snap.Count, $shNow, $eff) 'WARN'
    Write-Host ("      [WARN] 候选集合变化：钉住 {0} 台 -> 当前 {1} 台，按 max = {2} 台校验（需重启守护才能重新钉住）" -f `
            $script:PinnedExpected, $snap.Count, $eff) -ForegroundColor Yellow
}

# ---------------------------------------------------------------- 锁定完整性（全有或全无）
# 期望台数 N 的来源优先级：-ExpectedDeviceCount 显式 > 钉住值（expected.json）
#                       > -ApplyOnly 的 1 台 > 台账条目数（未钉住时的旧行为，会 WARN）> 0（视为不完整）
function Get-ExpectedLockCount {
    param($Q)
    if ($ExpectedDeviceCount -gt 0) { return [int]$ExpectedDeviceCount }
    # -ApplyOnly 是有界验收开关：锁定面本来就是那 1 台，钉住值不适用
    if (-not [string]::IsNullOrWhiteSpace($ApplyOnly)) { return 1 }
    if ($script:PinnedExpected -gt 0) {
        if ($script:PinDrift -and $script:EffectiveExpected -gt 0) { return [int]$script:EffectiveExpected }
        return [int]$script:PinnedExpected
    }
    if ($null -ne $Q -and [int]$Q.Total -gt 0) {
        if (-not $script:UnpinnedWarned) {
            $script:UnpinnedWarned = $true
            Write-TPLog ("期望台数未钉住 -> 退回台账条目数 {0}（旧的静默假防护路径：枚举漏一台时 N 会跟着变小）" -f [int]$Q.Total) 'WARN'
        }
        return [int]$Q.Total
    }
    return 0
}

# 判定公式（全部成立才算"完整锁定"）——覆盖 inputlock 的两条封锁面：
#   面 1：指针/触摸类 = PnP 设备禁用（实况 status=='Error' 才算数）
#   面 2：键盘类      = 用户态 LL 钩子封锁（Query.keyboardLocked/hook.alive 才算数；本机禁止 PnP 禁用键盘）
#   (1) -Query 退出码 = 0
#   (2) 期望 N > 0（N = 台账条目数 = Apply 时枚举的候选集合）
#   (3) Query.count >= N 且 devices[] 条目数 >= N（台账没漏记）
#   (4) 逐台"已封锁"覆盖数 == N：某台算已封锁，当且仅当
#         a) disabled==true 且 status=='Error'（PnP 面实况确认），或
#         b) class=='Keyboard' 且 Query.keyboardLocked==true（键盘面：钩子活着）
#   (5) 台账声明了钩子（hook!=null）时，hook.alive 必须为 true（封锁层不许是"台账写了但进程已死"）
#   (6) 所有 disabled==true 的条目，status 必须为 'Error'（台账声称禁用就必须实况确认）
# 任何一条不成立 = 锁定不完整 -> 回滚成 degraded，绝不维持 locked。
# -AllowPartial k（k>0，来自 -AllowPartialLock）：末尾的"容忍"判定 —— 见函数末尾注释。
function Test-LockIntegrity {
    param($Q, [int]$Expected = -1, [int]$AllowPartial = 0)
    if ($Expected -lt 0) { $Expected = Get-ExpectedLockCount -Q $Q }

    $exp = [int]$Expected
    $act = 0; $total = 0; $count = 0; $rc = 2
    $kbdAlive = $false; $hookPresent = $false; $hookAlive = $false
    $uncovered = @()      # 未被封锁覆盖的设备
    $badPnp = @()         # 声称禁用但实况不是 Error
    if ($null -ne $Q) {
        $rc = [int]$Q.Rc
        $total = [int]$Q.Total
        $count = [int]$Q.Count
        $kbdAlive = [bool]$Q.KeyboardLocked
        $hookPresent = [bool]$Q.HookPresent
        $hookAlive = [bool]$Q.HookAlive
        foreach ($d in @($Q.Devices)) {
            if ($null -eq $d) { continue }
            $isKbd = ([string]$d.class -eq 'Keyboard')
            $pnpLocked = ([bool]$d.disabled -and [string]$d.status -eq 'Error')
            # 键盘类在本机走 LL 钩子层：台账写 Disabled=true，但设备本身从未被 PnP 禁用（Status 保持 OK 才正常）。
            # 所以"台账说禁用但实况不是 Error"这条只对 PnP 层条目成立；键盘条目的确认由 (4b)+（5）负责。
            # 实测依据：真实全量锁定 Apply rc=0、已封锁 6/6 台，却被这条误判成 badPnp 2 台（两把键盘）→ 永远 degraded。
            if ([bool]$d.disabled -and [string]$d.status -ne 'Error' -and -not $isKbd) {
                $badPnp += ("{0}[{1}]" -f $d.instanceId, $(if ($d.status) { $d.status } else { '?' }))
            }
            if ($pnpLocked -or ($isKbd -and $kbdAlive)) { $act++ }
            else {
                $how = if ([bool]$d.disabled) { ("disabled=true 但 status={0}" -f $d.status) }
                       elseif ($isKbd) { '键盘钩子未生效' }
                       else { ("未禁用（disabled=false, status={0}）" -f $d.status) }
                $uncovered += ("{0}[{1}]{2}" -f $d.instanceId, $d.class, $how)
            }
        }
    }

    $reasons = @()
    if ($null -eq $Q) { $reasons += 'Query 无结果' }
    elseif ($rc -ne 0) { $reasons += ("Query rc={0}（未锁定/不可判定）" -f $rc) }
    if ($exp -le 0) { $reasons += '期望台数为 0（台账无条目/候选集合未知）' }
    if ($exp -gt 0 -and $count -lt $exp) { $reasons += ("Query.count={0} < 期望 {1}" -f $count, $exp) }
    if ($exp -gt 0 -and $total -lt $exp) { $reasons += ("台账条目 {0} < 期望 {1}" -f $total, $exp) }
    if ($act -ne $exp) { $reasons += ("已封锁 {0} 台 != 期望 {1} 台" -f $act, $exp) }
    if ($badPnp.Count -gt 0) {
        $reasons += ("台账声称已禁用但实况不是 Error 的 {0} 台：{1}" -f $badPnp.Count, ((@($badPnp | Select-Object -First 5)) -join '; '))
    }
    if ($hookPresent -and -not $hookAlive) { $reasons += '键盘封锁层声明存在但钩子进程已死（keyboardLocked=false）' }
    if ($uncovered.Count -gt 0) {
        $reasons += ("未被封锁覆盖 {0} 台：{1}" -f $uncovered.Count, ((@($uncovered | Select-Object -First 5)) -join '; '))
    }

    # ---- 缺失清单（给 WARN 与 status.json 用）：先列"确实没被封锁的设备"，
    #      再补一条"台账条数本身不够"的合成项（那种情况连 instanceId 都拿不到）。
    $missing = @()
    foreach ($u in $uncovered) { $missing += [string]$u }
    $shortBy = [Math]::Max(0, $exp - $total)
    if ($shortBy -gt 0) {
        $missing += ("(台账缺少 {0} 条记录：期望 {1} 台，台账仅 {2} 条，缺的这台无法给出 instanceId)" -f $shortBy, $exp, $total)
    }

    # ---- 容忍开关（-AllowPartialLock k）：严格判定不成立时，若"已封锁 >= N-k"仍可判 locked。
    #      护栏（缺一不可成立）：Query rc=0、N>0、没有"声称禁用但实况不是 Error"的坏条目、
    #      键盘封锁层没有"声明存在但钩子已死"。缺口 >= k+1 时照样 degraded。
    $partial = $false
    if ($reasons.Count -gt 0 -and $AllowPartial -gt 0 -and $exp -gt 0 -and $rc -eq 0 -and $badPnp.Count -eq 0 `
            -and -not ($hookPresent -and -not $hookAlive) -and $act -ge ($exp - $AllowPartial)) {
        $partial = $true
    }
    if ($partial -and $missing.Count -eq 0) { $missing += ("(实际 {0} 台 < 期望 {1} 台，缺口 {2} 台，具体设备未解析出来)" -f $act, $exp, ($exp - $act)) }

    return [pscustomobject]@{
        Complete   = ($reasons.Count -eq 0 -or $partial)
        Partial    = $partial
        AllowPartial = [int]$AllowPartial
        Missing    = $missing
        Expected   = $exp
        Disabled   = $act          # 实际"已封锁覆盖"的台数（PnP 实况 + 键盘钩子）
        PnpLocked  = $(if ($null -ne $Q) { [int]$Q.DisabledCount } else { 0 })
        Total      = $total
        Count      = $count
        Rc         = $rc
        KbdLocked  = $kbdAlive
        HookAlive  = $hookAlive
        Uncovered  = $uncovered
        BadStatus  = $badPnp
        Reasons    = $reasons
    }
}

# 容忍开关生效时的统一 WARN 出口（缺哪几台必须写进日志，不能只标个 partial 就算完）
function Write-PartialWarning {
    param($Chk, [string]$Where)
    if ($null -eq $Chk -or -not $Chk.Partial) { return }
    $miss = @($Chk.Missing)
    Write-TPLog ("[WARN] 容忍开关生效（-AllowPartialLock {0}）：期望 {1} 台，实际已封锁 {2} 台，缺口 {3} 台；" -f `
            $Chk.AllowPartial, $Chk.Expected, $Chk.Disabled, ($Chk.Expected - $Chk.Disabled)) 'WARN'
    foreach ($m in @($miss | Select-Object -First 10)) { Write-TPLog ("[WARN]   缺少封锁的设备：{0}" -f $m) 'WARN' }
    Write-TPLog ("[WARN] 位置={0}；本状态标 partialLock=true（严格模式 -AllowPartialLock 0 下这里是 degraded）" -f $Where) 'WARN'
    Write-Host ("      [WARN] 容忍开关生效：缺口 {0} 台（{1}）" -f ($Chk.Expected - $Chk.Disabled), ((@($miss | Select-Object -First 3)) -join '; ')) -ForegroundColor Yellow
}

# 只读观测也进时间线：便于举证 "Show -> Apply -> Query(校验) -> Restore -> Hide"
function Add-CheckRecord {
    param([string]$Command, [string]$Reason, [string]$Result)
    $rec = Add-ActionRecord -Name 'query-check' -Command $Command -Reason $Reason
    $msg = "      [ACT#{0}] CHECK   {1}   (reason={2}) -> {3}" -f $rec.Seq, $Command, $Reason, $Result
    try { Write-Host $msg -ForegroundColor DarkCyan } catch { }
    Write-TPLog ("完整性校验#{0} {1} (reason={2}) -> {3}" -f $rec.Seq, $Command, $Reason, $Result) 'ACTION'
    return $rec
}

# ---------------------------------------------------------------- 覆盖层 Job Object（守护猝死兜底）
# overlay.ps1 自身没有"父进程消失就退出"的逻辑（不改上游），所以由内核兜底：
# 覆盖层进程被登记进一个带 JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE 的 Job。
# 本守护进程一旦消失（含 Stop-Process -Force），最后一个 Job 句柄随之关闭 -> 系统直接回收覆盖层，
# 屏幕不会永久黑住。守护进程自然退出时同样回收（-Stop 已先 -Hide）。
function Initialize-OverlayJob {
    if ($script:JobHandle -ne [IntPtr]::Zero) { return $true }
    $cs = @'
using System;
using System.Runtime.InteropServices;

namespace TpJob {
    [StructLayout(LayoutKind.Sequential)]
    public struct IO_COUNTERS {
        public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
        public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct JOBOBJECT_BASIC_LIMIT_INFORMATION {
        public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass, SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit, JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed, PeakJobMemoryUsed;
    }
    public static class Native {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string lpName);
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool SetInformationJobObject(IntPtr hJob, int infoClass, IntPtr lpInfo, int cbInfoLen);
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);
    }
}
'@
    try {
        if (-not ('TpJob.Native' -as [type])) { Add-Type -TypeDefinition $cs -Language CSharp -ErrorAction Stop }
        $h = [TpJob.Native]::CreateJobObject([IntPtr]::Zero, $null)
        if ($h -eq [IntPtr]::Zero) { throw ("CreateJobObject 失败（err={0}）" -f [Runtime.InteropServices.Marshal]::GetLastWin32Error()) }
        $basic = [TpJob.JOBOBJECT_BASIC_LIMIT_INFORMATION]::new()
        $basic.LimitFlags = 0x2000          # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        $info = [TpJob.JOBOBJECT_EXTENDED_LIMIT_INFORMATION]::new()
        $info.BasicLimitInformation = $basic
        $len = [Runtime.InteropServices.Marshal]::SizeOf([type]('TpJob.JOBOBJECT_EXTENDED_LIMIT_INFORMATION'))
        $buf = [Runtime.InteropServices.Marshal]::AllocHGlobal($len)
        try {
            [Runtime.InteropServices.Marshal]::StructureToPtr($info, $buf, $false)
            if (-not [TpJob.Native]::SetInformationJobObject($h, 9, $buf, $len)) {
                throw ("SetInformationJobObject 失败（err={0}）" -f [Runtime.InteropServices.Marshal]::GetLastWin32Error())
            }
        }
        finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($buf) }
        $script:JobHandle = $h
        $script:JobKillOnClose = $true
        Write-TPLog '覆盖层兜底 Job 已建立（KILL_ON_JOB_CLOSE）' 'INFO'
        return $true
    }
    catch {
        $script:JobKillOnClose = $false
        Write-TPLog ("覆盖层兜底 Job 建立失败（守护被硬杀后覆盖层不会自动回收）：{0}" -f $_.Exception.Message) 'WARN'
        return $false
    }
}

function Register-OverlayInJob {
    param($Proc)
    if (-not $script:JobKillOnClose -or $null -eq $Proc) { return $false }
    try {
        if (-not [TpJob.Native]::AssignProcessToJobObject($script:JobHandle, $Proc.Handle)) {
            throw ("AssignProcessToJobObject 失败（err={0}）" -f [Runtime.InteropServices.Marshal]::GetLastWin32Error())
        }
        return $true
    }
    catch {
        Write-TPLog ("覆盖层未能登记进 Job（守护被硬杀后覆盖层不会自动回收）：{0}" -f $_.Exception.Message) 'WARN'
        return $false
    }
}

# ---------------------------------------------------------------- 动作记录（时间线）
function Add-ActionRecord {
    param([string]$Name, [string]$Command, [string]$Reason)
    $script:ActionSeq++
    $rec = [pscustomobject]@{
        Seq     = $script:ActionSeq
        Step    = $script:StepLabel
        Name    = $Name
        Command = $Command
        Reason  = $Reason
        DryRun  = [bool]$script:DryRunNow
    }
    $script:Actions.Add($rec)
    return $rec
}

function Write-DryAction {
    param([string]$Name, [string]$Command, [string]$Reason, [string]$Assume = '')
    $rec = Add-ActionRecord -Name $Name -Command $Command -Reason $Reason
    $tail = if ($Assume) { "  [$Assume]" } else { '' }
    $msg = "      [ACT#{0}] DRYRUN  {1}   (reason={2}){3}" -f $rec.Seq, $Command, $Reason, $tail
    try { Write-Host $msg -ForegroundColor Yellow } catch { }
    Write-TPLog ("DRYRUN 动作#{0} {1} (reason={2}){3}" -f $rec.Seq, $Command, $Reason, $tail) 'ACTION'
}

# ---------------------------------------------------------------- 用户可见性：status.json + 通知
# degraded 不能只写日志（用户不看日志）。这里固定三级回退，并且把"实际走了哪一级"如实记下来：
#   1) Windows.UI.Notifications Toast（PS7 需要显式加载 WinRT 类型；AUMID 用已注册的 Windows PowerShell 那条）
#   2) System.Windows.Forms.NotifyIcon 气泡
#   3) msg.exe 广播 -> 4) 桌面「防窥屏状态.txt」
# 注意：脚本侧只能证明"调用成功/抛了什么异常"，无法证明通知中心真的把它渲染出来了 —— 日志里按这个口径写。
function Send-StatusNotification {
    param([string]$Title, [string]$Body)
    $tries = @()
    $esc = { param($s) [System.Security.SecurityElement]::Escape([string]$s) }

    # ---- 1) Toast（PowerShell 7 已移除 WinRT 投影：两条加载路径都试一遍，失败原因如实入日志）
    try {
        try { $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] }
        catch {
            $tries += ("Toast 路径A（ContentType=WindowsRuntime 直接加载）失败：{0}" -f $_.Exception.Message)
            Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction Stop
            $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        }
        $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $xml = "<toast><visual><binding template=`"ToastGeneric`"><text>{0}</text><text>{1}</text></binding></visual></toast>" -f `
            (& $esc $Title), (& $esc $Body)
        $doc = [Windows.Data.Xml.Dom.XmlDocument]::new()
        $doc.LoadXml($xml)
        $toast = [Windows.UI.Notifications.ToastNotification]::new($doc)
        $aumid = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        $notifier = [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($aumid)
        $notifier.Show($toast)
        return [pscustomobject]@{
            Channel = 'Toast'; Ok = $true; Tries = @($tries)
            Detail  = ("ToastNotificationManager.Show() 调用返回、无异常（AUMID={0}）；脚本侧无法证明通知中心真的渲染了它" -f $aumid)
        }
    }
    catch {
        $tries += ("Toast 异常 {0}: {1}" -f $_.Exception.GetType().Name, $_.Exception.Message)
    }

    # ---- 2) NotifyIcon 气泡
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $ni = New-Object System.Windows.Forms.NotifyIcon
        try {
            Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
            $ni.Icon = [System.Drawing.SystemIcons]::Warning
        }
        catch { $tries += ("NotifyIcon 图标设置跳过：{0}" -f $_.Exception.Message) }
        $ni.Visible = $true
        $ni.ShowBalloonTip(5000, $Title, $Body, [System.Windows.Forms.ToolTipIcon]::Warning)
        Start-Sleep -Milliseconds 1200
        $ni.Visible = $false
        $ni.Dispose()
        return [pscustomobject]@{
            Channel = 'NotifyIcon'; Ok = $true; Tries = @($tries)
            Detail  = 'ShowBalloonTip(5000) 调用成功并已 Dispose（是否真被系统展示取决于「通知」设置/专注助手）'
        }
    }
    catch {
        $tries += ("NotifyIcon 异常 {0}: {1}" -f $_.Exception.GetType().Name, $_.Exception.Message)
        try { if ($null -ne $ni) { $ni.Dispose() } } catch { }
    }

    # ---- 3) msg.exe 广播
    try {
        $mp = Start-Process -FilePath 'msg.exe' -ArgumentList @('*', '/time:120', ("{0} :: {1}" -f $Title, $Body)) `
            -PassThru -WindowStyle Hidden -ErrorAction Stop
        $null = $mp.WaitForExit(5000)
        $mrc = $mp.ExitCode
        if ($mrc -eq 0) {
            return [pscustomobject]@{ Channel = 'msg.exe'; Ok = $true; Tries = @($tries); Detail = 'msg.exe * 广播退出码 0' }
        }
        $tries += ("msg.exe 退出码 {0}" -f $mrc)
    }
    catch { $tries += ("msg.exe 异常 {0}: {1}" -f $_.Exception.GetType().Name, $_.Exception.Message) }

    # ---- 4) 桌面文本文件（最后兜底：至少用户回到桌面时看得见）
    try {
        $desk = [Environment]::GetFolderPath('Desktop')
        if ([string]::IsNullOrWhiteSpace($desk)) { $desk = $ScriptDir }
        $fp = Join-Path $desk '防窥屏状态.txt'
        $line = '[{0}] {1} :: {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Title, $Body
        Add-Content -LiteralPath $fp -Value $line -Encoding utf8
        return [pscustomobject]@{ Channel = 'File'; Ok = $true; Tries = @($tries); Detail = ("已追加到 {0}" -f $fp) }
    }
    catch { $tries += ("桌面文本兜底异常：{0}" -f $_.Exception.Message) }

    return [pscustomobject]@{ Channel = 'None'; Ok = $false; Tries = @($tries); Detail = '四级通知链路全部失败（详见 tries）' }
}

# status.json：degraded / 恢复 / 每次状态提交都同步一次（用户与排障者都能直接读）
function Write-StatusFile {
    param([string]$State, [string]$Reason, [int]$Expected = -1, [int]$Actual = -1, [string]$Notify = '')
    $now = Get-Date
    $remain = 0
    $untilText = ''
    if ($null -ne $script:DegradedUntil) {
        $remain = [Math]::Max(0, [int](($script:DegradedUntil - $now).TotalSeconds))
        $untilText = $script:DegradedUntil.ToString('o')
    }
    if ($Expected -lt 0) { $Expected = [int]$script:DegradedExpected }
    if ($Actual -lt 0) { $Actual = [int]$script:DegradedActual }

    # 两档迟滞的剩余秒数（会话进行中 vs 会话已结束，窗口长度不同）
    $holdSuNow = Test-HoldLock -WindowSec $HoldLockSec -Tier 'session_unknown'
    $holdIdNow = Test-HoldLock -WindowSec $HoldIdleSec -Tier 'idle'

    $obj = [ordered]@{
        schema           = 1
        state            = $State
        stage            = [string]$script:LockStage
        reason           = [string]$Reason
        at               = $now.ToString('o')
        pid              = $PID
        expected         = [int]$Expected
        actual           = [int]$Actual
        backoffSec       = [int]$DegradedBackoffSec
        backoffRemainSec = $remain
        backoffUntil     = $untilText
        partialLock      = [bool]$script:PartialLock
        missing          = @($script:PartialMissing)
        allowPartialLock = [int]$AllowPartialLock
        confirmStreak    = [int]$ConfirmStreak
        confirmWindowSec = [int]$ConfirmWindowSec
        veilAtStreak     = [int]$VeilAtStreak
        controlledStreak = [int]$script:ControlledStreak
        holdLockSec      = [int]$HoldLockSec
        holdIdleSec      = [int]$HoldIdleSec
        lastControlledAt = $(if ($null -ne $script:LastControlledAt) { ([datetime]$script:LastControlledAt).ToString('o') } else { '' })
        holdRemainSec    = [int]$holdSuNow.RemainSec
        holdActive       = [bool]$holdSuNow.Active
        holdIdleRemainSec = [int]$holdIdNow.RemainSec
        holdIdleActive   = [bool]$holdIdNow.Active
        pinned           = [ordered]@{
            expected     = [int]$script:PinnedExpected
            hash         = [string]$script:PinnedHash
            pinnedAt     = [string]$script:PinnedAt
            drift        = [bool]$script:PinDrift
            candidateNow = [int]$script:CandidateNow
            effective    = [int]$script:EffectiveExpected
        }
        ledger           = $LedgerPath
        ledgerExists     = (Test-Path -LiteralPath $LedgerPath)
        notifyChannel    = [string]$Notify
        file             = $StatusJsonPath
    }
    try {
        if (-not (Test-Path -LiteralPath $StatusDir)) { [void](New-Item -ItemType Directory -Path $StatusDir -Force -ErrorAction Stop) }
        [IO.File]::WriteAllText($StatusJsonPath, ($obj | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding($false)))
        Write-TPLog ("status.json 已写：state={0} stage={1} expected={2} actual={3} partialLock={4} missing={5} -> {6}" -f `
                $State, $script:LockStage, $Expected, $Actual, $script:PartialLock, @($script:PartialMissing).Count, $StatusJsonPath) 'INFO'
        return $true
    }
    catch {
        Write-TPLog ("status.json 写入失败（{0}）：{1} -> degraded 的用户可见性只剩通知与日志" -f $StatusJsonPath, $_.Exception.Message) 'ERROR'
        return $false
    }
}

# ---------------------------------------------------------------- 三个外部动作
function Invoke-OverlayShow {
    param([string]$Reason)
    $cmd = 'overlay.ps1 -Show'
    if ($script:DryRunNow) {
        Write-DryAction -Name 'overlay -Show' -Command $cmd -Reason $Reason
        $script:SimOverlay = $true
        return 'dryrun'
    }
    if (-not (Test-Path -LiteralPath $OverlayScript)) {
        Write-TPLog ("overlay.ps1 缺失：{0}" -f $OverlayScript) 'ERROR'
        return 'missing'
    }
    $rec = Add-ActionRecord -Name 'overlay -Show' -Command $cmd -Reason $Reason
    Write-TPLog ("起覆盖层（动作#{0}，reason={1}）：{2} -Show" -f $rec.Seq, $Reason, $OverlayScript) 'ACTION'
    $exe = Get-PwshExe
    $argLine = '-NoProfile -NoLogo -ExecutionPolicy Bypass -File "{0}" -Show' -f $OverlayScript
    try { $p = Start-Process -FilePath $exe -ArgumentList $argLine -PassThru -WindowStyle Hidden }
    catch { Write-TPLog ("覆盖层启动失败：{0}" -f $_.Exception.Message) 'ERROR'; return 'failed' }

    # 立刻把覆盖层登记进 Job：本守护一死（含 -Force 硬杀），覆盖层由内核回收，屏幕不会永久黑住
    if (Register-OverlayInJob -Proc $p) { Write-TPLog ("覆盖层已登记进 Job（pid={0}）：守护猝死时由系统回收" -f $p.Id) 'INFO' }

    $deadline = (Get-Date).AddSeconds($OverlayReadyTimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 300
        if ((Get-OverlayInfo).Alive) {
            Write-TPLog ("覆盖层就绪 pid={0}" -f $p.Id) 'ACTION'
            return 'shown'
        }
        if ($p.HasExited) {
            $code = $p.ExitCode
            if ($code -eq 2) { Write-TPLog 'overlay -Show 退出码 2：已有实例持有 Mutex -> 视为已在运行' 'WARN'; return 'already-running' }
            Write-TPLog ("overlay -Show 提前退出，退出码 {0}" -f $code) 'ERROR'
            return 'failed'
        }
    }
    Write-TPLog ("覆盖层 {0}s 内未就绪（pid={1}）" -f $OverlayReadyTimeoutSec, $p.Id) 'ERROR'
    return 'timeout'
}

function Invoke-OverlayHide {
    param([string]$Reason)
    $cmd = 'overlay.ps1 -Hide'
    if ($script:DryRunNow) {
        Write-DryAction -Name 'overlay -Hide' -Command $cmd -Reason $Reason
        $script:SimOverlay = $false
        return 0
    }
    if (-not (Test-Path -LiteralPath $OverlayScript)) { Write-TPLog ("overlay.ps1 缺失：{0}" -f $OverlayScript) 'ERROR'; return 1 }
    $rec = Add-ActionRecord -Name 'overlay -Hide' -Command $cmd -Reason $Reason
    Write-TPLog ("撤覆盖层（动作#{0}，reason={1}）" -f $rec.Seq, $Reason) 'ACTION'
    $r = Invoke-ChildScript -ScriptPath $OverlayScript -ScriptArgs @('-Hide') -TimeoutSec 60
    foreach ($ln in @(($r.StdOut -split "`r?`n") | Where-Object { $_ -ne '' } | Select-Object -Last 6)) { Write-TPLog ("  hide> " + $ln) 'ACTION' }
    Write-TPLog ("overlay -Hide 退出码 {0}" -f $r.ExitCode) 'ACTION'
    return $r.ExitCode
}

# -Apply 的对外命令形态：显式 -OwnerPid <本守护 PID>（不给 -NoWatchdog）
# 有 -OwnerPid 时 inputlock 会拉起它自带的 watchdog.ps1 监视本守护：守护被硬杀后 ~3.4s 内自动 -Restore。
function Get-ApplyArgList {
    $a = @('-Apply', '-OwnerPid', [string]$PID)
    if (-not [string]::IsNullOrWhiteSpace($ApplyOnly)) { $a += @('-Only', $ApplyOnly) }
    return $a
}

function Get-ApplyCommandText {
    $parts = @('inputlock.ps1', '-Apply', '-OwnerPid', [string]$PID)
    if (-not [string]::IsNullOrWhiteSpace($ApplyOnly)) { $parts += @('-Only', ("'{0}'" -f $ApplyOnly)) }
    return ($parts -join ' ')
}

function Invoke-InputApply {
    param([string]$Reason)
    $cmd = Get-ApplyCommandText
    if ($script:DryRunNow) {
        $rc = if ($null -ne $script:SimApplyRc) { [int]$script:SimApplyRc } else { 0 }
        $assume = "假设退出码 $rc"
        switch ($rc) {
            0 { $script:SimLedger = $true;  $script:SimDisabledCount = $script:SimCandidateTotal }
            3 { $script:SimLedger = $true;  $script:SimDisabledCount = $script:SimCandidateTotal; $assume += '（已有台账→视为已锁，RE-TRY-LATER）' }
            5 {
                # 部分失败的真实形状：鼠标类禁用成功、2 把物理键盘"不支持" -> 台账 6 条，只禁掉 4 台
                $script:SimLedger = $true
                $script:SimDisabledCount = [Math]::Max(0, $script:SimCandidateTotal - 2)
                $assume += '（部分失败：鼠标类成功、2 把物理键盘"不支持"）'
            }
            default { $script:SimLedger = $false; $script:SimDisabledCount = 0 }
        }
        Write-DryAction -Name 'inputlock -Apply' -Command $cmd -Reason $Reason -Assume $assume
        return $rc
    }
    if (-not (Test-Path -LiteralPath $InputLockScript)) { Write-TPLog ("inputlock.ps1 缺失：{0}" -f $InputLockScript) 'ERROR'; return 1 }
    $rec = Add-ActionRecord -Name 'inputlock -Apply' -Command $cmd -Reason $Reason
    Write-TPLog ("禁用本地物理键鼠（动作#{0}，reason={1}）：{2}" -f $rec.Seq, $Reason, $cmd) 'ACTION'
    # 绝不能加 -NoWatchdog：本守护（$PID）就是 owner，inputlock 的 watchdog 负责"守护一死就恢复设备"。
    $r = Invoke-ChildScript -ScriptPath $InputLockScript -ScriptArgs (Get-ApplyArgList) -TimeoutSec 240
    foreach ($ln in @(($r.StdOut -split "`r?`n") | Where-Object { $_ -ne '' } | Select-Object -Last 8)) { Write-TPLog ("  apply> " + $ln) 'ACTION' }
    Write-TPLog ("inputlock -Apply 退出码 {0}" -f $r.ExitCode) 'ACTION'
    return $r.ExitCode
}

function Invoke-InputRestore {
    param([string]$Reason)
    $cmd = 'inputlock.ps1 -Restore'
    if ($script:DryRunNow) {
        $rc = if ($null -ne $script:SimRestoreRc) { [int]$script:SimRestoreRc } else { 0 }
        Write-DryAction -Name 'inputlock -Restore' -Command $cmd -Reason $Reason -Assume "假设退出码 $rc"
        if ($rc -eq 0) { $script:SimLedger = $false; $script:SimDisabledCount = 0 }
        return $rc
    }
    if (-not (Test-Path -LiteralPath $InputLockScript)) { Write-TPLog ("inputlock.ps1 缺失：{0}" -f $InputLockScript) 'ERROR'; return 1 }
    $rec = Add-ActionRecord -Name 'inputlock -Restore' -Command $cmd -Reason $Reason
    Write-TPLog ("恢复本地物理键鼠（动作#{0}，reason={1}）" -f $rec.Seq, $Reason) 'ACTION'
    $r = Invoke-ChildScript -ScriptPath $InputLockScript -ScriptArgs @('-Restore') -TimeoutSec 240
    foreach ($ln in @(($r.StdOut -split "`r?`n") | Where-Object { $_ -ne '' } | Select-Object -Last 8)) { Write-TPLog ("  restore> " + $ln) 'ACTION' }
    Write-TPLog ("inputlock -Restore 退出码 {0}" -f $r.ExitCode) 'ACTION'
    return $r.ExitCode
}

# inputlock -Apply 退出码语义
function Resolve-ApplyOutcome {
    param([int]$Rc)
    switch ($Rc) {
        0       { return 'locked' }
        3       { return 're-try-later' }   # 台账已有未恢复记录 = 已锁 或 需稍后重试，不算失败
        2       { return 'bad-args' }
        4       { return 'no-candidates' }
        5       { return 'partial' }
        default { return 'failed' }
    }
}

function Invoke-ApplyGuarded {
    param([string]$Reason)
    if ($script:NextApplyAttempt -and (Get-Date) -lt $script:NextApplyAttempt) {
        $left = [int](($script:NextApplyAttempt - (Get-Date)).TotalSeconds) + 1
        Write-TPLog ("Apply 退避中（剩余 {0}s），本轮不重试" -f $left) 'WARN'
        return [pscustomobject]@{ Outcome = 'backoff'; Rc = $null }
    }
    $rc = [int](Invoke-InputApply -Reason $Reason)
    $outcome = Resolve-ApplyOutcome -Rc $rc
    switch ($outcome) {
        'locked' {
            Write-TPLog 'inputlock 已禁用设备（rc=0）' 'INFO'
            $script:NextApplyAttempt = $null
        }
        're-try-later' {
            Write-TPLog 'inputlock -Apply 返回 3（台账已有未恢复记录）-> RE-TRY-LATER：视为已锁或需稍后重试，本轮不计失败、不打退避，下一轮轮询再试' 'WARN'
            $script:NextApplyAttempt = $null
        }
        default {
            # 非 0 且非 3：锁定不成（部分失败/无候选/参数错），绝不能当成 locked
            Write-TPLog ("inputlock -Apply 失败 outcome={0} rc={1} -> 交由完整性校验决定回滚（不以 locked 结论收场）" -f $outcome, $rc) 'ERROR'
            $script:NextApplyAttempt = $null
        }
    }
    return [pscustomobject]@{ Outcome = $outcome; Rc = $rc }
}

# ---------------------------------------------------------------- 渐进锁定 stage=veil
# 第 V..n-1 次窗口内累计 controlled（V=-VeilAtStreak，n=-ConfirmStreak）：只上覆盖层，绝不碰键鼠
# （state=veil，对外表述 locked(stage=veil)）。第 1..V-1 次连覆盖层都不上（见 Invoke-Transition）。
# 动机：detector 的残余风险是「本机注入型输入 + 真会话结构 + 用户 15s 未碰键鼠」仍可能判 controlled；
#       为一次误判就把用户的屏幕黑掉或把键鼠锁死代价太高 —— 先什么都不做，连续成立 V 次才遮挡、n 次才动设备。
# veil 阶段出现 idle / local_control 立即撤覆盖层（用户一动手就还屏）。
function Enter-Veil {
    param([int]$Streak, [string]$Origin)
    $ov = Get-OverlayInfo
    if ($ov.Alive) {
        Write-TPLog ("veil：覆盖层已在运行（{0}）-> 跳过 -Show" -f $ov.Detail) 'INFO'
    }
    else {
        Write-TPLog ("veil：起覆盖层（窗口内累计 controlled {0}/{1}，已达遮挡门槛 -VeilAtStreak {2} 但未到确认次数 -> 不动任何设备）" -f `
                $Streak, $ConfirmStreak, $VeilAtStreak) 'ACTION'
        [void](Invoke-OverlayShow -Reason ("veil/{0}" -f $Origin))
    }
    $script:State = 'veil'
    [void](Add-StageHistory -To 'veil' -Why ("窗口内累计 controlled {0}/{1}，只上覆盖层" -f $Streak, $ConfirmStreak))
    if ($null -eq $script:LockedAt) { $script:LockedAt = Get-Date }
    $script:OverlayRespawn = 0
    $script:PartialLock = $false
    $script:PartialMissing = @()
    Write-TPLog ("STAGE=veil 渐进锁定第 {0}/{1} 次确认：仅覆盖层（键鼠未锁，随时可撤）" -f $Streak, $ConfirmStreak) 'INFO'
    Write-Host ("      [STAGE] locked(stage=veil)  窗口内累计 {0}/{1} 次确认 —— 只上覆盖层，未动设备" -f $Streak, $ConfirmStreak) -ForegroundColor Magenta
    [void](Write-StatusFile -State 'veil' -Expected 0 -Actual 0 `
            -Reason ("渐进锁定第 {0}/{1} 次确认：仅覆盖层，未锁键鼠" -f $Streak, $ConfirmStreak))
}

# 撤 veil：用户一动手（idle/local_control）立刻还屏
function Exit-Veil {
    param([string]$Reason)
    [void](Invoke-OverlayHide -Reason ("veil-exit/{0}" -f $Reason))
    $script:State = 'idle'
    [void](Add-StageHistory -To '' -Why ("veil 撤销：{0}" -f $Reason))
    $script:LockedAt = $null
    $script:OverlayRespawn = 0
    Write-TPLog ("veil -> idle（{0}）：覆盖层已撤，键鼠从未被动过" -f $Reason) 'INFO'
    Write-Host ("      [STAGE] veil -> idle（{0}）：覆盖层已撤，键鼠从未被锁" -f $Reason) -ForegroundColor Magenta
    [void](Write-StatusFile -State 'idle' -Expected 0 -Actual 0 -Reason ("veil 撤销：{0}" -f $Reason))
}

# 退出 degraded 的收尾：status.json 改回正常态 + 只弹一次「已恢复」通知
function Exit-DegradedRecovered {
    param([string]$To, [string]$Reason, [int]$Expected = 0, [int]$Actual = 0)
    if (-not $script:DegradedActive) { return }
    $script:DegradedActive = $false
    $script:DegradedUntil = $null
    Write-TPLog ("degraded 已退出（-> {0}，{1}）：{2}" -f $To, $Reason, $(if ($Expected -gt 0) { "期望 $Expected 台 / 已封锁 $Actual 台" } else { '无锁定面' })) 'INFO'
    $body = switch ($To) {
        'locked' { ("防窥屏已恢复正常：锁定完整（期望 {0} 台 / 已封锁 {1} 台）" -f $Expected, $Actual) }
        default  { '防窥屏已恢复正常：会话结束，锁定已解除，设备已全部恢复' }
    }
    $nv = Send-StatusNotification -Title '防窥屏已恢复' -Body $body
    Write-TPLog ("用户通知（恢复）：通道={0} 结果={1} 详情={2}；尝试链={3}" -f `
            $nv.Channel, $(if ($nv.Ok) { '成功' } else { '失败' }), $nv.Detail, (@($nv.Tries) -join ' | ')) `
        $(if ($nv.Ok) { 'WARN' } else { 'ERROR' })
    Write-Host ("      [NOTIFY] 恢复通知 -> {0}" -f $nv.Channel) -ForegroundColor Yellow
    [void](Write-StatusFile -State $To -Reason ('已恢复：' + $Reason) -Expected $Expected -Actual $Actual -Notify $nv.Channel)
}

# ---------------------------------------------------------------- degraded：锁定不完整 -> 全量回滚
# 固定顺序：inputlock -Restore（失败也继续）-> overlay -Hide -> state=degraded -> ERROR 日志 -> 退避
function Enter-Degraded {
    param(
        [string]$Detail,          # 失败原因（人工可读）
        [int]$Expected = 0,
        [int]$Actual = 0,
        [string]$ApplyRc = '',    # 'rc=5' 或 ''（未发生 Apply）
        [string]$Source = '',
        # rc=2（锁态不可判定）专用：既有契约要求"不删台账、不擅自动作" -> 不 Restore、不 Hide
        [switch]$NoRollback
    )
    $now = Get-Date
    $until = $now.AddSeconds($DegradedBackoffSec)
    $script:DegradedAt       = $now
    $script:DegradedUntil    = $until
    $script:DegradedExpected = $Expected
    $script:DegradedActual   = $Actual
    $script:DegradedApplyRc  = $ApplyRc
    $script:DegradedReason   = $Detail

    $rcText = if ($ApplyRc) { "Apply $ApplyRc" } else { '未发生 Apply' }
    $script:DegradedNoRollback = [bool]$NoRollback

    if ($NoRollback) {
        Write-TPLog ("DEGRADED 锁定不完整：期望 {0} 台，实际 {1} 台（{2}）；原因={3}；来源={4} -> 锁态不可判定：按契约不删台账、不 Restore、不撤覆盖层、不动设备，只降级并退避" -f `
                $Expected, $Actual, $rcText, $Detail, $(if ($Source) { $Source } else { '-' })) 'ERROR'
    }
    else {
        Write-TPLog ("DEGRADED 锁定不完整：期望 {0} 台，实际 {1} 台（{2}）；原因={3}；来源={4} -> 开始回滚（顺序固定：inputlock -Restore -> overlay -Hide）" -f `
                $Expected, $Actual, $rcText, $Detail, $(if ($Source) { $Source } else { '-' })) 'ERROR'

        $rrc = Invoke-InputRestore -Reason 'degraded-rollback'
        if ($rrc -ne 0) {
            Write-TPLog ("回滚：inputlock -Restore 失败 rc={0} -> 按固定顺序继续下一步（撤覆盖层），但台账可能残留，需人工核对 {1}" -f $rrc, $LedgerPath) 'ERROR'
        }
        else { Write-TPLog '回滚：设备已恢复（Restore rc=0，台账已清）' 'INFO' }

        $hrc = Invoke-OverlayHide -Reason 'degraded-rollback'
        if ($hrc -ne 0) { Write-TPLog ("回滚：overlay -Hide 退出码 {0}（覆盖层可能残留，请核对）" -f $hrc) 'ERROR' }
    }

    $script:State = 'degraded'
    $script:LockedAt = $null
    $script:NonControlled = 0
    $script:OverlayRespawn = 0
    $script:LockStage = ''
    $script:PartialLock = $false
    $script:PartialMissing = @()
    $what = if ($NoRollback) { '未动设备/未撤覆盖层（锁态不可判定，需人工核对台账）' } else { '已回滚（Restore->Hide）' }
    Write-TPLog ("DEGRADED 已定级：期望 {0} 台，实际 {1} 台，{2}；{3}s 内不再尝试锁定（至 {4:HH:mm:ss}），此期间即使 detector 报 controlled 也保持 degraded" -f `
            $Expected, $Actual, $what, $DegradedBackoffSec, $until) 'ERROR'

    # ---- 对用户可见（需求 C）：不能只写日志
    $script:DegradedActive = $true
    $body = if ($NoRollback) {
        ("防窥屏状态不可判定：Query rc=2（{0}）。按契约未动设备、未撤覆盖层，{1} 秒后重试；请人工核对 {2}" -f $Detail, $DegradedBackoffSec, $LedgerPath)
    }
    elseif ($Actual -gt 0 -or $Expected -gt 0) {
        ("防窥屏未生效：锁定不完整（期望 {0} 实际 {1}），已回滚，{2} 秒后重试" -f $Expected, $Actual, $DegradedBackoffSec)
    }
    else {
        ("防窥屏未生效：{0}；已回滚，{1} 秒后重试" -f $Detail, $DegradedBackoffSec)
    }
    $nv = Send-StatusNotification -Title '防窥屏未生效' -Body $body
    $script:LastNotify = $nv.Channel
    Write-TPLog ("用户通知（degraded）：通道={0} 结果={1}；详情={2}；尝试链={3}" -f `
            $nv.Channel, $(if ($nv.Ok) { '成功' } else { '失败' }), $nv.Detail, (@($nv.Tries) -join ' | ')) `
        $(if ($nv.Ok) { 'WARN' } else { 'ERROR' })
    Write-Host ("      [NOTIFY] {0} -> {1}" -f $nv.Channel, $nv.Detail) -ForegroundColor Yellow
    Write-Host ("      [NOTIFY] 文案：{0}" -f $body) -ForegroundColor Yellow
    [void](Write-StatusFile -State 'degraded' -Reason $Detail -Expected $Expected -Actual $Actual -Notify $nv.Channel)
}

# ---------------------------------------------------------------- 状态迁移
function Enter-Lock {
    param([string]$Reason)
    $prev = $script:State
    Write-TPLog ("ENTER LOCK begin（{0}）：本流程只在【全有或全无】完整性校验通过后才把 state 置 locked" -f $Reason) 'INFO'
    # 进锁定流程前先复检候选集合：插了新键盘就必须让期望台数跟着上去（而不是维持旧值）
    Update-ExpectedPinDrift

    # 1) 覆盖层（视觉层先上：它是可独立验证的一层）
    $ov = Get-OverlayInfo
    if (-not $ov.Alive) {
        [void](Invoke-OverlayShow -Reason 'enter-lock')
    }
    else {
        Write-TPLog ("覆盖层已在运行（{0}）-> 跳过 -Show" -f $ov.Detail) 'INFO'
    }

    # 2) 锁态判定 + 建立锁
    $q = Get-QueryState
    $applyRcText = ''
    if ($q.Rc -eq 1) {
        Write-TPLog ("Query：{0} -> 未锁定，执行 -Apply 建立锁" -f (Format-QueryState -Q $q)) 'INFO'
        $ar = Invoke-ApplyGuarded -Reason 'enter-lock'
        if ($ar.Outcome -eq 'backoff') {
            # 不能宣称 locked：本轮没建立锁
            $script:State = $prev
            Write-TPLog 'ENTER LOCK 中止：Apply 仍在退避窗口内，本轮不宣称锁定（state 保持原状）' 'WARN'
            return
        }
        $applyRcText = ("rc={0}" -f $ar.Rc)
        if ($ar.Outcome -ne 'locked' -and $ar.Outcome -ne 're-try-later') {
            Write-TPLog ("Apply 非 0 退出码（rc={0}，outcome={1}）-> 不进入 locked，立即走完整性校验再决定回滚" -f $ar.Rc, $ar.Outcome) 'ERROR'
        }
    }
    elseif ($q.Rc -eq 0) {
        Write-TPLog ("Query：{0} -> 已是锁态，跳过 -Apply（幂等）" -f (Format-QueryState -Q $q)) 'INFO'
        $script:SimLedger = $true
    }
    else {
        # rc=2：台账为空/损坏/读失败 —— 既有契约：不删台账、不擅自 -Apply、不动设备。
        # 但也绝不能宣称 locked：锁态不可判定就是不可判定。
        Write-TPLog ("Query：{0} -> 台账异常：不删台账、不擅自 -Apply、不动设备（{1}）" -f (Format-QueryState -Q $q), $LedgerPath) 'ERROR'
        $exp0 = Get-ExpectedLockCount -Q $q
        Enter-Degraded -Detail ("锁态不可判定：Query rc=2（{0}）" -f $(if ($q.Error) { $q.Error } else { '台账为空/损坏/读取失败' })) `
            -Expected $exp0 -Actual 0 -ApplyRc '' -Source ("enter-lock/" + $Reason) -NoRollback
        return
    }

    # 3) 必须校验真实锁定面（不信任 Apply 的自我宣称）
    $q2 = Get-QueryState
    $exp = Get-ExpectedLockCount -Q $q2
    $chk = Test-LockIntegrity -Q $q2 -Expected $exp -AllowPartial $AllowPartialLock
    $chkText = if ($chk.Complete) {
        ("PASS 期望 {0} 台 = 已封锁 {1} 台（PnP 实况 {2} + 键盘钩子 {3}），台账 {4} 条{5}" -f `
                $chk.Expected, $chk.Disabled, $chk.PnpLocked, $(if ($chk.KbdLocked) { '存活' } else { '未生效' }), $chk.Total, `
            $(if ($chk.Partial) { ("（容忍开关 -AllowPartialLock {0}：缺口 {1} 台）" -f $chk.AllowPartial, ($chk.Expected - $chk.Disabled)) } else { '' }))
    }
    else {
        ("FAIL 期望 {0} 台，实际 {1} 台 <- {2}" -f $chk.Expected, $chk.Disabled, ($chk.Reasons -join '；'))
    }
    [void](Add-CheckRecord -Command 'inputlock.ps1 -Query (锁定完整性校验)' -Reason 'lock-verify' -Result $chkText)

    if (-not $chk.Complete) {
        Write-TPLog ("锁定不完整：期望 {0} 台，实际 {1} 台（{2}）；判定不成立 -> 回滚" -f `
                $chk.Expected, $chk.Disabled, $(if ($applyRcText) { $applyRcText } else { '未发生 Apply' })) 'ERROR'
        Enter-Degraded -Detail ($chk.Reasons -join '；') -Expected $chk.Expected -Actual $chk.Disabled `
            -ApplyRc $applyRcText -Source ("enter-lock/" + $Reason)
        return
    }

    # 4) 校验通过才提交 locked
    $script:State = 'locked'
    $script:LockedAt = Get-Date
    $script:NonControlled = 0
    $script:OverlayRespawn = 0
    $script:DegradedUntil = $null
    [void](Add-StageHistory -To 'full' -Why ("第 {0} 次确认 -> Apply 设备" -f $script:ControlledStreak))
    $script:PartialLock = [bool]$chk.Partial
    $script:PartialMissing = @($chk.Missing)
    Write-TPLog ("ENTER LOCKED（{0}）：完整性校验 PASS（已封锁 {1}/{2} 台：PnP 实况 {3} 台 + 键盘钩子 {4}）；STAGE=full" -f `
            $Reason, $chk.Disabled, $chk.Expected, $chk.PnpLocked, $(if ($chk.KbdLocked) { '存活' } else { '未生效' })) 'INFO'
    Write-Host ("      [STAGE] locked(stage=full)  第 {0} 次确认 -> 已 Apply 设备（{1}/{2} 台）" -f `
            $script:ControlledStreak, $chk.Disabled, $chk.Expected) -ForegroundColor Green

    # 容忍开关：缺口必须留下 WARN + 缺失清单，并写进 status.json（partialLock=true）
    if ($chk.Partial) {
        Write-PartialWarning -Chk $chk -Where ("enter-lock/" + $Reason)
        Write-TPLog ("partialLock=true：期望 {0} 台，实际 {1} 台，缺口 {2} 台；缺失清单 {3}" -f `
                $chk.Expected, $chk.Disabled, ($chk.Expected - $chk.Disabled), ((@($chk.Missing)) -join ' ; ')) 'WARN'
    }
    else {
        Write-TPLog 'partialLock=false：严格模式判定完整（缺口 0 台）' 'INFO'
    }

    if ($script:DegradedActive) { Exit-DegradedRecovered -To 'locked' -Reason '重新锁定成功' -Expected $chk.Expected -Actual $chk.Disabled }
    else { [void](Write-StatusFile -State 'locked' -Reason ('完整性校验通过（' + $Reason + '）') -Expected $chk.Expected -Actual $chk.Disabled) }
}

function Exit-Lock {
    param([string]$Reason)
    Write-TPLog ("EXIT LOCKED begin（{0}）：顺序 = 先 Restore 设备，再撤覆盖层" -f $Reason) 'INFO'

    $rrc = Invoke-InputRestore -Reason 'unlock'
    if ($rrc -ne 0) {
        Write-TPLog ("设备恢复失败 rc={0} -> 暂不撤覆盖层（否则用户既拿不回键鼠又看不到提示），本轮不解锁，下次轮询重试" -f $rrc) 'ERROR'
        return $false
    }

    [void](Invoke-OverlayHide -Reason 'unlock')
    $script:State = 'idle'
    $script:LockedAt = $null
    $script:NonControlled = 0
    $script:OverlayRespawn = 0
    $script:LockStage = ''
    $script:PartialLock = $false
    $script:PartialMissing = @()
    Write-TPLog 'UNLOCKED done（设备已恢复 -> 覆盖层已撤）' 'INFO'
    [void](Write-StatusFile -State 'idle' -Expected 0 -Actual 0 -Reason ('解锁完成（' + $Reason + '）'))
    return $true
}

function Invoke-LockedHealth {
    Update-ExpectedPinDrift

    # 1) 覆盖层还在不在
    if (-not (Get-OverlayInfo).Alive) {
        if ($script:OverlayRespawn -lt $MaxOverlayRespawn) {
            $script:OverlayRespawn++
            Write-TPLog ("自愈：锁定期间覆盖层消失 -> 重新 -Show（第 {0}/{1} 次）" -f $script:OverlayRespawn, $MaxOverlayRespawn) 'WARN'
            [void](Invoke-OverlayShow -Reason 'self-heal-respawn')
        }
        else {
            Write-TPLog ("自愈放弃：覆盖层已连续 {0} 次重拉失败（保持 locked，等待 -Stop/-Uninstall 处理）" -f $MaxOverlayRespawn) 'ERROR'
        }
    }
    else { $script:OverlayRespawn = 0 }

    # 2) 锁态：只信 inputlock -Query，并且锁定面必须完整（全有或全无）
    $q = Get-QueryState
    $exp = Get-ExpectedLockCount -Q $q
    $chk = Test-LockIntegrity -Q $q -Expected $exp -AllowPartial $AllowPartialLock

    if ($q.Rc -eq 1) {
        Write-TPLog ("自愈：Query {0} -> 锁被外力解开（台账已空/被删），重新 -Apply" -f (Format-QueryState -Q $q)) 'WARN'
        $ar = Invoke-ApplyGuarded -Reason 'self-heal-apply'
        if ($ar.Outcome -eq 'backoff') { return }
        $q = Get-QueryState
        $exp = Get-ExpectedLockCount -Q $q
        $chk = Test-LockIntegrity -Q $q -Expected $exp -AllowPartial $AllowPartialLock
        if (-not $chk.Complete) {
            [void](Add-CheckRecord -Command 'inputlock.ps1 -Query (自愈后校验)' -Reason 'self-heal-verify' `
                    -Result ("FAIL 期望 {0} 台，实际 {1} 台 <- {2}" -f $chk.Expected, $chk.Disabled, ($chk.Reasons -join '；')))
            Enter-Degraded -Detail ($chk.Reasons -join '；') -Expected $chk.Expected -Actual $chk.Disabled `
                -ApplyRc ("rc={0}" -f $ar.Rc) -Source 'self-heal-apply'
            return
        }
        Write-TPLog ("自愈成功：锁定面完整（已封锁 {0}/{1} 台：PnP {2} + 键盘钩子 {3}）" -f `
                $chk.Disabled, $chk.Expected, $chk.PnpLocked, $(if ($chk.KbdLocked) { '存活' } else { '未生效' })) 'INFO'
        $script:LockedAt = Get-Date
        return
    }

    if ($q.Rc -eq 0) {
        if ($chk.Complete) {
            Write-TPLog ("锁态校验：{0} -> 正常（已封锁 {1}/{2} 台：PnP {3} + 键盘钩子 {4}）{5}" -f `
                    (Format-QueryState -Q $q), $chk.Disabled, $chk.Expected, $chk.PnpLocked, $(if ($chk.KbdLocked) { '存活' } else { '未生效' }), `
                $(if ($chk.Partial) { ("【容忍开关生效：缺口 {0} 台】" -f ($chk.Expected - $chk.Disabled)) } else { '' })) 'INFO'
            if ($chk.Partial) {
                # 缺口形态变了才重报一次，避免每轮刷 WARN
                $sig = ('{0}|{1}|{2}' -f $chk.Expected, $chk.Disabled, @($chk.Missing).Count)
                if ($sig -ne $script:LastPartialSig) {
                    $script:LastPartialSig = $sig
                    $script:PartialLock = $true
                    $script:PartialMissing = @($chk.Missing)
                    Write-PartialWarning -Chk $chk -Where 'locked-recheck/partial'
                    [void](Write-StatusFile -State 'locked' -Reason '锁定期间复检：容忍开关生效（partialLock）' `
                            -Expected $chk.Expected -Actual $chk.Disabled)
                }
            }
        }
        else {
            # 台账说锁着，但实际锁定面不完整（半锁）-> 全量回滚成 degraded
            [void](Add-CheckRecord -Command 'inputlock.ps1 -Query (锁定期间复检)' -Reason 'locked-recheck' `
                    -Result ("FAIL 期望 {0} 台，实际 {1} 台 <- {2}" -f $chk.Expected, $chk.Disabled, ($chk.Reasons -join '；')))
            Enter-Degraded -Detail ($chk.Reasons -join '；') -Expected $chk.Expected -Actual $chk.Disabled `
                -ApplyRc 'rc=0/期间复检' -Source 'locked-recheck'
        }
        return
    }

    # rc=2：台账异常。不删台账、不擅自 -Apply，但也绝不宣称 locked
    Write-TPLog ("自愈暂停：Query {0} -> 台账异常，保留台账、不擅自 -Apply；锁态不可判定 -> 降级（{1}）" -f (Format-QueryState -Q $q), $LedgerPath) 'ERROR'
    Enter-Degraded -Detail ("锁态不可判定：Query rc=2（{0}）" -f $(if ($q.Error) { $q.Error } else { '台账为空/损坏/读取失败' })) `
        -Expected $exp -Actual 0 -ApplyRc '' -Source 'locked-recheck' -NoRollback
}

function Invoke-Transition {
    param([string]$Verdict, [string]$Note, [string]$Origin)
    $prev = $script:State
    # 每轮都让窗口滑一次：过期记录在这里剔除（非 controlled 轮不清零，只是不再新增）
    [void](Update-ControlledWindow)

    switch ($Verdict) {
        'controlled' {
            $script:NonControlled = 0
            # 记一个时间戳 + 立即滑窗：窗口内累计轮数就是门槛判定依据
            [void](Add-ControlledHit)
            if ($script:State -eq 'locked') {
                Write-TPLog ("保持锁定（{0}）：窗口内累计 controlled {1} 次" -f $Origin, $script:ControlledStreak) 'INFO'
                Invoke-LockedHealth
            }
            elseif ($script:State -eq 'degraded') {
                # degraded 期间：退避未结束即使 controlled 也不尝试锁定（避免每轮刷 Apply）
                if ($script:DegradedUntil -and (Get-Date) -lt $script:DegradedUntil) {
                    $left = [int](($script:DegradedUntil - (Get-Date)).TotalSeconds) + 1
                    Write-TPLog ("DEGRADED 退避中（剩余 {0}s，至 {1:HH:mm:ss}）：detector 报 controlled 也不尝试锁定（最近一次失败：期望 {2} 台，实际 {3} 台，{4}）" -f `
                            $left, $script:DegradedUntil, $script:DegradedExpected, $script:DegradedActual, $(if ($script:DegradedApplyRc) { $script:DegradedApplyRc } else { '未发生 Apply' })) 'WARN'
                }
                else {
                    Write-TPLog 'DEGRADED 退避结束 -> 重新走一次完整锁定流程（含锁定完整性校验）' 'WARN'
                    $script:DegradedUntil = $null
                    $script:DegradedRetrySeq = $script:ActionSeq + 1
                    Enter-Lock -Reason ("{0}/retry-after-degraded" -f $Origin)
                }
            }
            elseif ($script:State -eq 'veil') {
                # 渐进锁定：veil 阶段只有覆盖层。连续确认次数够了才动设备，否则继续等。
                if ($script:ControlledStreak -ge $ConfirmStreak) {
                    Write-TPLog ("veil 已达确认次数（窗口内累计 controlled {0}/{1}）-> 进入 stage=full：真正 Apply 设备" -f `
                            $script:ControlledStreak, $ConfirmStreak) 'WARN'
                    Enter-Lock -Reason ("{0}/veil-confirmed" -f $Origin)
                }
                else {
                    Write-TPLog ("veil 保持（{0}）：窗口内累计 controlled {1}/{2}，等第 {2} 次确认才 Apply（当前只有覆盖层，键鼠未锁）" -f `
                            $Origin, $script:ControlledStreak, $ConfirmStreak) 'INFO'
                    # 覆盖层掉了要重拉（veil 的自愈）；键鼠侧一律不碰
                    if (-not (Get-OverlayInfo).Alive) {
                        Write-TPLog 'veil 自愈：覆盖层消失 -> 重新 -Show（仍不动设备）' 'WARN'
                        [void](Invoke-OverlayShow -Reason 'veil-respawn')
                    }
                }
            }
            else {
                # idle/unknown --controlled--> 三档门槛：
                #   第 1..V-1 次（V=VeilAtStreak）：只记日志，屏幕零变化（单次误报不黑屏）
                #   第 V..n-1 次            ：只上覆盖层（stage=veil），不碰键鼠
                #   第 n 次（n=ConfirmStreak）：进入 stage=full，真正 Apply 设备
                if ($script:ControlledStreak -ge $ConfirmStreak) {
                    Write-TPLog ("窗口内累计 controlled {0}/{1} 已到确认次数 -> 直接进入完整锁定" -f $script:ControlledStreak, $ConfirmStreak) 'INFO'
                    Enter-Lock -Reason ("{0}/{1}" -f $Origin, $Note)
                }
                elseif ($script:ControlledStreak -ge $VeilAtStreak) {
                    Write-TPLog ("窗口内累计 controlled {0}/{1}：已达遮挡门槛（-VeilAtStreak {2}）-> 只上覆盖层（stage=veil），不动设备" -f `
                            $script:ControlledStreak, $ConfirmStreak, $VeilAtStreak) 'WARN'
                    Enter-Veil -Streak $script:ControlledStreak -Origin ("{0}/{1}" -f $Origin, $Note)
                }
                else {
                    # 未到遮挡门槛：唯一的副作用是这一行日志。不 Show、不 Apply、不写 status.json，
                    # 屏幕、键鼠、覆盖层进程、设备状态全部保持原样。
                    $script:State = 'unknown'
                    Write-TPLog ("controlled {0}/{1}：仅记录，不上覆盖层（遮挡门槛 -VeilAtStreak {2}，屏幕零变化）" -f `
                            $script:ControlledStreak, $ConfirmStreak, $VeilAtStreak) 'INFO'
                    Write-Host ("      [STAGE] controlled {0}/{1}：仅记录，不上覆盖层（-VeilAtStreak {2}，屏幕无任何变化）" -f `
                            $script:ControlledStreak, $ConfirmStreak, $VeilAtStreak) -ForegroundColor DarkGray
                }
            }
        }
        'idle' {
            $script:NonControlled = 0
            # 窗口内 controlled 累计【不清零】：idle 只让窗口自然滑过（见 Invoke-Transition 顶部滑窗）
            # 迟滞·idle 档：idle = 会话结构已消失（会话真的结束）-> 只留 -HoldIdleSec（默认 3s）吃瞬时抖动，
            # 超过就立刻还屏，不许拿 session_unknown 的 20s 窗口把黑屏一直挂着。
            if ($script:State -in @('locked', 'veil')) {
                $holdIdle = Test-HoldLock -WindowSec $HoldIdleSec -Tier 'idle'
                if ($holdIdle.Active) { Write-HoldLog -Hold $holdIdle -Verdict $Verdict -Origin $Origin; return }
            }
            if ($script:State -eq 'locked') { [void](Exit-Lock -Reason ("{0}/idle" -f $Origin)) }
            elseif ($script:State -eq 'veil') {
                Write-TPLog ("veil 阶段检测到 idle（{0}）-> 立即撤覆盖层（用户回来了，本就没锁键鼠）" -f $Origin) 'INFO'
                Exit-Veil -Reason ("{0}/idle" -f $Origin)
            }
            elseif ($script:State -eq 'degraded') {
                # 会话结束：解除 degraded 与退避，回到 idle（覆盖层若残留则撤掉）
                if ($script:DegradedNoRollback) {
                    # 锁态不可判定：撤覆盖层会造成"键鼠可能还禁着、屏幕提示却已消失"的危险组合 -> 不撤不退，保持 degraded 等人工核对
                    Write-TPLog ("degraded(锁态不可判定) 期间检测到 idle：不撤覆盖层、不恢复设备（避免危险组合），保持 degraded 等人工核对 {0}" -f $LedgerPath) 'ERROR'
                    return
                }
                if ((Get-OverlayInfo).Alive) { [void](Invoke-OverlayHide -Reason 'degraded-to-idle') }
                $script:State = 'idle'
                $script:OverlayRespawn = 0
                $script:LockStage = ''
                Write-TPLog ("degraded -> idle（会话结束，解除降级与退避；最近一次失败：期望 {0} 台，实际 {1} 台，{2}）" -f `
                        $script:DegradedExpected, $script:DegradedActual, $(if ($script:DegradedApplyRc) { $script:DegradedApplyRc } else { '未发生 Apply' })) 'INFO'
                $script:DegradedUntil = $null
                Exit-DegradedRecovered -To 'idle' -Reason '会话结束（degraded -> idle）'
            }
            else {
                $script:State = 'idle'
                $script:OverlayRespawn = 0
                Write-TPLog ("保持 idle，不锁定（{0}）" -f $Origin) 'INFO'
            }
        }
        { $_ -in @('local_control', 'session_unknown') } {
            # 注意：这里【不再清零】窗口内的 controlled 累计 —— 用户碰一下鼠标（local_control）
            # 或一轮测不准（session_unknown）就把计数抹掉，会让真会话永远锁不上（真机 11:07 现象）。
            # 计数只随 -ConfirmWindowSec 自然过期；local_control 的"立即解锁"是独立的一票否决。
            # 迟滞·session_unknown 档：会话结构仍在、只是没人输入（远程在停顿/看屏幕）-> 用 -HoldLockSec（默认 20s）
            # 迟滞只管"测不准"这一种回落。local_control = 用户正在本机操作（明确不是被控），
            # 一票否决优先于 hold，必须立即解锁 —— 迟滞不许把本机用户锁在自己的机器外面。
            if ($Verdict -eq 'session_unknown' -and $script:State -in @('locked', 'veil')) {
                $holdSu = Test-HoldLock -WindowSec $HoldLockSec -Tier 'session_unknown'
                if ($holdSu.Active) {
                    # 防抖计数照常累加：hold 一到期，"正常解锁"能在下一轮立即生效，不再叠加 3 轮防抖
                    $script:NonControlled++
                    Write-HoldLog -Hold $holdSu -Verdict $Verdict -Origin $Origin
                    return
                }
            }
            if ($script:State -eq 'veil') {
                if ($Verdict -eq 'local_control') {
                    Write-TPLog ("veil 阶段检测到 local_control（{0}）-> 立即撤覆盖层（一票否决）" -f $Origin) 'WARN'
                    Exit-Veil -Reason ("{0}/local_control" -f $Origin)
                }
                else {
                    # session_unknown 是"测不准"，不是"有人在操作"：按防卡死阈值处理，不升级也不立刻清屏
                    $script:NonControlled++
                    if ($script:NonControlled -ge $UnlockAfterNonControlled) {
                        Write-TPLog ("veil 阶段连续 {0} 次 session_unknown -> 撤覆盖层（无法确认有人在远程，不能一直黑屏）" -f $script:NonControlled) 'WARN'
                        Exit-Veil -Reason ("{0}/session_unknown-debounce" -f $Origin)
                    }
                    else {
                        Write-TPLog ("veil 保持：session_unknown {0}/{1}（覆盖层保留，未动设备）" -f `
                                $script:NonControlled, $UnlockAfterNonControlled) 'INFO'
                    }
                }
                return
            }
            if ($script:State -eq 'locked') {
                # local_control = 用户正在本机敲键盘/移鼠标：这是一票否决，优先级高于 hold 与防抖。
                # （原先 locked 分支把 local_control 和 session_unknown 一起按 3 轮防抖处理 ——
                #   真机误锁时用户在自己机器上要等 3 轮（4.5s）才拿回控制权，本轮一并改成立即解锁）
                if ($Verdict -eq 'local_control') {
                    Write-TPLog ("锁定期间检测到 local_control（{0}）-> 立即解锁（用户在本机操作，一票否决；不受 -HoldLockSec 约束）" -f $Origin) 'WARN'
                    [void](Exit-Lock -Reason ("{0}/local_control" -f $Origin))
                    return
                }
                $script:NonControlled++
                if ($script:NonControlled -ge $UnlockAfterNonControlled) {
                    Write-TPLog ("非 controlled 连续 {0}/{1} 次（verdict={2}）-> 防卡死解锁" -f `
                            $script:NonControlled, $UnlockAfterNonControlled, $Verdict) 'WARN'
                    [void](Exit-Lock -Reason ("{0}/non-controlled-debounce" -f $Origin))
                }
                else {
                    Write-TPLog ("保持锁定：非 controlled {0}/{1}（verdict={2}）" -f `
                            $script:NonControlled, $UnlockAfterNonControlled, $Verdict) 'INFO'
                }
            }
            elseif ($script:State -eq 'degraded') {
                Write-TPLog ("保持 degraded（verdict={0}, {1}）：不尝试锁定" -f $Verdict, $Origin) 'INFO'
            }
            else {
                $script:State = if ($Verdict -eq 'session_unknown') { 'unknown' } else { 'idle' }
                Write-TPLog ("不锁定（verdict={0}, {1}）" -f $Verdict, $Origin) 'INFO'
            }
        }
        'hold' {
            Write-TPLog 'hold：detector 不可用，保持当前状态，不动作' 'INFO'
        }
        default {
            Write-TPLog ("未知 verdict '{0}' -> hold" -f $Verdict) 'WARN'
        }
    }

    if ($prev -ne $script:State) { Write-TPLog ("state {0} -> {1}" -f $prev, $script:State) 'INFO' }
}

# ---------------------------------------------------------------- detector 采样
function New-Sample {
    param([bool]$Ok, [string]$Verdict = '', [string]$Kind = 'ok', [string]$Raw = '')
    return [pscustomobject]@{ Ok = $Ok; Verdict = $Verdict; Kind = $Kind; Raw = $Raw }
}

$script:LastDetectorMs = 0

# 从 detector 输出里挑出"能解析、verdict 合法"的那一行（从后往前）。
# 外部进程模式下 stdout 就是 JSON；同进程模式下 2>&1 可能混入 error record，一并忽略。
function Select-DetectorJson {
    param($Items)
    $arr = @($Items)
    for ($i = $arr.Count - 1; $i -ge 0; $i--) {
        $s = ''
        try { $s = ([string]$arr[$i]).Trim() } catch { continue }
        if ($s -eq '' -or -not $s.StartsWith('{')) { continue }
        $o = $null
        try { $o = $s | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($null -eq $o) { continue }
        $v = ''
        try { $v = [string]$o.verdict } catch { $v = '' }
        if ([string]::IsNullOrWhiteSpace($v) -or ($KnownVerdicts -notcontains $v)) { continue }
        return [pscustomobject]@{ Ok = $true; Json = $s; Verdict = $v }
    }
    return [pscustomobject]@{ Ok = $false; Json = ''; Verdict = '' }
}

function Get-DetectorSample {
    # 冷却期内不做任何调用
    if ($script:CooldownUntil) {
        if ((Get-Date) -lt $script:CooldownUntil) {
            $left = [int](($script:CooldownUntil - (Get-Date)).TotalSeconds) + 1
            return [pscustomobject]@{ Ok = $false; Verdict = ''; Kind = 'cooldown'; Raw = "cooldown 剩余 ${left}s" }
        }
        $script:CooldownUntil = $null
        Write-TPLog 'detector 冷却结束 -> 重新调用 detector' 'INFO'
    }

    if (-not (Test-Path -LiteralPath $DetectorPath)) {
        return New-Sample -Ok $false -Kind 'missing' -Raw ("{0} 不存在" -f $DetectorPath)
    }

    if ($script:DetectorMode -eq 'child') {
        # 排障模式：外部进程 + 超时 kill（每次约多 1.2s 的 pwsh 启动开销）
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-ChildScript -ScriptPath $DetectorPath -ScriptArgs @('-Once') -TimeoutSec $DetectorTimeoutSec
        $sw.Stop()
        $script:LastDetectorMs = $sw.ElapsedMilliseconds
        Write-TPLog ("detector 采样 mode=child(隔离) 耗时={0}ms" -f $script:LastDetectorMs) 'PERF'
        if ($r.TimedOut) { return New-Sample -Ok $false -Kind 'timeout' -Raw ("超过 {0}s 未返回，子进程已杀" -f $DetectorTimeoutSec) }
        if ($r.ExitCode -ne 0) {
            $tail = (@(($r.StdErr -split "`r?`n") + ($r.StdOut -split "`r?`n")) | Where-Object { $_ -ne '' } | Select-Object -Last 2) -join ' | '
            return New-Sample -Ok $false -Kind ("exit=$($r.ExitCode)") -Raw $tail
        }
        $hit = Select-DetectorJson -Items ($r.StdOut -split "`r?`n")
        if (-not $hit.Ok) {
            $last = @(($r.StdOut -split "`r?`n") | Where-Object { $_.Trim() -ne '' } | Select-Object -Last 1)
            if ($last.Count -eq 0) { return New-Sample -Ok $false -Kind 'no-output' }
            return New-Sample -Ok $false -Kind 'badjson' -Raw ([string]$last[0]).Trim()
        }
        return New-Sample -Ok $true -Verdict $hit.Verdict -Raw $hit.Json
    }

    # 默认：同进程调用（& 运算符）。sessiondetect 成功路径用 return，省掉每次 ~1.2s 的 pwsh 启动。
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $items = @()
    $threw = $null
    $prevPref = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'   # 与子进程语义一致：stderr 噪声不升级为致命错误
        $items = @(& $DetectorPath -Once 2>&1)
    }
    catch { $threw = $_ }
    finally { $ErrorActionPreference = $prevPref }
    $sw.Stop()
    $script:LastDetectorMs = $sw.ElapsedMilliseconds
    Write-TPLog ("detector 采样 mode=inproc(同进程) 耗时={0}ms" -f $script:LastDetectorMs) 'PERF'

    if ($null -ne $threw) {
        return New-Sample -Ok $false -Kind 'throw' -Raw $threw.Exception.Message
    }
    if ($script:LastDetectorMs -gt ($DetectorTimeoutSec * 1000)) {
        Write-TPLog ("detector 同进程调用耗时 {0}ms 已超过 -DetectorTimeoutSec={1}s（同进程无法强杀，仅告警）" -f `
                $script:LastDetectorMs, $DetectorTimeoutSec) 'WARN'
    }

    $hit = Select-DetectorJson -Items $items
    if (-not $hit.Ok) {
        $last = @($items | Where-Object { ([string]$_).Trim() -ne '' } | Select-Object -Last 1)
        if ($last.Count -eq 0) { return New-Sample -Ok $false -Kind 'no-output' }
        return New-Sample -Ok $false -Kind 'badjson' -Raw ([string]$last[0]).Trim()
    }
    return New-Sample -Ok $true -Verdict $hit.Verdict -Raw $hit.Json
}

function Resolve-Sample {
    param($Sample)

    if ($Sample.Kind -eq 'cooldown') {
        return [pscustomobject]@{ Verdict = 'session_unknown'; Note = 'cooldown' }
    }

    if ($Sample.Ok) {
        if ($script:FailStreak -gt 0) { Write-TPLog ("detector 恢复（先前连续失败 {0} 次）" -f $script:FailStreak) 'INFO' }
        $script:FailStreak = 0
        return [pscustomobject]@{ Verdict = $Sample.Verdict; Note = 'ok' }
    }

    $script:FailStreak++
    $why = switch -Regex ($Sample.Kind) {
        '^missing'   { "detector 脚本缺失（{0}）" -f $DetectorPath }
        '^timeout'   { "detector 超时（>{0}s）" -f $DetectorTimeoutSec }
        '^badjson'   { "detector 输出非法 JSON：{0}" -f $Sample.Raw }
        '^no-output' { 'detector 无输出' }
        default      { "detector 失败：{0} {1}" -f $Sample.Kind, $Sample.Raw }
    }

    if ($script:FailStreak -ge $DetectorFailThreshold) {
        $script:CooldownUntil = (Get-Date).AddSeconds($DetectorCooldownSec)
        Write-TPLog ("detector 连续失败 {0} 次（最近：{1}）-> 按「未知」处理，{2}s 后自动重启 detector 调用；守护不退出" -f `
                $script:FailStreak, $why, $DetectorCooldownSec) 'ERROR'
        return [pscustomobject]@{ Verdict = 'session_unknown'; Note = 'detector-failed' }
    }

    Write-TPLog ("detector 失败 {0}/{1}：{2} -> 保持当前状态，不动作" -f `
            $script:FailStreak, $DetectorFailThreshold, $why) 'WARN'
    return [pscustomobject]@{ Verdict = 'hold'; Note = 'detector-failed-hold' }
}

function Invoke-Step {
    param($Sample, [string]$Origin)
    $script:LastVerdict = if ($Sample.Ok) { $Sample.Verdict } else { 'unknown(' + $Sample.Kind + ')' }
    $resolved = Resolve-Sample -Sample $Sample
    Invoke-Transition -Verdict $resolved.Verdict -Note $resolved.Note -Origin $Origin
}

# ---------------------------------------------------------------- -Start
function Start-Guard {
    $createdNew = $false
    $mutex = [System.Threading.Mutex]::new($true, $MutexName, [ref]$createdNew)
    if (-not $createdNew) {
        Write-Host "[守护] 单实例检查：已有 ToDeskPrivacyGuard 在运行，本进程退出（退出码 2）"
        Write-TPLog '单实例：已有守护运行，退出（rc=2）' 'WARN'
        exit 2
    }

    Write-TPLog ("守护启动 pid={0} PollMs={1} DryRun={2} detector={3} 存在={4}" -f `
            $PID, $PollMs, $script:DryRunNow, $DetectorPath, (Test-Path -LiteralPath $DetectorPath)) 'INFO'
    $veilGateText = if ($VeilAtStreak -le 1) { '无静默档：第 1 次确认就上覆盖层（= 旧行为）' }
                    else { ("第 1..{0} 次 controlled 只记日志，第 {1} 次起才上覆盖层" -f ($VeilAtStreak - 1), $VeilAtStreak) }
    Write-TPLog ("渐进锁定参数：-ConfirmWindowSec {4}（滑动窗口，窗口内累计 controlled 轮数计门槛）+ -ConfirmStreak {0}（累计到第 {0} 轮才 Apply 设备）；-VeilAtStreak {1}（{2}）；容忍开关 -AllowPartialLock {3}" -f `
            $ConfirmStreak, $VeilAtStreak, $veilGateText, $AllowPartialLock, $ConfirmWindowSec) 'INFO'
    # 自检：窗口太短时永远凑不满 ConfirmStreak 轮 -> 静默假防护，必须在启动时就喊出来
    $winMaxRounds = [int][Math]::Floor(($ConfirmWindowSec * 1000.0) / [double]$PollMs)
    if ($winMaxRounds -lt $ConfirmStreak) {
        Write-TPLog ("[WARN] -ConfirmWindowSec {0}s / -PollMs {1}ms 只能容纳 {2} 轮 controlled < -ConfirmStreak {3} -> 这个组合永远不会锁定（静默假防护）" -f `
                $ConfirmWindowSec, $PollMs, $winMaxRounds, $ConfirmStreak) 'ERROR'
        Write-Host ("  [WARN] 窗口 {0}s 在 {1}ms 轮询下最多只能累计 {2} 轮 controlled，< -ConfirmStreak {3} -> 永不锁定" -f `
                $ConfirmWindowSec, $PollMs, $winMaxRounds, $ConfirmStreak) -ForegroundColor Red
    }

    # 期望台数钉住（需求 A2）：必须在任何一轮完整性校验之前完成，否则第一轮就会退回"台账条目数"
    [void](Initialize-ExpectedPin)

    # 把自己登记到 todesk-privacy.pid：-Stop 据此精确定位（PID + 启动时间 + 命令行哈希）
    Write-GuardPidFile
    Write-TPLog ("已写 pid 文件：{0}（-Stop 将按 PID+启动时间+命令行哈希 精确匹配）" -f $GuardPidFile) 'INFO'
    Write-TPLog ("detector 调用方式={0}；inputlock -Apply 形态={1}" -f $script:DetectorMode, (Get-ApplyCommandText)) 'INFO'
    if (-not [string]::IsNullOrWhiteSpace($ApplyOnly)) {
        Write-TPLog ("测试参数 -ApplyOnly 生效：本次只禁用 1 台设备 {0}（有界验收）" -f $ApplyOnly) 'WARN'
    }
    if ($script:DryRunNow) { Write-TPLog '注意：本次为 -DryRun，所有动作只打印不执行' 'WARN' }
    else { [void](Initialize-OverlayJob) }

    try {
        while ($true) {
            try {
                $sample = Get-DetectorSample
                Invoke-Step -Sample $sample -Origin 'poll'
            }
            catch {
                Write-TPLog ("轮询异常（已吞掉，守护继续）：{0} :: {1}" -f $_.Exception.GetType().Name, $_.Exception.Message) 'ERROR'
            }
            Start-Sleep -Milliseconds $PollMs
        }
    }
    finally {
        try {
            if ($script:State -eq 'locked') {
                Write-TPLog '守护即将退出 -> 尝试 UNLOCK（先 Restore 再 Hide）' 'WARN'
                [void](Exit-Lock -Reason 'guard-exit')
            }
        }
        catch { }
        try {
            if ($script:State -eq 'degraded') {
                Write-TPLog 'degraded 随守护退出结束（本进程不再重试锁定；保护面=无，需人工判断是否重启）' 'WARN'
            }
        }
        catch { }
        try {
            # 退出时把 status.json 收成终态（degraded 残留会让后来的读者误以为还在降级）
            $final = if ($script:State -eq 'degraded') { 'degraded' } else { 'idle' }
            [void](Write-StatusFile -State $final -Reason '守护退出' -Expected 0 -Actual 0)
        }
        catch { }
        # 只清理属于本进程的 pid 文件（避免误删别的守护的登记）
        try {
            $recMe = Read-GuardPidFile
            if ($null -ne $recMe -and [int]$recMe.pid -eq $PID) { Remove-GuardPidFile }
        }
        catch { }
        try { [void]$mutex.ReleaseMutex() } catch { }
        try { $mutex.Dispose() } catch { }
        Write-TPLog '守护退出' 'INFO'
    }
}

# ---------------------------------------------------------------- -Stop
function Stop-Guard {
    Write-TPLog 'STOP 请求：顺序 = [先精确定位要停的守护] -> inputlock -Restore 恢复设备 -> overlay -Hide 撤覆盖层 -> 结束该守护进程' 'INFO'

    # ---------- 1) 定位目标（算清楚"要停谁"之前，不动设备、不撤覆盖层） ----------
    $matches = @(Get-GuardProcessList | Where-Object { [int]$_.ProcessId -ne $PID })
    $rec = Read-GuardPidFile
    $pm = $null
    if ($null -ne $rec) { $pm = Test-GuardPidMatch -Rec $rec }

    $targets = @()          # 将要结束的进程身份
    $refuse  = $false

    if ($pm -and $pm.Ok) {
        $targets = @($pm.Identity)
        Write-Host ("[Stop] pid 文件核对通过：pid={0}（启动 {1:yyyy-MM-dd HH:mm:ss}，命令行哈希一致）" -f `
                $pm.Identity.Pid, $pm.Identity.StartTime) -ForegroundColor Green
        Write-TPLog ("STOP 目标定位：pid 文件核对通过 pid={0} 启动={1} 命令行哈希={2}" -f `
                $pm.Identity.Pid, $(if ($pm.Identity.StartTime) { $pm.Identity.StartTime.ToString('o') } else { '-' }), $pm.Identity.CmdHash) 'INFO'
        $extra = @($matches | Where-Object { [int]$_.ProcessId -ne [int]$pm.Identity.Pid })
        if ($extra.Count -gt 0) {
            if ($Force) {
                foreach ($e in $extra) {
                    $eid = Get-ProcessIdentity -ProcessId ([int]$e.ProcessId)
                    if ($null -ne $eid) { $targets += $eid }
                }
                Write-Host ("[Stop] -Force：额外结束 {0} 个命令行匹配但不在 pid 记录内的进程" -f $extra.Count) -ForegroundColor Yellow
                foreach ($e in $extra) {
                    $st = Get-ProcStartTime -ProcessId ([int]$e.ProcessId)
                    Write-Host ("         pid={0}  启动 {1}" -f $e.ProcessId, $(if ($st) { $st.ToString('HH:mm:ss') } else { '?' })) -ForegroundColor Yellow
                }
            }
            else {
                Write-Host ("[Stop] 警告：另有 {0} 个 pwsh 也匹配 todesk-privacy.ps1 -Start，但不在 pid 记录内 —— 不动它们（要动请加 -Force）" -f $extra.Count) -ForegroundColor Yellow
                foreach ($e in $extra) {
                    $st = Get-ProcStartTime -ProcessId ([int]$e.ProcessId)
                    Write-Host ("         pid={0}  启动 {1}  命令行={2}" -f $e.ProcessId, $(if ($st) { $st.ToString('HH:mm:ss') } else { '?' }), $e.CommandLine) -ForegroundColor Yellow
                }
                Write-TPLog ("STOP 警告：{0} 个额外匹配未结束（未加 -Force）" -f $extra.Count) 'WARN'
            }
        }
    }
    else {
        # pid 文件缺失/不可信 -> 降级为命令行匹配（必须警告）
        $why = if ($null -eq $rec) { '无 todesk-privacy.pid（旧版本遗留或文件丢失）' } else { ("pid 文件不可信：{0}" -f $pm.Why) }
        Write-Host ("[Stop] 警告：{0} -> 降级为命令行匹配" -f $why) -ForegroundColor Yellow
        Write-TPLog ("STOP 降级：{0} -> 命令行匹配（{1} 个候选）" -f $why, $matches.Count) 'WARN'

        if ($matches.Count -eq 0) {
            Write-Host '[Stop] 命令行匹配：无运行中的守护进程'
        }
        elseif ($matches.Count -eq 1) {
            $only = $matches[0]
            $onlyId = Get-ProcessIdentity -ProcessId ([int]$only.ProcessId)
            if ($null -eq $onlyId -or $onlyId.Name -notmatch '^(pwsh|powershell)\.exe$' -or $onlyId.CommandLine -notmatch 'todesk-privacy\.ps1') {
                Write-Host ("[Stop] 唯一匹配 pid={0} 校验不通过（name/cmdline），不结束" -f $only.ProcessId) -ForegroundColor Red
                Write-TPLog ("STOP 中止：唯一匹配 pid={0} 校验不通过" -f $only.ProcessId) 'ERROR'
                exit 3
            }
            $targets = @($onlyId)
            Write-Host ("[Stop] 唯一匹配：将结束 pid={0}（启动 {1:yyyy-MM-dd HH:mm:ss}）" -f `
                    $onlyId.Pid, $onlyId.StartTime) -ForegroundColor Yellow
            Write-TPLog ("STOP 唯一匹配：将结束 pid={0} 启动={1}（无 pid 文件，已警告）" -f $onlyId.Pid, $(if ($onlyId.StartTime) { $onlyId.StartTime.ToString('o') } else { '-' })) 'WARN'
        }
        else {
            Write-Host ("[Stop] 拒绝施动：命令行匹配到 {0} 个守护进程，无法判断该停哪一个（默认不动）：" -f $matches.Count) -ForegroundColor Red
            foreach ($e in $matches) {
                $st = Get-ProcStartTime -ProcessId ([int]$e.ProcessId)
                Write-Host ("         pid={0}  启动 {1}  命令行={2}" -f $e.ProcessId, $(if ($st) { $st.ToString('HH:mm:ss') } else { '?' }), $e.CommandLine) -ForegroundColor Red
            }
            Write-Host '  处理方式：确认目标后加 -Force 显式结束全部匹配，或先删除/修正 todesk-privacy.pid' -ForegroundColor Yellow
            Write-TPLog ("STOP 拒绝：{0} 个命令行匹配且无可用 pid 文件（需 -Force）" -f $matches.Count) 'ERROR'
            $refuse = $true
        }
    }

    if ($refuse) {
        Write-Host ''
        Write-TPLog 'STOP 拒绝施动：未恢复设备、未撤覆盖层、未结束任何进程（退出码 4）' 'ERROR'
        exit 4
    }

    # ---------- 2) 恢复设备（失败即中止，不撤覆盖层） ----------
    $rrc = Invoke-InputRestore -Reason 'stop'
    if ($rrc -ne 0) {
        # 恢复失败时绝不能先撤覆盖层：否则用户既拿不回键鼠、又失去"正在处理"的视觉提示
        Write-TPLog ("Restore 失败（退出码 {0}）-> 不撤覆盖层、不结束守护：设备可能仍被禁用" -f $rrc) 'ERROR'
        Write-Host ''
        Write-Host ("[Stop] 中止：inputlock -Restore 退出码 {0}（设备可能仍处于禁用状态）" -f $rrc) -ForegroundColor Red
        Write-Host '  覆盖层保持不动、守护进程未结束。请先修好恢复链路再重试：' -ForegroundColor Yellow
        Write-Host ("    pwsh `"{0}`" -Restore" -f $InputLockScript)
        Write-Host ("    pwsh `"{0}`" -Stop" -f $PSCommandPath)
        Write-Host ("  台账仍保留在 {0}" -f $LedgerPath)
        Write-Host ''
        Write-TPLog 'STOP 中止（Restore 失败：覆盖层与守护进程均保留）' 'ERROR'
        exit 5
    }

    # ---------- 3) 撤覆盖层 ----------
    [void](Invoke-OverlayHide -Reason 'stop')

    # ---------- 4) 只结束已定位的目标 ----------
    $killed = 0
    foreach ($t in $targets) {
        # 结束前再核一次：PID + 启动时间 + 命令行哈希（防止这段窗口内 PID 被复用）
        $now = Get-ProcessIdentity -ProcessId ([int]$t.Pid)
        if ($null -eq $now) {
            Write-TPLog ("跳过 pid={0}：已自行退出" -f $t.Pid) 'INFO'
            continue
        }
        if ($now.CmdHash -ne $t.CmdHash) {
            Write-TPLog ("跳过 pid={0}：命令行哈希已变化（{1} != {2}），不结束" -f $t.Pid, $now.CmdHash, $t.CmdHash) 'ERROR'
            continue
        }
        if ($t.StartTime -and $now.StartTime -and [math]::Abs(($now.StartTime - $t.StartTime).TotalSeconds) -gt 2) {
            Write-TPLog ("跳过 pid={0}：启动时间已变化（PID 被复用），不结束" -f $t.Pid) 'ERROR'
            continue
        }
        try {
            Stop-Process -Id ([int]$t.Pid) -Force -ErrorAction Stop
            $killed++
            Write-TPLog ("结束守护进程 pid={0}（启动 {1:yyyy-MM-dd HH:mm:ss}，命令行哈希+启动时间已校验）" -f $t.Pid, $t.StartTime) 'INFO'
        }
        catch { Write-TPLog ("结束守护 pid={0} 失败：{1}" -f $t.Pid, $_.Exception.Message) 'ERROR' }
    }

    # pid 文件已失效则清掉（避免下次 -Stop 拿到 stale 记录）
    if ($null -ne $rec) {
        $left = Test-GuardPidMatch -Rec $rec
        if (-not $left.Ok) { Remove-GuardPidFile; Write-TPLog ("已清理失效的 pid 文件（原因：{0}）" -f $left.Why) 'INFO' }
    }

    if ($killed -eq 0) {
        Write-Host '[Stop] 未结束任何守护进程（未运行，或全部跳过）'
        Write-TPLog 'STOP：未结束任何守护进程' 'INFO'
    }
    else {
        Write-Host ("[Stop] 已结束 {0} 个守护进程" -f $killed)
    }
    Write-TPLog 'STOP 完成' 'INFO'
}

# ---------------------------------------------------------------- -Status
function Get-LogFacts {
    $facts = [pscustomobject]@{
        LastVerdict = ''; LastStateLog = ''; LockedAt = $null; Lines = 0; DetectorMode = ''; DetectorMs = 0
        DegradedExpected = -1; DegradedActual = -1; DegradedRc = ''; DegradedDetail = ''
        DegradedAt = ''; DegradedUntil = ''; DegradedBackoff = 0; DegradedCleared = $false
        LockStage = ''; PartialWarn = 0
    }
    if (-not (Test-Path -LiteralPath $LogFile)) { return $facts }
    try { $lines = @(Get-Content -LiteralPath $LogFile -Tail 400 -ErrorAction Stop) }
    catch { return $facts }
    $facts.Lines = $lines.Count
    $lockedAt = $null
    foreach ($ln in $lines) {
        if ($ln -match 'verdict=(\S+)')            { $facts.LastVerdict = $Matches[1] }
        if ($ln -match 'state=(idle|locked|unknown|degraded)') { $facts.LastStateLog = $Matches[1] }
        if ($ln -match 'detector 采样 mode=(\S+?)\(.*耗时=(\d+)ms') { $facts.DetectorMode = $Matches[1]; $facts.DetectorMs = [int]$Matches[2] }
        if ($ln -match 'ENTER LOCKED')             { $lockedAt = $ln.Substring(0, [Math]::Min(23, $ln.Length)) }
        if ($ln -match 'UNLOCKED done')            { $lockedAt = $null }
        if ($ln -match 'DEGRADED 锁定不完整：期望 (\d+) 台，实际 (\d+) 台（([^）]*)）；原因=(.*?)；来源=') {
            $facts.DegradedExpected = [int]$Matches[1]
            $facts.DegradedActual   = [int]$Matches[2]
            $facts.DegradedRc       = [string]$Matches[3]
            $facts.DegradedDetail   = [string]$Matches[4]
            $facts.DegradedAt       = $ln.Substring(0, [Math]::Min(23, $ln.Length))
            $facts.DegradedCleared  = $false
        }
        if ($ln -match '(\d+)s 内不再尝试锁定（至 (\d{2}:\d{2}:\d{2})') {
            $facts.DegradedBackoff = [int]$Matches[1]
            $facts.DegradedUntil   = [string]$Matches[2]
        }
        if ($ln -match 'STAGE=(veil|full)')        { $facts.LockStage = $Matches[1] }
        if ($ln -match 'veil -> idle|UNLOCKED done|degraded -> idle') { $facts.LockStage = '' }
        if ($ln -match '容忍开关生效')              { $facts.PartialWarn++ }
        if ($ln -match 'degraded -> idle')         { $facts.DegradedCleared = $true }
        if ($ln -match 'degraded 随守护退出结束')   { $facts.DegradedCleared = $true }
    }
    $facts.LockedAt = $lockedAt
    return $facts
}

function Show-Status {
    $facts = Get-LogFacts
    $ov  = Get-OverlayInfo
    $q   = Get-QueryState
    $guards = @(Get-GuardProcessList)

    # status.json 是守护每次状态迁移时写的"当前态"，优先于日志考古：
    # 日志里任何一次历史 degraded / STAGE=veil 都会一直留在尾部，拿它推断当前态会把早已恢复的状态报成故障。
    $stFile = $null
    if (Test-Path -LiteralPath $StatusJsonPath) {
        try { $stFile = (Get-Content -LiteralPath $StatusJsonPath -Raw -Encoding utf8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop) } catch { $stFile = $null }
    }
    $stState = ''
    $stAt = ''
    if ($null -ne $stFile) {
        if ($null -ne $stFile.PSObject.Properties['state']) { $stState = [string]$stFile.state }
        if ($null -ne $stFile.PSObject.Properties['at']) { $stAt = [string]$stFile.at }
    }
    # status.json 若来自已结束的进程（pid 不在了），它就是"上一次运行留下的化石"，不能用来判定当前态 ——
    # 否则上一次 -Simulate / 上一次守护的 degraded 会让 -Status 永远报故障。
    $stPid = 0
    $stStale = $false
    if ($null -ne $stFile -and $null -ne $stFile.PSObject.Properties['pid']) {
        try { $stPid = [int]$stFile.pid } catch { $stPid = 0 }
        if ($stPid -gt 0) {
            $stPidAlive = $false
            try { $stPidAlive = [bool](Get-Process -Id $stPid -ErrorAction Stop) } catch { $stPidAlive = $false }
            if (-not $stPidAlive) { $stStale = $true; $stState = '' }
        }
    }
    # 只在 status.json 缺席（或已失效）时，才允许退回"日志里的 stage"判断
    $veilNow = ($stState -eq 'veil') -or ([string]::IsNullOrEmpty($stState) -and $facts.LockStage -eq 'veil')

    # 锁态判定一律以"产物 + 锁定完整性"为准：任何半锁都不许报 locked
    [void](Import-ExpectedPin)
    $exp = Get-ExpectedLockCount -Q $q
    $chk = Test-LockIntegrity -Q $q -Expected $exp -AllowPartial $AllowPartialLock
    $state = 'idle'
    $stateWhy = ''
    if ($q.Rc -eq 2) {
        $state = 'unknown'
        $stateWhy = '台账为空/损坏/读取失败（不删台账、不动设备）'
    }
    elseif ($q.Rc -eq 0 -and $chk.Complete) {
        $state = 'locked'
        $stateWhy = ("完整性 PASS：期望 {0} 台 = disabled {1}/{2} 台，status 全为 Error" -f $chk.Expected, $chk.Disabled, $chk.Total)
    }
    elseif ($q.Rc -eq 0) {
        $state = 'degraded'
        $stateWhy = ("锁定不完整：期望 {0} 台，实际 {1} 台 <- {2}" -f $chk.Expected, $chk.Disabled, ($chk.Reasons -join '；'))
    }
    elseif ($ov.Alive -and $veilNow) {
        # 渐进锁定第 1..n-1 次确认：只有覆盖层，键鼠从未被锁
        $state = 'veil'
        $stateWhy = '渐进锁定 stage=veil：仅覆盖层遮挡，键鼠未锁（窗口内累计 controlled 未到确认次数，或正在等下一次轮询）'
    }
    elseif ($ov.Alive) {
        $state = 'degraded'
        $stateWhy = '覆盖层在运行但台账无锁定记录（键鼠未锁）'
    }
    elseif ($stState -eq 'degraded' -and $guards.Count -gt 0) {
        # 守护在跑，且它自己写下的当前态就是 degraded -> 正处于降级+退避中
        $state = 'degraded'
        $stateWhy = ("守护在运行，status.json 当前态=degraded（{0}；已回滚并进入退避，等待重试）" -f $stAt)
    }
    elseif ((-not (Test-Path -LiteralPath $StatusJsonPath)) -and $facts.DegradedAt -and -not $facts.DegradedCleared -and $guards.Count -gt 0) {
        # 只有在 status.json 根本不存在（旧版/被手工删除）时才退回日志推断；
        # status.json 存在但已失效时绝不能拿更老的日志去复活一次早已恢复的 degraded。
        $state = 'degraded'
        $stateWhy = '守护在运行；无 status.json，暂按日志中未被清除的 degraded 记录推断（弱证据）'
    }
    elseif ($facts.LastStateLog -eq 'unknown') { $state = 'unknown' }

    $ledText = switch ($q.Rc) {
        0       { ("锁定中（-Query rc=0，count={0}，ownerPid={1}，ownerAlive={2}，source={3}）" -f `
                    $q.Count, $q.OwnerPid, $q.OwnerAlive, $(if ($q.OwnerSource) { $q.OwnerSource } else { '-' })) }
        1       { '未锁定 / 不存在（-Query rc=1，零待恢复记录）' }
        default { ("异常（-Query rc=2）：{0}" -f $(if ($q.Error) { $q.Error } else { '(无 error)' })) }
    }

    # 只有当前确实处于 locked 才报"锁定开始时间"；日志里残留的 ENTER LOCKED 不算（那是上次的记录）
    $lockText =
        if ($state -eq 'locked' -and $facts.LockedAt) { $facts.LockedAt }
        elseif ($state -eq 'locked') { '（锁定中，日志无起始时间，由覆盖层/台账推断）' }
        else { '（未锁定）' }

    Write-Host ''
    Write-Host '=== ToDesk 防窥屏守护 状态 ===' -ForegroundColor Cyan
    $stateText = if ($state -eq 'veil') { 'locked(stage=veil)' } else { $state }
    Write-Host ("  状态              : {0}" -f $stateText)
    if ($stateWhy) { Write-Host ("  状态判定依据      : {0}" -f $stateWhy) -ForegroundColor $(if ($state -eq 'locked') { 'Green' } else { 'Yellow' }) }
    Write-Host ("  锁定开始时间      : {0}" -f $lockText)
    Write-Host ("  覆盖层进程        : {0}" -f $ov.Detail)
    Write-Host ("  device-state.json : {0}" -f $ledText)

    # ---- 期望台数（已钉住）：不再随台账浮动 ----
    $pinFile = Read-ExpectedPin
    if ($null -ne $pinFile) {
        $shP = $pinFile.Hash.Substring(0, [Math]::Min(16, $pinFile.Hash.Length))
        $nowCnt = $script:CandidateNow
        $nowTxt = '（本次未探测）'
        try {
            $snapNow = Get-CandidateSnapshot
            if ($snapNow.Ok) {
                $nowCnt = [int]$snapNow.Count
                $script:CandidateNow = $nowCnt
                $nowTxt = if ($snapNow.Hash -eq $pinFile.Hash) { ("当前候选 {0} 台，哈希一致 ✔" -f $nowCnt) }
                          else { ("当前候选 {0} 台，哈希已变 ✘（钉住值过期：需 -Stop 后 -Start 重新钉住）" -f $nowCnt) }
            }
            else { $nowTxt = ("当前候选探测失败：{0}" -f $snapNow.Detail) }
        }
        catch { $nowTxt = '当前候选探测异常' }
        $pinLine = "期望台数（已钉住） : {0} 台  钉住于 {1}  候选哈希 {2}…" -f $pinFile.Pinned, $pinFile.At, $shP
        Write-Host ("  " + $pinLine) -ForegroundColor Green
        Write-Host ("  钉住文件          : {0}  {1}" -f $ExpectedPinPath, $nowTxt) -ForegroundColor $(if ($nowTxt -match '哈希一致') { 'Green' } else { 'Yellow' })
    }
    elseif ($ExpectedDeviceCount -gt 0) {
        Write-Host ("  期望台数（已钉住） : 未钉住（本次用 -ExpectedDeviceCount {0} 显式指定）" -f $ExpectedDeviceCount) -ForegroundColor Yellow
    }
    else {
        Write-Host ("  期望台数（已钉住） : 未钉住（{0} 不存在）-> 期望台数会退回台账条目数，这正是旧的静默假防护路径" -f $ExpectedPinPath) -ForegroundColor Red
    }
    $stageNow = if ($state -eq 'veil') { 'veil' } elseif ($state -eq 'locked' -and $null -ne $stFile -and $stFile.PSObject.Properties['stage']) { [string]$stFile.stage } else { '' }
    if ($state -eq 'locked' -and [string]::IsNullOrEmpty($stageNow)) { $stageNow = 'full' }
    # 守护进程真正生效的参数在 status.json 里（本命令自己的 -ConfirmStreak 是默认值，别拿它冒充）
    $cStreak = $ConfirmStreak
    $cWin = $ConfirmWindowSec
    $cHits = 0
    if ($null -ne $stFile -and $null -ne $stFile.PSObject.Properties['confirmStreak']) { try { $cStreak = [int]$stFile.confirmStreak } catch { } }
    if ($null -ne $stFile -and $null -ne $stFile.PSObject.Properties['confirmWindowSec']) { try { $cWin = [int]$stFile.confirmWindowSec } catch { } }
    if ($null -ne $stFile -and $null -ne $stFile.PSObject.Properties['controlledStreak']) { try { $cHits = [int]$stFile.controlledStreak } catch { } }
    if ($stageNow) {
        Write-Host ("  锁定阶段(stage)   : {0}{1}" -f $stageNow, $(if ($stageNow -eq 'veil') { ("（渐进锁定：窗口内累计未到 {0} 轮，键鼠未锁）" -f $cStreak) } else { '（完整锁定）' })) -ForegroundColor Yellow
    }
    # 窗口内 controlled 轮数：排障必看（真机 11:07「永远回到第 1 次」就发生在这里）
    Write-Host ("  窗口内 controlled : {0} 轮 / 窗口 {1}s（VeilAt {2} / Confirm {3}）{4}" -f `
            $cHits, $cWin, $VeilAtStreak, $cStreak, $(if ($stStale) { '（历史，来自已结束进程）' } else { '' })) -ForegroundColor DarkGray
    if ($stStale) {
        Write-Host ("  状态文件时效      : status.json 来自已结束的进程 pid={0}（{1}）-> 不用于当前态判定" -f $stPid, $stAt) -ForegroundColor DarkGray
    }
    # hold 剩余：守护进程真正生效的 -HoldLockSec 与最后 controlled 时刻都在 status.json 里
    $holdSecNow = $HoldLockSec; $holdIdleSecNow = $HoldIdleSec
    $holdRemainNow = 0; $holdIdleRemainNow = 0; $holdAtText = '（无 controlled 记录）'
    if ($null -ne $stFile) {
        # 参数与"最后 controlled 时刻"是已经发生的历史事实：status.json 过期了也照读（事故复盘要用）
        if ($null -ne $stFile.PSObject.Properties['holdLockSec']) { try { $holdSecNow = [int]$stFile.holdLockSec } catch { } }
        if ($null -ne $stFile.PSObject.Properties['holdIdleSec']) { try { $holdIdleSecNow = [int]$stFile.holdIdleSec } catch { } }
        if ($null -ne $stFile.PSObject.Properties['lastControlledAt'] -and $stFile.lastControlledAt) {
            try { $holdAtText = ([datetime]::Parse([string]$stFile.lastControlledAt)).ToString('HH:mm:ss') } catch { $holdAtText = [string]$stFile.lastControlledAt }
            if ($stStale) { $holdAtText += '（历史，来自已结束进程）' }
        }
        # 剩余秒数只在"写它的进程还活着"时才有意义
        if (-not $stStale) {
            if ($null -ne $stFile.PSObject.Properties['holdRemainSec']) { try { $holdRemainNow = [int]$stFile.holdRemainSec } catch { } }
            if ($null -ne $stFile.PSObject.Properties['holdIdleRemainSec']) { try { $holdIdleRemainNow = [int]$stFile.holdIdleRemainSec } catch { } }
        }
        # status.json 是上一轮写的：剩余秒数随真实时间递减，这里按写盘时刻推一次，别报一个过期的剩余值
        if ($null -ne $stFile.PSObject.Properties['at'] -and $stFile.at) {
            try {
                $decr = ((Get-Date) - [datetime]::Parse([string]$stFile.at)).TotalSeconds
                if ($holdRemainNow -gt 0) { $holdRemainNow = [Math]::Max(0, [int]([Math]::Ceiling($holdRemainNow - $decr))) }
                if ($holdIdleRemainNow -gt 0) { $holdIdleRemainNow = [Math]::Max(0, [int]([Math]::Ceiling($holdIdleRemainNow - $decr))) }
            }
            catch { }
        }
    }
    $holdCol = if ($holdSecNow -le 0 -and $holdIdleSecNow -le 0) { '0 / 0（两档都关闭：非 controlled 立刻解锁）' }
               else { ("session_unknown {0}s / idle {1}s（-HoldLockSec {2} / -HoldIdleSec {3}；最后 controlled = {4}）" -f `
                       $holdRemainNow, $holdIdleRemainNow, $holdSecNow, $holdIdleSecNow, $holdAtText) }
    Write-Host ("  hold 剩余(秒)     : {0}" -f $holdCol) -ForegroundColor $(if (($holdRemainNow -gt 0) -or ($holdIdleRemainNow -gt 0)) { 'Yellow' } else { 'DarkGray' })
    $apNow = $AllowPartialLock
    if ($null -ne $stFile -and -not $stStale -and $null -ne $stFile.PSObject.Properties['allowPartialLock']) { try { $apNow = [int]$stFile.allowPartialLock } catch { } }
    if ($facts.PartialWarn -gt 0 -or $apNow -gt 0) {
        Write-Host ("  容忍开关          : -AllowPartialLock {0}；日志中「容忍开关生效」出现 {1} 次" -f $apNow, $facts.PartialWarn) -ForegroundColor Yellow
    }
    # 只在"锁定确实该在"的场合展示完整性：idle 时台账本来就是空的，
    # 钉住值让 $chk.Expected 恒 >0，不加这个门就会出现"idle 却说完整性不完整"的红字误导。
    if ($q.Rc -eq 0 -or $state -in @('locked', 'veil', 'degraded')) {
        Write-Host ("  锁定完整性        : 期望 {0} 台 / 已封锁 {1} 台（PnP 实况 {2} 台 + 键盘钩子 {3}）/ 台账 {4} 条 -> {5}" -f `
                $chk.Expected, $chk.Disabled, $chk.PnpLocked, $(if ($chk.KbdLocked) { '存活' } else { '未生效' }), $chk.Total, `
            $(if ($chk.Complete) { '完整' } else { '不完整' })) `
            -ForegroundColor $(if ($chk.Complete) { 'Green' } else { 'Red' })
        if (-not $chk.Complete) {
            foreach ($r in @($chk.Reasons | Select-Object -First 4)) { Write-Host ("                     - {0}" -f $r) -ForegroundColor Red }
        }
    }
    # degraded 明细：只有当前态确实为 degraded 才展示（历史日志不再冒充当前故障）；
    # 有 status.json 就用它的结构化字段（更快、且带 partialLock/missing/退避剩余）。
    if ($state -eq 'degraded') {
        $dExp = $facts.DegradedExpected; $dAct = $facts.DegradedActual; $dRc = $facts.DegradedRc
        $dDetail = $facts.DegradedDetail; $dAt = $facts.DegradedAt
        if ($null -ne $stFile -and $stState -eq 'degraded') {
            try { $dExp = [int]$stFile.expected } catch { }
            try { $dAct = [int]$stFile.actual } catch { }
            if ($null -ne $stFile.PSObject.Properties['reason']) { $dDetail = [string]$stFile.reason }
            $dAt = $stAt
            $dRc = $(if ($null -ne $stFile.PSObject.Properties['partialLock'] -and $stFile.partialLock) { 'partialLock（容忍开关）' } else { '未发生 Apply 或 Apply 后校验失败' })
            if ($null -ne $stFile.PSObject.Properties['backoffRemainSec']) {
                Write-Host ("  degraded 退避剩余 : {0}s（共 {1}s）" -f [int]$stFile.backoffRemainSec, [int]$stFile.backoffSec) -ForegroundColor Yellow
            }
        }
        $reasonText = ("期望 {0} 台，实际 {1} 台；{2}" -f $dExp, $dAct, $(if ($dRc) { $dRc } else { '未发生 Apply' }))
        $untilText = '（日志无退避截止时间）'
        if ($facts.DegradedUntil) {
            $nowTxt = (Get-Date).ToString('HH:mm:ss')
            $untilText = if ($facts.DegradedCleared) { "（退避已解除：degraded -> idle）" }
            else {
                $rem = [int](([datetime]::ParseExact($facts.DegradedUntil, 'HH:mm:ss', $null) - (Get-Date)).TotalSeconds)
                if ($rem -gt 0) { "（{0}s 退避中，剩余约 {1}s，至 {2}；当前 {3}）" -f $facts.DegradedBackoff, $rem, $facts.DegradedUntil, $nowTxt }
                else { "（{0}s 退避已到期，下一次 controlled 会重试锁定；当前 {1}）" -f $facts.DegradedBackoff, $nowTxt }
            }
        }
        Write-Host ("  degraded 最近失败 : {0}{1}" -f $reasonText, $untilText) -ForegroundColor Yellow
        if ($dDetail) { Write-Host ("  degraded 详细原因 : {0}" -f $dDetail) -ForegroundColor Yellow }
        Write-Host ("  degraded 时间     : {0}" -f $dAt) -ForegroundColor Yellow
        Write-Host ("  degraded 状态文件 : {0}" -f $StatusJsonPath) -ForegroundColor Yellow
    }
    Write-Host ("  detector 最近verdict: {0}" -f $(if ($facts.LastVerdict) { $facts.LastVerdict } else { '（无记录）' }))
    Write-Host ("  守护进程          : {0}" -f $(if ($guards.Count -gt 0) { ($guards | ForEach-Object { $_.ProcessId }) -join ',' } else { '未运行' }))
    Write-Host ("  detector 脚本     : {0}（存在={1}）" -f $DetectorPath, (Test-Path -LiteralPath $DetectorPath))
    Write-Host ("  detector 调用     : {0}" -f $(if ($facts.DetectorMode) { "{0}（最近一次 {1}ms）" -f $facts.DetectorMode, $facts.DetectorMs } else { "（日志无 PERF 记录；本进程默认 {0}）" -f $script:DetectorMode }))
    Write-Host ("  日志              : {0}" -f $LogFile)

    if ($facts.LastStateLog -eq 'locked' -and $state -ne 'locked') {
        Write-Host '  [警告] 日志最后一次记录为 locked，但覆盖层/台账均已不存在（可能被手工清理或上次 UNLOCK 异常）' -ForegroundColor Yellow
    }
    if ($facts.LockedAt -and $state -ne 'locked') {
        Write-Host ("  [提示] 日志里最近一次 LOCKED 起始于 {0}，之后没有 UNLOCKED 记录（演练/异常残留），当前按产物判定为未锁定" -f $facts.LockedAt) -ForegroundColor DarkGray
    }
    Write-Host ''

    Write-TPLog ("STATUS 查询：state={0} overlay={1} ledger={2}" -f $state, $ov.Detail, $ledText) 'INFO'
}

# ---------------------------------------------------------------- -Simulate
function Convert-TokenToSample {
    param([string]$Token, [int]$Index)
    $parts = $Token.Split('@')
    $base = $parts[0].Trim().ToLowerInvariant()
    $opts = @{}
    for ($k = 1; $k -lt $parts.Count; $k++) {
        $kv = $parts[$k].Split('=')
        if ($kv.Count -eq 2) { $opts[$kv[0].Trim().ToLowerInvariant()] = $kv[1].Trim() }
    }

    # @elapsed=N：把模拟时钟往前推 N 秒（证明 -HoldLockSec 窗口到期/未到期两种行为）
    if ($opts.ContainsKey('elapsed')) {
        if ($null -eq $script:SimClockBase) { $script:SimClockBase = Get-Date }
        $script:SimElapsedSec += [double]$opts['elapsed']
        Write-Host ("      (inject) 模拟时钟 +{0}s -> t+{1}s（相对演练起点）" -f $opts['elapsed'], $script:SimElapsedSec)
    }

    # 注入项：模拟覆盖层意外消失 / 指定动作退出码
    if ($opts.ContainsKey('overlaydead') -and $opts['overlaydead'] -eq '1') {
        Write-Host '      (inject) 覆盖层被杀 -> SimOverlay=false'
        $script:SimOverlay = $false
    }
    $script:SimApplyRc   = if ($opts.ContainsKey('applyrc'))   { [int]$opts['applyrc'] }   else { $null }
    $script:SimRestoreRc = if ($opts.ContainsKey('restorerc')) { [int]$opts['restorerc'] } else { $null }
    # 强制 -Query 的退出码（0 锁 / 1 未锁 / 2 台账异常），未指定则由 SimLedger 推导
    $script:SimQueryRc   = if ($opts.ContainsKey('queryrc'))   { [int]$opts['queryrc'] }   else { $null }
    # @candtotal=N：本次期望的候选台数（默认 6 = 本机候选集合）
    $script:SimCandidateTotal = if ($opts.ContainsKey('candtotal')) { [int]$opts['candtotal'] } else { 6 }
    # @querycount=N：伪造"-Query 只看到 N 台真的被禁用"（演练锁定不完整）
    $script:SimQueryCountFix = if ($opts.ContainsKey('querycount')) { [int]$opts['querycount'] } else { $null }
    # @ledgertotal=N：伪造"台账里只有 N 条记录"（= Apply 时枚举漏掉一台；用于证明钉住值不跟着变小）
    $script:SimLedgerTotal = if ($opts.ContainsKey('ledgertotal')) { [int]$opts['ledgertotal'] } else { $null }
    # @kbdclass=N：最后 N 台按键盘封锁层（class='Keyboard' + LL 钩子）建模
    $script:SimKbdClass = if ($opts.ContainsKey('kbdclass')) { [int]$opts['kbdclass'] } else { 0 }
    # @hook=dead：伪造"台账声明了键盘封锁层但钩子进程已死"
    $script:SimHookDead = ($opts.ContainsKey('hook') -and $opts['hook'] -eq 'dead')

    # 钉住值：模拟态在本步解析时钉住（= 本步的候选台数），用来演示"台账变小也不降低 N"
    # @pin=N：钉住值显式指定（与 @candtotal 解耦）。注意"钉住值过期"的真实形状是
    # 【钉住时的候选集合】与【当前候选集合】不同 —— 所以台数与哈希都要按 N 算，
    # 只改台数不改哈希等于"同一批设备改了期望值"，不会触发漂移判定。
    $script:PinnedExpected    = if ($opts.ContainsKey('pin')) { [int]$opts['pin'] } else { [int]$script:SimCandidateTotal }
    $script:PinnedHash        = (Get-CandidateHash -Candidates (New-SimCandidateSet -Total ([int]$script:PinnedExpected) -Kbd ([int]$script:SimKbdClass)))
    $script:PinnedAt          = (Get-Date).ToString('o')
    $script:PinDrift          = $false
    $script:EffectiveExpected = [int]$script:PinnedExpected
    $script:CandidateNow      = [int]$script:PinnedExpected

    # @expire=1：把 degraded 退避截止时间推到过去（演练"退避结束后重试"）
    if ($opts.ContainsKey('expire') -and $opts['expire'] -eq '1') {
        Write-Host '      (inject) degraded 退避立即到期 -> 允许重新尝试锁定'
        $script:DegradedUntil = if ($script:DegradedAt) { $script:DegradedAt.AddSeconds(-1) } else { (Get-Date).AddSeconds(-1) }
    }

    switch ($base) {
        'idle'            { return New-Sample -Ok $true -Verdict 'idle' -Raw 'sim' }
        'controlled'      { return New-Sample -Ok $true -Verdict 'controlled' -Raw 'sim' }
        'local_control'   { return New-Sample -Ok $true -Verdict 'local_control' -Raw 'sim' }
        'session_unknown' { return New-Sample -Ok $true -Verdict 'session_unknown' -Raw 'sim' }
        'badjson'         { return New-Sample -Ok $false -Kind 'badjson' -Raw '{"oops":' }
        'timeout'         { return New-Sample -Ok $false -Kind 'timeout' -Raw ("超过 {0}s 未返回" -f $DetectorTimeoutSec) }
        'crash'           { return New-Sample -Ok $false -Kind 'exit=1' -Raw 'simulated crash' }
        'missing'         { return New-Sample -Ok $false -Kind 'missing' -Raw 'simulated missing detector' }
        'cooldown'        { return [pscustomobject]@{ Ok = $false; Verdict = ''; Kind = 'cooldown'; Raw = 'sim' } }
        default {
            Write-Host ("[Simulate] 第 {0} 个 token 无法识别：'{1}'" -f $Index, $Token) -ForegroundColor Red
            Write-Host '  可用 token: idle | controlled | local_control | session_unknown | badjson | timeout | crash | missing | cooldown'
            Write-Host '  可选修饰：@applyrc=N  @restorerc=N  @queryrc=N  @overlaydead=1  @querycount=N  @candtotal=N  @ledgertotal=N  @pin=N  @expire=1  @kbdclass=N  @hook=dead  @elapsed=N'
            exit 2
        }
    }
}

function Invoke-Simulation {
    param([string]$Sequence)

    $tokens = @($Sequence.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    if ($tokens.Count -eq 0) { Write-Host '[Simulate] 事件序列为空'; exit 2 }

    Write-Host ''
    Write-Host ('=== 状态机演练：{0} 个事件，DryRun={1} ===' -f $tokens.Count, $script:DryRunNow) -ForegroundColor Cyan
    # 只要序列里出现 @elapsed，整个演练就切到模拟时钟：否则前面几轮的 LastControlledAt 是真实时钟、
    # 后面的 @elapsed 是模拟时钟，两者相减出来的"距最后 controlled"毫无意义。
    if (@($tokens | Where-Object { $_ -match '@elapsed' }).Count -gt 0) {
        $script:SimClockBase = Get-Date
        Write-Host '  （序列含 @elapsed -> 全程使用模拟时钟）' -ForegroundColor DarkGray
    }
    Write-TPLog ("SIMULATE 开始：{0}（DryRun={1}，-HoldLockSec={2}）" -f ($tokens -join ','), $script:DryRunNow, $HoldLockSec) 'INFO'

    $i = 0
    foreach ($tok in $tokens) {
        $i++
        $script:StepLabel = "step$i"
        Write-Host ''
        Write-Host ("--- 步骤 {0}/{1}：注入 {2} ---" -f $i, $tokens.Count, $tok) -ForegroundColor Green
        Write-TPLog ("SIMULATE 步骤 {0}/{1} 注入 {2}" -f $i, $tokens.Count, $tok) 'INFO'
        $sample = Convert-TokenToSample -Token $tok -Index $i
        $before = $script:State
        $actBefore = $script:ActionSeq
        Invoke-Step -Sample $sample -Origin ("sim#{0}" -f $i)
        $newActs = $script:ActionSeq - $actBefore
        Write-Host ("      state: {0} -> {1}{2}" -f $before, $script:State, $(if ($newActs -eq 0) { '   (无动作)' } else { '' }))
        $script:SimApplyRc = $null
        $script:SimRestoreRc = $null
        $script:SimQueryRc = $null
        $script:SimQueryCountFix = $null
        $script:SimLedgerTotal = $null
        $script:SimKbdClass = 0
        $script:SimHookDead = $false
    }

    # ---- 时间线汇总
    Write-Host ''
    Write-Host '=== 动作时间线（按实际下命令的顺序）===' -ForegroundColor Cyan
    if ($script:ActionSeq -eq 0) {
        Write-Host '  （无任何动作）'
    }
    else {
        foreach ($a in $script:Actions) {
            $dry = if ($a.DryRun) { '[dryrun]' } else { '[REAL]  ' }
            Write-Host ('  #{0,-2} {1,-8} {2} {3,-28} reason={4}' -f $a.Seq, $a.Step, $dry, $a.Command, $a.Reason)
        }
    }

    $shows   = @($script:Actions | Where-Object { $_.Command -match 'overlay\.ps1 -Show' })
    $applies = @($script:Actions | Where-Object { $_.Command -match 'inputlock\.ps1 -Apply' })
    $restores= @($script:Actions | Where-Object { $_.Command -match 'inputlock\.ps1 -Restore' })
    $hides   = @($script:Actions | Where-Object { $_.Command -match 'overlay\.ps1 -Hide' })

    Write-Host ''
    Write-Host ('  统计：show={0} apply={1} restore={2} hide={3}' -f $shows.Count, $applies.Count, $restores.Count, $hides.Count)
    $withOwner = @($applies | Where-Object { $_.Command -match '^inputlock\.ps1 -Apply -OwnerPid \d+' })
    $noWdog    = @($script:Actions | Where-Object { $_.Command -match '\-NoWatchdog' })
    $shapeOk = ($noWdog.Count -eq 0 -and $withOwner.Count -eq $applies.Count)
    Write-Host ('  Apply 形态校验：-OwnerPid 显式={0}/{1} 条，-NoWatchdog={2} 条 -> {3}' -f `
            $withOwner.Count, $applies.Count, $noWdog.Count, $(if ($shapeOk) { 'PASS（owner=守护自身 PID，看门狗随之拉起）' } else { 'FAIL' })) `
        -ForegroundColor $(if ($shapeOk) { 'Green' } else { 'Red' })
    if ($hides.Count -gt 0 -and $restores.Count -gt 0) {
        $okOrder = ($restores[0].Seq -lt $hides[0].Seq)
        Write-Host ('  解锁顺序校验：Restore #{0} < Hide #{1} -> {2}' -f `
                $restores[0].Seq, $hides[0].Seq, $(if ($okOrder) { 'PASS（先恢复键鼠再撤覆盖层）' } else { 'FAIL' })) `
            -ForegroundColor $(if ($okOrder) { 'Green' } else { 'Red' })
    }

    # ---- 锁定完整性 / degraded 校验
    $checks = @($script:Actions | Where-Object { $_.Name -eq 'query-check' })
    $degrades = @($script:Actions | Where-Object { $_.Command -match 'inputlock\.ps1 -Restore' -and $_.Reason -eq 'degraded-rollback' })
    Write-Host ''
    Write-Host '=== 锁定完整性 / degraded 校验 ===' -ForegroundColor Cyan
    Write-Host ('  Query 完整性校验次数：{0}' -f $checks.Count)
    if ($script:DegradedAt) {
        Write-Host ('  最近一次 degraded：期望 {0} 台，实际 {1} 台，{2}（原因：{3}）' -f `
                $script:DegradedExpected, $script:DegradedActual, `
            $(if ($script:DegradedApplyRc) { $script:DegradedApplyRc } else { '未发生 Apply' }), $script:DegradedReason)
        Write-Host ('  回滚动作数      ：Restore(degraded-rollback)={0}  Hide(degraded-rollback)={1}' -f `
                $degrades.Count, @($script:Actions | Where-Object { $_.Command -match 'overlay\.ps1 -Hide' -and $_.Reason -eq 'degraded-rollback' }).Count)
        # 退避期是否被违反：degraded 之后是否又下了 Apply
        $degSeq = ($script:Actions | Where-Object { $_.Reason -eq 'degraded-rollback' -and $_.Command -match 'inputlock\.ps1 -Restore' } |
            Select-Object -First 1).Seq
        $retrySeq = $script:DegradedRetrySeq
        $inBackoff = @($applies | Where-Object { $null -ne $degSeq -and $_.Seq -gt $degSeq -and ($null -eq $retrySeq -or $_.Seq -lt $retrySeq) })
        $afterRetry = 0
        if ($null -ne $retrySeq) { $afterRetry = @($applies | Where-Object { $_.Seq -ge $retrySeq }).Count }
        $backoffOk = ($inBackoff.Count -eq 0)
        $tail = if ($null -ne $retrySeq) { "；退避期满后依规重试 Apply {0} 次（首动作序号>={1}）" -f $afterRetry, $retrySeq } else { '' }
        Write-Host ('  退避遵守校验：退避期内 Apply 次数={0} -> {1}{2}' -f $inBackoff.Count, $(if ($backoffOk) { 'PASS（退避期内不再尝试锁定）' } else { 'FAIL' }), $tail) `
            -ForegroundColor $(if ($backoffOk) { 'Green' } else { 'Red' })
    }
    else {
        Write-Host '  未进入 degraded（锁定完整性校验从未失败）'
    }
    # ---- 渐进锁定（stage）校验
    Write-Host ''
    Write-Host '=== 渐进锁定 / stage 变化 ===' -ForegroundColor Cyan
    Write-Host ("  确认阈值 -ConfirmStreak = {0}（窗口 {1}s 内累计到第 {0} 轮 controlled 才 Apply 设备）" -f $ConfirmStreak, $ConfirmWindowSec)
    Write-Host ("  窗口内 controlled 轮数 = {0}（窗口 {1}s，VeilAt {2} / Confirm {3}）" -f `
            $script:MaxControlledWindow, $ConfirmWindowSec, $VeilAtStreak, $ConfirmStreak)
    if ($VeilAtStreak -le 1) {
        Write-Host '  遮挡阈值 -VeilAtStreak = 1（无静默档：第 1 次确认就 overlay -Show = 旧行为）'
    }
    else {
        Write-Host ("  遮挡阈值 -VeilAtStreak = {0}（第 1..{1} 次 controlled 只记日志、屏幕零变化；第 {0} 次起才 overlay -Show）" -f `
                $VeilAtStreak, ($VeilAtStreak - 1))
    }
    $holdLastText = if ($null -ne $script:LastControlledAt) { ([datetime]$script:LastControlledAt).ToString('HH:mm:ss') } else { '（从未 controlled）' }
    Write-Host ("  锁定迟滞 · session_unknown 档 -HoldLockSec = {0}（{1}）" -f `
            $HoldLockSec, $(if ($HoldLockSec -le 0) { '关闭：session_unknown 立刻按原逻辑解锁' } else { "会话进行中/没人输入：距最后 controlled 不足 {0}s 时保持锁定" -f $HoldLockSec }))
    Write-Host ("  锁定迟滞 · idle 档 -HoldIdleSec = {0}（{1}）" -f `
            $HoldIdleSec, $(if ($HoldIdleSec -le 0) { '关闭：会话一结束立刻还屏' } else { "会话已结束：只留 {0}s 吃瞬时抖动，超过立刻 Restore→Hide" -f $HoldIdleSec }))
    Write-Host ("  HOLD 拦下的轮数 = {0}（session_unknown 档 {1} / idle 档 {2}）；最后 controlled = {3}" -f `
            $script:HoldCount, $script:HoldCountUnknown, $script:HoldCountIdle, $holdLastText)
    if ($script:StageHistory.Count -eq 0) {
        Write-Host '  （无 stage 变化）'
    }
    else {
        foreach ($h in $script:StageHistory) {
            Write-Host ('  {0,-7} stage -> {1,-6} {2}' -f $(if ($h.Step) { $h.Step } else { '-' }), $(if ($h.Stage) { $h.Stage } else { '(idle)' }), $h.Why)
        }
    }
    # 首个 Apply 的序号 vs 首个 Show 的序号：确认"前 n-1 次只有 Show"
    $firstShow = ($shows | Select-Object -First 1)
    $firstApply = ($applies | Select-Object -First 1)
    # 不变量 1：首个遮挡（overlay -Show）不得早于第 VeilAtStreak 次确认 —— 第 1 次误报必须屏幕零变化
    if ($firstShow) {
        $sNum = 0
        if ($firstShow.Step -match 'step(\d+)') { $sNum = [int]$Matches[1] }
        if ($sNum -gt 0) {
            $okShow = ($sNum -ge $VeilAtStreak)
            Write-Host ('  首个 overlay -Show 在 step{0}（要求 >= step{1} = 第 {2} 次确认）；其前设备动作 {3} 次 -> {4}' -f `
                    $sNum, $VeilAtStreak, $VeilAtStreak, @($applies | Where-Object { $_.Seq -lt $firstShow.Seq }).Count, `
                $(if ($okShow) { 'PASS（第 1 次确认不黑屏）' } else { 'FAIL' })) `
                -ForegroundColor $(if ($okShow) { 'Green' } else { 'Red' })
        }
    }
    else {
        Write-Host ('  全程 0 次 overlay -Show（未达遮挡门槛 -VeilAtStreak {0}）-> PASS（屏幕始终无变化）' -f $VeilAtStreak) -ForegroundColor Green
    }
    if ($firstApply) {
        # 不变量：首个设备动作（Apply）必须出现在"第 ConfirmStreak 次确认"或之后；
        # 它之前只允许有 overlay -Show（不许有任何设备级动作）。
        $stepNum = 0
        if ($firstApply.Step -match 'step(\d+)') { $stepNum = [int]$Matches[1] }
        $devBefore = @($script:Actions | Where-Object { $_.Seq -lt $firstApply.Seq -and $_.Name -eq 'inputlock -Apply' }).Count
        $showsBefore = @($shows | Where-Object { $_.Seq -lt $firstApply.Seq }).Count
        if ($stepNum -gt 0) {
            $ok = ($stepNum -ge $ConfirmStreak -and $devBefore -eq 0)
            Write-Host ('  首个 Apply 在 step{0}（要求 >= step{1} = 第 {2} 次确认）；其前 overlay -Show {3} 次、设备动作 {4} 次 -> {5}' -f `
                    $stepNum, $ConfirmStreak, $ConfirmStreak, $showsBefore, $devBefore, `
                $(if ($ok) { 'PASS（前 n-1 次只遮挡，够了才锁）' } else { 'FAIL' })) `
                -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
        }
        else {
            Write-Host ('  首个 Apply 动作 #{0}（非演练模式无 step 标签）；其前 overlay -Show {1} 次、设备动作 {2} 次' -f `
                    $firstApply.Seq, $showsBefore, $devBefore)
        }
    }
    Write-Host ("  期望台数（已钉住）: {0} 台；候选哈希 {1}…" -f $script:PinnedExpected, $script:PinnedHash.Substring(0, [Math]::Min(12, $script:PinnedHash.Length)))
    Write-Host ("  partialLock       : {0}{1}" -f $script:PartialLock, $(if ($script:PartialLock) { ("  缺失 " + @($script:PartialMissing).Count + " 项：" + ((@($script:PartialMissing) | Select-Object -First 3) -join '; ')) } else { '' }))

    Write-Host ''
    Write-Host ("  最终状态：{0}   overlay={1} ledger={2}   stage={3}" -f $script:State, $script:SimOverlay, $script:SimLedger, $(if ($script:LockStage) { $script:LockStage } else { '(none)' }))
    Write-Host ''
    Write-TPLog ("SIMULATE 结束：最终 state={0} overlay={1} ledger={2} 动作数={3}" -f `
            $script:State, $script:SimOverlay, $script:SimLedger, $script:ActionSeq) 'INFO'
}

# ---------------------------------------------------------------- 入口
try {
    switch ($PSCmdlet.ParameterSetName) {
        'Start'    { Start-Guard }
        'Stop'     { Stop-Guard }
        'Simulate' { Invoke-Simulation -Sequence $Simulate }
        default    { Show-Status }
    }
}
catch {
    Write-TPLog ("未捕获异常：{0} :: {1}`n{2}" -f $_.Exception.GetType().FullName, $_.Exception.Message, $_.ScriptStackTrace) 'ERROR'
    Write-Host ("[todesk-privacy] 未捕获异常：{0}" -f $_.Exception.Message)
    exit 1
}
exit 0
