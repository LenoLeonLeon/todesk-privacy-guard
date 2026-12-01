<#
.SYNOPSIS
  inputlock 看门狗：owner 进程消失或超时 → 立刻调用 inputlock.ps1 -Restore，然后退出。

.DESCRIPTION
  设计目标：owner（执行 -Apply 的进程）无论正常结束、异常崩溃还是被强杀，本机都不会永久失去键鼠。

  轮询逻辑（每 PollMs）：
    1. device-state.json 不存在      → 已经没有待恢复设备，直接退出 0（幂等，不做多余动作）
    2. 无待恢复条目                  → 同上
    3. OwnerPid 进程已不存在          → 触发 Restore（reason=owner-exit）
    4. 已运行 >= TimeoutSec          → 触发 Restore（reason=timeout）
    5. 已运行 >= TimeoutSec + 60     → 硬上限，无论如何 Restore 并退出（reason=hard-cap）

  退出码：0 无需动作或恢复成功；2 参数错误；5 恢复失败（具体错误见日志）。

.NOTES
  只调用 inputlock.ps1 -Restore，不重复实现恢复逻辑；日志写 tools\inputlock.log。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][int]$OwnerPid,
    [Parameter(Mandatory = $true)][int]$TimeoutSec,
    [int]$PollMs = 2000
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

# ---- 参数校验
if ($OwnerPid -le 0) {
    Write-Host "[watchdog] 参数错误：-OwnerPid 必须是正整数（收到 $OwnerPid）"
    exit 2
}
if ($OwnerPid -eq $PID) {
    Write-Host "[watchdog] 参数错误：-OwnerPid 不能是看门狗自己（$PID）"
    exit 2
}
if ($TimeoutSec -le 0) {
    Write-Host "[watchdog] 参数错误：-TimeoutSec 必须 > 0（收到 $TimeoutSec）"
    exit 2
}
if ($TimeoutSec -gt 86400) {
    Write-Host "[watchdog] 参数错误：-TimeoutSec 上限 86400 秒（收到 $TimeoutSec）"
    exit 2
}
if ($PollMs -lt 250 -or $PollMs -gt 60000) {
    Write-Host "[watchdog] 参数错误：-PollMs 必须在 250..60000 之间（收到 $PollMs）"
    exit 2
}

$ScriptDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$StatePath  = Join-Path $ScriptDir 'device-state.json'
$LogPath    = Join-Path $ScriptDir 'inputlock.log'
$RestoreScript = Join-Path $ScriptDir 'inputlock.ps1'
$SelfPid    = $PID
$HardCapSec = $TimeoutSec + 60

function Write-WLog {
    param([string]$Message, [string]$Level = 'WDOG')
    $line = '[{0}] [{1}] {2} (watchdogPid={3}, ownerPid={4})' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message, $SelfPid, $OwnerPid
    try { Add-Content -Path $LogPath -Value $line -Encoding utf8 } catch { }
    Write-Host $line
}

function Test-OwnerAlive {
    $p = Get-Process -Id $OwnerPid -ErrorAction SilentlyContinue
    if ($null -eq $p) { return $false }
    # 记录里若有 ownerStartTime，则防 PID 复用：启动时间差 > 2s 视为不是同一个进程
    $state = $null
    if (Test-Path -LiteralPath $StatePath) {
        try {
            $raw = Get-Content -LiteralPath $StatePath -Raw -Encoding utf8
            if (-not [string]::IsNullOrWhiteSpace($raw)) { $state = $raw | ConvertFrom-Json }
        }
        catch { }
    }
    if ($null -ne $state -and $state.ownerStartTime) {
        try {
            # ConvertFrom-Json 会把 ISO 时间串自动转成 DateTime，两种形态都要认
            $rs = $state.ownerStartTime
            if ($rs -is [datetime]) { $recorded = $rs } else { $recorded = [datetime]::Parse([string]$rs) }
            if ([math]::Abs(($p.StartTime - $recorded).TotalSeconds) -gt 2) {
                Write-WLog ("ownerPid={0} 已被复用于其它进程（启动时间不符），按'owner 已消失'处理" -f $OwnerPid) 'WDOG'
                return $false
            }
        }
        catch { }
    }
    return $true
}

function Get-LedgerState {
    if (-not (Test-Path -LiteralPath $StatePath)) { return $null }
    try {
        $raw = Get-Content -LiteralPath $StatePath -Raw -Encoding utf8
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    }
    catch { return $null }
}

# 本看门狗是否仍拥有当前台账：'mine' | 'gone' | 'other'
# 台账"换代"保护：本看门狗只对自己那一代台账负责。否则会出现"旧看门狗把新一代的锁解开"的互相打架 ——
# 上层守护杀掉旧 owner 后重新 -Apply，旧看门狗醒来仍按自己那个死 owner 判定，立刻 Restore 把刚落下的锁解掉。
function Test-LedgerMine {
    param($St)
    if ($null -eq $St) { return 'gone' }

    $recOwner = $null
    if ($null -ne $St.PSObject.Properties['ownerPid'] -and $null -ne $St.ownerPid) { $recOwner = [int]$St.ownerPid }
    if ($null -ne $recOwner -and $recOwner -ne $OwnerPid) {
        Write-WLog ("台账 ownerPid={0} 与本看门狗监视的 -OwnerPid={1} 不一致 —— 台账已被新一代 -Apply 覆盖，本看门狗不再干预" -f $recOwner, $OwnerPid) 'WDOG'
        return 'other'
    }

    $recWdog = $null
    if ($null -ne $St.PSObject.Properties['watchdogPid'] -and $null -ne $St.watchdogPid) { $recWdog = [int]$St.watchdogPid }
    if ($null -ne $recWdog -and $recWdog -ne $SelfPid) {
        $other = Get-Process -Id $recWdog -ErrorAction SilentlyContinue
        if ($null -ne $other) {
            Write-WLog ("台账 watchdogPid={0} 是另一个存活看门狗 —— 监视权归它，本看门狗不再干预" -f $recWdog) 'WDOG'
            return 'other'
        }
        Write-WLog ("台账 watchdogPid={0} 已不存在 —— 本看门狗接管监视" -f $recWdog) 'WDOG'
    }
    return 'mine'
}

function Invoke-RestoreViaChild {
    param([string]$Reason)
    Write-WLog ("触发恢复: reason={0}；调用 {1} -Restore" -f $Reason, $RestoreScript) 'WDOG'
    $pwshPath = (Get-Process -Id $PID).Path
    if (-not (Test-Path -LiteralPath $RestoreScript)) {
        Write-WLog ("恢复脚本不存在：{0}" -f $RestoreScript) 'ERROR'
        return 5
    }
    $out = & $pwshPath -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $RestoreScript -Restore 2>&1
    $rc = $LASTEXITCODE
    foreach ($ln in @($out)) { Write-WLog ("  restore> " + [string]$ln) 'WDOG' }
    Write-WLog ("恢复子进程退出码 {0}（reason={1}）" -f $rc, $Reason) 'WDOG'
    if ($rc -ne 0) {
        # 再试一次：恢复是最重要的事，失败必须重试
        # 但重试前必须确认台账仍是自己那一代，否则会把新一代 -Apply 刚落的锁解掉
        if ((Test-LedgerMine -St (Get-LedgerState)) -eq 'other') {
            Write-WLog '恢复失败但台账已换代（新的 -Apply 已接管）—— 跳过重试，避免解掉新一代的锁' 'WDOG'
            return $rc
        }
        Write-WLog '恢复失败，5 秒后重试一次' 'ERROR'
        Start-Sleep -Seconds 5
        $out2 = & $pwshPath -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $RestoreScript -Restore 2>&1
        $rc2 = $LASTEXITCODE
        foreach ($ln in @($out2)) { Write-WLog ("  restore-retry> " + [string]$ln) 'WDOG' }
        Write-WLog ("重试退出码 {0}" -f $rc2) 'WDOG'
        return $rc2
    }
    return 0
}

Write-WLog ("启动：TimeoutSec={0}（硬上限 {1}s）、PollMs={2}、状态文件={3}" -f $TimeoutSec, $HardCapSec, $PollMs, $StatePath) 'WDOG'

if (-not (Test-Path -LiteralPath $StatePath)) {
    Write-WLog 'device-state.json 不存在 —— 没有待恢复设备，看门狗直接退出（幂等）' 'WDOG'
    exit 0
}

$started = Get-Date
$reason = $null

while ($true) {
    $elapsed = ((Get-Date) - $started).TotalSeconds

    if (-not (Test-Path -LiteralPath $StatePath)) {
        Write-WLog ("状态文件已被移除（elapsed={0:N1}s）—— 恢复已完成，看门狗退出" -f $elapsed) 'WDOG'
        exit 0
    }

    # 状态文件里没有待恢复条目，也无需动作
    $hasPending = $true
    $st = $null
    try {
        $raw = Get-Content -LiteralPath $StatePath -Raw -Encoding utf8
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            $st = $raw | ConvertFrom-Json
            $pend = @($st.devices | Where-Object { -not $_.Restored })
            if ($pend.Count -eq 0) { $hasPending = $false }
        }
        else { $hasPending = $false }
    }
    catch { }
    if (-not $hasPending) {
        Write-WLog ("状态文件中已无待恢复条目（elapsed={0:N1}s）—— 看门狗退出" -f $elapsed) 'WDOG'
        exit 0
    }

    # 台账"换代"保护：本看门狗只对自己那一代台账负责
    if ((Test-LedgerMine -St $st) -eq 'other') { exit 0 }

    if (-not (Test-OwnerAlive)) {
        $reason = 'owner-exit'
        break
    }

    if ($elapsed -ge $HardCapSec) {
        $reason = 'hard-cap'
        Write-WLog ("达到硬上限 {0}s，强制恢复" -f $HardCapSec) 'ERROR'
        break
    }

    if ($elapsed -ge $TimeoutSec) {
        $reason = 'timeout'
        break
    }

    Start-Sleep -Milliseconds $PollMs
}

$rc = Invoke-RestoreViaChild -Reason $reason

# 恢复后确认状态文件已清空
if (Test-Path -LiteralPath $StatePath) {
    Write-WLog '警告：恢复后 device-state.json 仍存在（恢复未完成），保留看门狗日志供排查' 'ERROR'
    exit $(if ($rc -ne 0) { $rc } else { 5 })
}

Write-WLog ("恢复完成、状态文件已删除，看门狗退出（reason={0}）" -f $reason) 'WDOG'
exit $rc
