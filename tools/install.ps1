#Requires -Version 7.0
<#
.SYNOPSIS
  ToDesk 防窥屏守护 安装/卸载器（计划任务 + 桌面快捷方式）。

.DESCRIPTION
  安装（-Install）：
    1) 创建计划任务 ToDeskPrivacyGuard
       - 触发器：当前用户登录时（AtLogOn）
       - 主体：当前用户，LogonType=Interactive，RunLevel=Highest
       - 动作：cmd.exe /c "<tools>\run-guard.cmd"
               解释器不再写死在任务里：run-guard.cmd 每次启动时解析
               （PATH 上的 pwsh -> Program Files\PowerShell\7 -> WindowsApps 别名
                -> WindowsApps 包目录取最新版本 -> Windows PowerShell 5.1），
               并把选中的解释器与理由追加进 run-guard.log。
               这样 Microsoft Store 版 PowerShell 升级（目录名带版本号）不会
               再让自启静默失效。
       - 设置：允许电池下运行 / 拔电池不停 / 空闲不停止 / 失败重启 3 次每 1 分钟 / 不限执行时长
    2) 桌面生成 "打开防窥屏状态.cmd"（内容为纯 ASCII，调用 -Status 并 pause）

  卸载（-Uninstall）：
    结束守护 -> inputlock -Restore 恢复键鼠 -> overlay -Hide 撤覆盖层 -> 删除任务 -> 删除快捷方式
    （顺序由 todesk-privacy.ps1 -Stop 保证）
    注意：todesk-privacy.ps1 -Stop 的退出码会被检查；非 0（例如 4 = 匹配到多个
    守护且无可用 pid 记录，拒动）时卸载立即中止、不删除任何东西，并以非 0 退出。

  解释器：任务动作里没有解释器路径，只有启动器 run-guard.cmd。它在每次启动时解析，
  并把结果写进 run-guard.log。若本机只找得到 Windows PowerShell 5.1（PS51_ONLY），
  因为 todesk-privacy.ps1 是 #Requires -Version 7.0，-Install 会拒绝注册（exit 3）；
  仅诊断用途可用 -AllowPs51 绕过该拒绝。

  预览（-WhatIf）：只打印将要创建的任务定义（XML + 参数）、run-guard.cmd 在本机的
                   解释器解析结果与 .cmd 内容，不创建任何东西。

  本脚本不碰注册表/system 设置；-WhatIf 下不注册任务、不启动守护、不写快捷方式。

.EXAMPLE
  pwsh install.ps1 -WhatIf
.EXAMPLE
  pwsh install.ps1 -Install
.EXAMPLE
  pwsh install.ps1 -Uninstall
#>
[CmdletBinding(DefaultParameterSetName = 'Status')]
param(
    [Parameter(ParameterSetName = 'Install')]  [switch]$Install,
    [Parameter(ParameterSetName = 'Uninstall')][switch]$Uninstall,

    # 只打印不执行（不注册任务、不启动/结束守护、不写/删快捷方式）
    [switch]$WhatIf,

    # 【诊断用，默认不跳过】跳过 todesk-privacy.ps1 -Stop。
    # todesk-privacy.ps1 -Stop 现已按 pid 文件三项校验（PID + 启动时间 + 命令行哈希）
    # 只动记录内的那一个守护，正常卸载没有理由绕过它。加本参数等于绕过安全检查：
    # 设备可能仍处于禁用状态、覆盖层可能残留、守护可能继续运行。
    [switch]$SkipGuardStop,

    # 【诊断用，默认关闭】允许在只解析到 Windows PowerShell 5.1（PS51_ONLY）的机器上
    # 仍然注册计划任务。todesk-privacy.ps1 首行是 #Requires -Version 7.0，5.1 跑不起来，
    # 所以默认拒绝注册；本开关只用于验证安装/卸载链路本身。
    [switch]$AllowPs51,

    # pwsh 绝对路径（默认取当前进程的可执行文件，再退到 run-guard.cmd 的解析结果）
    [string]$PwshPath = '',
    [string]$TaskName = 'ToDeskPrivacyGuard',
    # 目标桌面目录（默认当前用户桌面）
    [string]$DesktopDir = ''
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

$ScriptDir   = $PSScriptRoot
if ([string]::IsNullOrEmpty($ScriptDir)) { $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
$GuardScript = Join-Path $ScriptDir 'todesk-privacy.ps1'
$OverlayScript = Join-Path $ScriptDir 'overlay.ps1'
$InputLockScript = Join-Path $ScriptDir 'inputlock.ps1'
# 任务动作的唯一目标：启动器脚本（在运行时解析 PowerShell 解释器）
$RunGuardCmd = Join-Path $ScriptDir 'run-guard.cmd'
$RunGuardLog = Join-Path $ScriptDir 'run-guard.log'
# 任务动作的程序：cmd.exe 绝对路径（ComSpec），不再写死任何 pwsh 路径
$CmdExe = $env:ComSpec
if ([string]::IsNullOrWhiteSpace($CmdExe)) { $CmdExe = Join-Path $env:SystemRoot 'System32\cmd.exe' }
$CmdName     = '打开防窥屏状态.cmd'
# overlay.ps1 的 PID 台账（overlay.ps1 不由本脚本修改；本脚本只负责清理"指向已死进程"的陈旧文件）
$OverlayPidFile = Join-Path $ScriptDir 'overlay.pid'
$TaskDescription = 'ToDesk 防窥屏守护：远程操控时黑屏并禁用本地物理键鼠，结束后自动恢复。'

$user = "$env:USERDOMAIN\$env:USERNAME"

function Write-Info { param([string]$m, [string]$c = 'Gray') try { Write-Host $m -ForegroundColor $c } catch { Write-Host $m } }

# ---------------------------------------------------------------- 解释器解析
# 唯一权威解析器是 run-guard.cmd（任务动作就是它）。本脚本不再保存任何写死的
# pwsh 绝对路径：Store 版 PowerShell 升级会改 Microsoft.PowerShell_<版本>_x64__<哈希>
# 目录名，写死即静默失效。这里只是向 run-guard.cmd 问一次结果，供 -Stop 调用与
# 桌面 .cmd 使用，两处逻辑因此不会漂。
# 返回 { Path, Ps51Only, NoInterpreter, Rc, Raw }：
#   Ps51Only      = run-guard.cmd 只解析到 Windows PowerShell 5.1（输出带 PS51_ONLY 标记行）
#   NoInterpreter = 一个解释器都没有（run-guard.cmd 输出 NONE 或无输出）
function Get-RunGuardProbe {
    param([string]$Cmd = $RunGuardCmd)
    $res = [pscustomobject]@{ Path = ''; Ps51Only = $false; NoInterpreter = $true; Rc = -1; Raw = @() }
    if (-not (Test-Path -LiteralPath $Cmd)) { return $res }
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $CmdExe
    $psi.Arguments = '/c ""{0}" --print-exe"' -f $Cmd
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        $out = $p.StandardOutput.ReadToEnd()
        $null = $p.StandardError.ReadToEnd()
        $p.WaitForExit()
        $res.Rc = $p.ExitCode
        $lines = @($out -split "`r?`n" | Where-Object { $_.Trim() } | ForEach-Object { ([string]$_).Trim() })
        $res.Raw = $lines
        $res.Ps51Only = @($lines | Where-Object { $_ -match '^PS51_ONLY$' }).Count -ge 1
        $cand = @($lines | Where-Object { $_ -notmatch '^(PS51_ONLY|NONE)$' })
        if ($cand.Count -ge 1) { $res.Path = $cand[0] }
        $res.NoInterpreter = [string]::IsNullOrWhiteSpace($res.Path)
        return $res
    }
    catch { return $res }
}

# run-guard.log 的尾部：-WhatIf / -Install 里展示"为什么选了它"
function Get-RunGuardLogTail {
    param([int]$Lines = 6)
    if (-not (Test-Path -LiteralPath $RunGuardLog)) { return @() }
    try { return @(Get-Content -LiteralPath $RunGuardLog -Tail $Lines) } catch { return @() }
}

if ([string]::IsNullOrWhiteSpace($PwshPath)) {
    try { $PwshPath = (Get-Process -Id $PID).Path } catch { }
}
if ([string]::IsNullOrWhiteSpace($PwshPath) -or
    ([IO.Path]::GetFileName($PwshPath) -notmatch '^(pwsh|powershell)\.exe$')) {
    $probe = Get-RunGuardProbe
    $PwshPath = if (-not $probe.NoInterpreter -and (Test-Path -LiteralPath $probe.Path)) { $probe.Path } else { '' }
}
if ([string]::IsNullOrWhiteSpace($PwshPath)) { throw '无法确定 PowerShell 解释器（run-guard.cmd 也解析不出任何候选）；用 -PwshPath 手工指定' }
if (-not (Test-Path -LiteralPath $PwshPath)) { throw "pwsh 路径不存在：$PwshPath" }

if ([string]::IsNullOrWhiteSpace($DesktopDir)) {
    $DesktopDir = [Environment]::GetFolderPath('Desktop')
}
$CmdPath = Join-Path $DesktopDir $CmdName

# ---------------------------------------------------------------- 任务定义
function New-GuardTaskParts {
    # 动作只指向启动器：cmd.exe /c "<tools>\run-guard.cmd"
    # 解释器由 run-guard.cmd 在每次启动时解析 -> Store 版 pwsh 升级不再破坏自启
    $actionArg = '/c ""{0}""' -f $RunGuardCmd
    $action    = New-ScheduledTaskAction -Execute $CmdExe -Argument $actionArg -WorkingDirectory $ScriptDir
    $trigger   = New-ScheduledTaskTrigger -AtLogOn -User $user
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet `
                    -AllowStartIfOnBatteries `
                    -DontStopIfGoingOnBatteries `
                    -DontStopOnIdleEnd `
                    -RestartCount 3 `
                    -RestartInterval (New-TimeSpan -Minutes 1) `
                    -ExecutionTimeLimit ([TimeSpan]::Zero) `
                    -MultipleInstances IgnoreNew `
                    -StartWhenAvailable
    $def = New-ScheduledTask -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description $TaskDescription
    # 关键（3 轮缺陷根因）：描述必须写进"定义"本身。
    # Register-ScheduledTask 的 -InputObject 属于 Object 参数集，而 -Description 只出现在
    # User / Principal 参数集，且 Object 集连 -Confirm 都没有；混用只会得到
    # "无法使用指定的命名参数解析参数集"，而 -WhatIf 走 Export-ScheduledTask 完全看不出来。
    return [pscustomobject]@{
        Action      = $action
        Trigger     = $trigger
        Principal   = $principal
        Settings    = $settings
        Definition  = $def
        ActionArg   = $actionArg
        # 真实注册要用的参数：-WhatIf 用它做参数集静态自检，真路径直接用它 splat（同源，不会漂）
        RegisterParameters = [ordered]@{ TaskName = $TaskName; InputObject = $def; Force = $true }
    }
}

function Get-TaskXmlText {
    param($Definition)
    try { return (Export-ScheduledTask -InputObject $Definition) }
    catch { return "(无法生成 XML：$($_.Exception.Message))" }
}

# ---------------------------------------------------------------- 参数集自检（补 -WhatIf 的盲区）
# -WhatIf 只 Export 定义 XML，永远不会暴露"注册调用本身参数集冲突"的问题（前 3 轮就是这样漏掉的）。
# 这里把真实注册要用的参数名拿去和 cmdlet 的实际参数集比对：必须存在同一个能容纳全部参数名的参数集。
function Test-TaskBinder {
    param([string]$CmdletName, [string[]]$ParameterNames)
    $cmd = Get-Command $CmdletName -ErrorAction Stop
    $set = $cmd.ParameterSets | Where-Object {
        $names = $_.Parameters.Name
        -not ($ParameterNames | Where-Object { $names -notcontains $_ })
    } | Select-Object -First 1
    if ($set) {
        return [pscustomobject]@{ Ok = $true; Set = $set.Name; Unknown = @(); Command = $CmdletName }
    }
    $unknown = @($ParameterNames | Where-Object { -not $cmd.Parameters.ContainsKey($_) })
    return [pscustomobject]@{ Ok = $false; Set = ''; Unknown = $unknown; Command = $CmdletName }
}

# ---------------------------------------------------------------- 陈旧 overlay.pid 清理
# overlay.ps1 崩溃/被强杀后会留下 overlay.pid；若其中的 PID 已不存在，这个文件就是纯残留。
function Remove-StaleOverlayPid {
    if (-not (Test-Path -LiteralPath $OverlayPidFile)) {
        Write-Info ("[pid] 无 overlay.pid（幂等）：{0}" -f $OverlayPidFile)
        return
    }
    $raw = ''
    try { $raw = ([IO.File]::ReadAllText($OverlayPidFile)).Trim() } catch { $raw = '' }

    $targetPid = 0
    if ([int]::TryParse($raw, [ref]$targetPid) -and $targetPid -gt 0) {
        $alive = $true
        try { $null = [System.Diagnostics.Process]::GetProcessById([int]$targetPid); $alive = $true }
        catch [System.ArgumentException] { $alive = $false }
        catch { $alive = $true }   # 无权查询 -> 保守当作存活，不删
        if ($alive) {
            Write-Info ("[pid] overlay.pid 指向存活进程 pid={0}，保留：{1}" -f $targetPid, $OverlayPidFile) 'Yellow'
            return
        }
        try {
            Remove-Item -LiteralPath $OverlayPidFile -Force -ErrorAction Stop
            Write-Info ("[pid] 已清理陈旧 overlay.pid：pid={0} 不存在 -> 删除 {1}" -f $targetPid, $OverlayPidFile) 'Green'
        }
        catch { Write-Info ("[pid] 删除陈旧 overlay.pid 失败：{0}" -f $_.Exception.Message) 'Red' }
        return
    }

    # 空文件 / 内容非法 -> 同样是残留
    try {
        Remove-Item -LiteralPath $OverlayPidFile -Force -ErrorAction Stop
        Write-Info ("[pid] 已清理损坏/空 overlay.pid（内容 '{0}'）-> 删除 {1}" -f $raw, $OverlayPidFile) 'Green'
    }
    catch { Write-Info ("[pid] 删除损坏 overlay.pid 失败：{0}" -f $_.Exception.Message) 'Red' }
}

# ---------------------------------------------------------------- 状态查看 .cmd（纯 ASCII）
function New-StatusCmdContent {
    # 脚本路径含非 ASCII（中文目录名），.cmd 内容必须纯 ASCII：
    # 因此把要执行的 PowerShell 片段用 UTF-16LE base64 通过 -EncodedCommand 传入。
    # 解析逻辑只存在于 run-guard.cmd 一处：payload 问它 --print-exe 拿到解释器，
    # 再用那个解释器跑 -Status（桌面 .cmd 不再自带第二份解析链）。
    $payload = @'
$ErrorActionPreference = 'Stop'
$tools = '__TOOLS__'
$rg = Join-Path $tools 'run-guard.cmd'
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $env:ComSpec
$psi.Arguments = '/c ""' + $rg + '" --print-exe"'
$psi.UseShellExecute = $false
$psi.RedirectStandardOutput = $true
$psi.CreateNoWindow = $true
$proc = [System.Diagnostics.Process]::Start($psi)
$raw = $proc.StandardOutput.ReadToEnd()
$null = $proc.WaitForExit(60000)
$lines = @($raw -split "\r?\n" | Where-Object { $_ -and $_.Trim() })
$ps51 = @($lines | Where-Object { $_ -match '^PS51_ONLY' }).Count -gt 0
$exe = @($lines | Where-Object { $_ -notmatch '^(PS51_ONLY|NONE)$' })
if ($ps51 -or $exe.Count -eq 0) {
    Write-Host 'FATAL: run-guard.cmd could not resolve PowerShell 7 (pwsh).'
    Write-Host '       The guard requires PowerShell 7.0; Windows PowerShell 5.1 cannot run it.'
    Write-Host '       See run-guard.log next to run-guard.cmd.'
    exit 1
}
& $exe[0] -NoProfile -NoLogo -ExecutionPolicy Bypass -File (Join-Path $tools 'todesk-privacy.ps1') -Status
exit $LASTEXITCODE
'@
    $payload = $payload.Replace('__TOOLS__', $ScriptDir)
    $b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($payload))

    $lines = @(
        '@echo off',
        'setlocal',
        'REM ToDeskPrivacyGuard status viewer.',
        'REM This file is pure ASCII on purpose: the guard path contains non-ASCII',
        'REM characters, so the PowerShell payload is passed as UTF-16LE base64',
        'REM through -EncodedCommand.',
        'REM No interpreter resolution lives here any more: the payload asks',
        'REM run-guard.cmd --print-exe (single source of truth) and re-runs the',
        'REM status with the PowerShell 7 it reports. Windows PowerShell 5.1 only',
        'REM bootstraps the payload, from its stable System32 path.',
        ('"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NoLogo -ExecutionPolicy Bypass -EncodedCommand {0}' -f $b64),
        'echo.',
        'pause'
    )
    $content = ($lines -join "`r`n") + "`r`n"

    # 硬校验：只要有非 ASCII 字符就拒绝写盘
    foreach ($ch in $content.ToCharArray()) {
        if ([int][char]$ch -gt 127) { throw ("内部错误： .cmd 内容含非 ASCII 字符 '{0}'（U+{1:X4}）" -f $ch, [int][char]$ch) }
    }
    return $content
}

# ---------------------------------------------------------------- -WhatIf 预览
function Show-Plan {
    $parts = New-GuardTaskParts
    $xml   = Get-TaskXmlText -Definition $parts.Definition
    $cmd   = New-StatusCmdContent

    Write-Info ''
    Write-Info '=== [WhatIf] 将要创建的计划任务 ===' 'Cyan'
    Write-Info ("  任务名      : {0}" -f $TaskName)
    Write-Info ("  任务路径    : \")
    Write-Info ("  触发器      : 登录时（AtLogOn, 用户 {0}）" -f $user)
    Write-Info ("  运行身份    : {0} / LogonType=InteractiveToken / RunLevel=HighestAvailable" -f $user)
    Write-Info ("  动作-程序   : {0}  （不再写死 pwsh 绝对路径）" -f $CmdExe)
    Write-Info ("  动作-参数   : {0}" -f $parts.ActionArg)
    Write-Info ("  动作-工作目录: {0}" -f $ScriptDir)
    Write-Info ("  启动器      : {0}{1}" -f $RunGuardCmd, $(if (Test-Path -LiteralPath $RunGuardCmd) { '' } else { '  <- 缺失！任务无法启动' })) $(if (Test-Path -LiteralPath $RunGuardCmd) { 'Gray' } else { 'Red' })
    Write-Info ("  描述        : {0}" -f $TaskDescription)

    # run-guard.cmd 的解析结果：本机最终会选中哪个解释器（-WhatIf 的核心证据）
    $probe = Get-RunGuardProbe
    if ($probe.NoInterpreter) {
        Write-Info '  解释器解析  : FAIL - run-guard.cmd 找不到任何解释器（登录时同样起不来）' 'Red'
    }
    elseif ($probe.Ps51Only) {
        Write-Info ("  解释器解析  : {0}   [Test-Path={1}]  => PS51_ONLY（降级）" -f $probe.Path, (Test-Path -LiteralPath $probe.Path)) 'Yellow'
        Write-Info '                只找到 Windows PowerShell 5.1；todesk-privacy.ps1 首行是 #Requires -Version 7.0，5.1 跑不起来' 'Yellow'
        Write-Info ("                真装会被拒绝：{0}" -f $(if ($AllowPs51) { '本次带 -AllowPs51，仍会注册（诊断用，登录时不工作）' } else { '需先装 PowerShell 7，或加 -AllowPs51 做诊断' })) 'Yellow'
        foreach ($l in Get-RunGuardLogTail -Lines 6) { Write-Info ("                | {0}" -f $l) }
    }
    else {
        $alive = Test-Path -LiteralPath $probe.Path
        Write-Info ("  解释器解析  : {0}   [Test-Path={1}]" -f $probe.Path, $alive) $(if ($alive) { 'Green' } else { 'Red' })
        Write-Info ("                （由 run-guard.cmd --print-exe 实测，与任务动作同一逻辑；理由见 {0}）" -f (Split-Path -Leaf $RunGuardLog))
        foreach ($l in Get-RunGuardLogTail -Lines 6) { Write-Info ("                | {0}" -f $l) }
    }
    $reg = $parts.RegisterParameters
    $binder = Test-TaskBinder -CmdletName 'Register-ScheduledTask' -ParameterNames @($reg.Keys)
    Write-Info ("  注册调用    : Register-ScheduledTask {0}" -f (($reg.Keys | ForEach-Object { "-$_" }) -join ' '))
    if ($binder.Ok) {
        Write-Info ("  参数集自检  : PASS（命中参数集 {0}；真路径用同一份参数 splat）" -f $binder.Set) 'Green'
    }
    else {
        Write-Info ("  参数集自检  : FAIL（未知参数：{0}）—— 真跑必报『无法使用指定的命名参数解析参数集』" -f ($binder.Unknown -join ',')) 'Red'
    }
    Write-Info '  设置        : AllowStartIfOnBatteries=false / StopIfGoingOnBatteries=false / StopOnIdleEnd=false'
    Write-Info '                RestartOnFailure=3 次 / 每 1 分钟 / ExecutionTimeLimit=PT0S（不限）'
    Write-Info '                MultipleInstances=IgnoreNew / StartWhenAvailable=true'
    Write-Info ''
    Write-Info '=== [WhatIf] 任务定义 XML（Export-ScheduledTask -InputObject，未注册）===' 'Cyan'
    Write-Host $xml
    Write-Info ''
    Write-Info ("=== [WhatIf] 将要写出的桌面快捷方式：{0} ===" -f $CmdPath) 'Cyan'
    Write-Host $cmd
    Write-Info ("=== [WhatIf] 将顺带清理陈旧台账：{0} ===" -f $OverlayPidFile) 'Cyan'
    Write-Info '  （文件不存在 / 内容非 PID / 该 PID 已无进程 -> 删除；PID 存活 -> 保留）'
    Write-Info '=== [WhatIf] 未注册计划任务、未写快捷方式、未启动守护 ===' 'Yellow'
    Write-Info ''
    Write-Info ("[WhatIf] 实际状态核对：Get-ScheduledTask -TaskName {0} -> {1}" -f $TaskName,
        $(if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) { '已存在（注意：本次未创建，是既有任务）' } else { '不存在（正确：本次未创建）' }))
    Write-Info ("[WhatIf] 桌面文件存在={0}" -f (Test-Path -LiteralPath $CmdPath))
}

# ---------------------------------------------------------------- -Install
function Invoke-Install {
    if (-not (Test-Path -LiteralPath $GuardScript)) { throw "守护脚本不存在：$GuardScript" }
    # 任务动作只有 run-guard.cmd 一个目标：它缺失或解析不出解释器，装了也起不来
    if (-not (Test-Path -LiteralPath $RunGuardCmd)) { throw "启动器缺失：$RunGuardCmd（任务动作就是它，无法安装）" }
    $probe = Get-RunGuardProbe
    if ($probe.NoInterpreter -or -not (Test-Path -LiteralPath $probe.Path)) {
        throw ("run-guard.cmd 无法在本机解析出 PowerShell 解释器（明细见 {0}）；装了任务也会在登录时启动失败" -f $RunGuardLog)
    }
    if ($probe.Ps51Only -and -not $AllowPs51) {
        Write-Info ''
        Write-Info '[Install] 拒绝注册：run-guard.cmd 只解析到 Windows PowerShell 5.1（PS51_ONLY）' 'Red'
        Write-Info ("          解析结果：{0}" -f $probe.Path) 'Red'
        Write-Info '          todesk-privacy.ps1 首行是 #Requires -Version 7.0，5.1 起不来 -> 装了也会在登录时失败' 'Red'
        Write-Info '          处理：先装 PowerShell 7（例如 winget install --id Microsoft.PowerShell）再重跑；' 'Yellow'
        Write-Info '          仅诊断用途：加 -AllowPs51 允许注册一个注定跑不起来的任务（只用于验证安装/卸载链路）' 'Yellow'
        Write-Info ''
        exit 3
    }
    if ($probe.Ps51Only) {
        Write-Info '[Install] -AllowPs51（诊断用）：只解析到 PowerShell 5.1，仍按诊断用途注册；该任务登录时不会真正工作' 'Yellow'
    }

    $parts = New-GuardTaskParts
    $reg   = $parts.RegisterParameters

    Write-Info ''
    Write-Info '=== 安装 ToDeskPrivacyGuard ===' 'Cyan'

    # 注册前先验参数集：把"无法解析参数集"变成一句能读懂、能定位的报错
    $binder = Test-TaskBinder -CmdletName 'Register-ScheduledTask' -ParameterNames @($reg.Keys)
    if (-not $binder.Ok) {
        throw ("内部错误：Register-ScheduledTask 无参数集可容纳 {0}（未知参数：{1}）" -f
            (($reg.Keys | ForEach-Object { "-$_" }) -join ' '), (($binder.Unknown | ForEach-Object { "-$_" }) -join ' '))
    }
    Write-Info ("[Install] 注册参数集自检：PASS -> {0}（{1}）" -f $binder.Set, (($reg.Keys | ForEach-Object { "-$_" }) -join ' '))
    Write-Info ("[Install] 启动器自检：run-guard.cmd --print-exe -> {0}{1}（Test-Path=True）" -f $probe.Path, $(if ($probe.Ps51Only) { ' [PS51_ONLY]' } else { '' })) 'Green'

    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($existing) {
        Write-Info ("[Install] 已存在同名任务，先删除再注册：{0}" -f $TaskName) 'Yellow'
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }

    # 注册：-InputObject（Object 参数集）+ -TaskName + -Force；描述已随定义一起进去，
    # 不能再在注册调用上带 -Description / -Confirm（前者属别的参数集，后者本 cmdlet 根本没有）。
    Register-ScheduledTask @reg | Out-Null
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    Write-Info ("[Install] 计划任务已注册：{0}  TaskPath={1}  State={2}" -f $t.TaskName, $t.TaskPath, $t.State) 'Green'

    # ---- 回读（人工核对）：Principal / Trigger / Action / Settings 全部取注册后的实际值
    try {
        Write-Info '[Install] 回读（Get-ScheduledTask 实际值）：' 'Cyan'
        Write-Info ("  Principal  : UserId={0} / LogonType={1} / RunLevel={2}" -f $t.Principal.UserId, $t.Principal.LogonType, $t.Principal.RunLevel)
        $i = 0
        foreach ($tr in @($t.Triggers)) {
            $i++
            Write-Info ("  Trigger[{0}] : Class={1} / Enabled={2} / UserId={3} / Delay={4} / StartBoundary={5}" -f $i, $tr.CimClass.CimClassName, $tr.Enabled, $tr.UserId, $tr.Delay, $tr.StartBoundary)
        }
        $i = 0
        foreach ($ac in @($t.Actions)) {
            $i++
            Write-Info ("  Action[{0}]  : Execute={1}" -f $i, $ac.Execute)
            Write-Info ("                Arguments={0}" -f $ac.Arguments)
            Write-Info ("                WorkingDirectory={0}" -f $ac.WorkingDirectory)
        }
        Write-Info ("  Settings   : DisallowStartIfOnBatteries={0} / StopIfGoingOnBatteries={1} / RestartCount={2} / RestartInterval={3} / ExecutionTimeLimit={4} / MultipleInstances={5} / StartWhenAvailable={6}" -f `
            $t.Settings.DisallowStartIfOnBatteries, $t.Settings.StopIfGoingOnBatteries, $t.Settings.RestartCount, $t.Settings.RestartInterval, $t.Settings.ExecutionTimeLimit, $t.Settings.MultipleInstances, $t.Settings.StartWhenAvailable)
        Write-Info ("  Description: {0}" -f $t.Description)

        # 注意：CIM 读回的 RunLevel 是枚举短名 'Highest'（对应任务 XML 的 HighestAvailable）
        $principalOk = ([string]$t.Principal.LogonType -match '^Interactive') -and ([string]$t.Principal.RunLevel -match '^(Highest|HighestAvailable)$')
        $triggerOk   = @($t.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' }).Count -ge 1
        # 动作必须是 cmd.exe + run-guard.cmd；且绝不能残留写死的 pwsh/WindowsApps 路径
        $actionOk    = @($t.Actions | Where-Object {
                            ([IO.Path]::GetFileName([string]$_.Execute) -ieq 'cmd.exe') -and
                            ([string]$_.Arguments -match 'run-guard\.cmd')
                        }).Count -ge 1
        $hardcoded   = @($t.Actions | Where-Object {
                            ([string]$_.Execute -match 'Microsoft\.PowerShell_') -or
                            ([string]$_.Arguments -match 'pwsh\.exe') -or
                            ([string]$_.Execute -match 'pwsh\.exe')
                        })
        if ($principalOk -and $triggerOk -and $actionOk -and $hardcoded.Count -eq 0) {
            Write-Info '[Install] 回读核对：Principal=当前用户/Interactive/HighestAvailable + AtLogOn + 动作=cmd.exe /c run-guard.cmd（无写死解释器路径） -> PASS' 'Green'
        }
        else {
            Write-Info ("[Install] 回读核对未全通过：principal={0} logonTrigger={1} actionIsCmdRunGuard={2} 写死路径残留={3}" -f $principalOk, $triggerOk, $actionOk, $hardcoded.Count) 'Red'
        }
    }
    catch { Write-Info ("[Install] 回读异常（不影响安装结果）：{0}" -f $_.Exception.Message) 'Yellow' }

    # ---- 陈旧 overlay.pid
    Remove-StaleOverlayPid

    $cmd = New-StatusCmdContent
    if (-not (Test-Path -LiteralPath $DesktopDir)) { throw "桌面目录不存在：$DesktopDir" }
    [IO.File]::WriteAllText($CmdPath, $cmd, [Text.Encoding]::ASCII)
    Write-Info ("[Install] 桌面快捷方式已写出：{0}（纯 ASCII）" -f $CmdPath) 'Green'

    Write-Info ''
    Write-Info '[Install] 完成。任务在下次登录时自动启动；现在要立即生效可执行：' 'Cyan'
    Write-Info ("  schtasks /run /tn `"{0}`"" -f $TaskName)
    Write-Info ("  或 pwsh `"{0}`" -Start" -f $GuardScript)
    Write-Host ''
}

# ---------------------------------------------------------------- -Uninstall
function Invoke-Uninstall {
    Write-Info ''
    Write-Info '=== 卸载 ToDeskPrivacyGuard ===' 'Cyan'

    # 1) 先停守护：-Stop 内部顺序 = Restore 设备 -> Hide 覆盖层 -> 结束守护进程
    #    -Stop 的退出码必须检查：非 0 = 它拒绝施动或恢复失败，卸载此时继续就是带病收尾
    if ($SkipGuardStop) {
        Write-Info '[Uninstall] -SkipGuardStop（诊断用）：跳过 todesk-privacy.ps1 -Stop —— 安全检查被绕过' 'Yellow'
        Write-Info '            设备可能仍处于禁用状态、覆盖层可能残留、守护可能继续运行；正常卸载请勿使用本参数' 'Yellow'
    }
    elseif (Test-Path -LiteralPath $GuardScript) {
        Write-Info '[Uninstall] 调用 todesk-privacy.ps1 -Stop（恢复键鼠 -> 撤覆盖层 -> 结束守护）' 'Yellow'
        $argList = @('-NoProfile', '-NoLogo', '-ExecutionPolicy', 'Bypass', '-File', $GuardScript, '-Stop')
        $stopRc = 0
        try {
            & $PwshPath @argList | ForEach-Object { Write-Host ("  " + $_) }
            $stopRc = $LASTEXITCODE
        }
        catch {
            $stopRc = 99
            Write-Info ("[Uninstall] 调用 -Stop 失败：{0}" -f $_.Exception.Message) 'Red'
        }

        if ($stopRc -ne 0) {
            $why = switch ($stopRc) {
                2       { 'todesk-privacy.ps1 参数错误' }
                3       { '唯一匹配的守护进程校验不通过（进程名或命令行不符），脚本拒绝结束它' }
                4       { '命令行匹配到多个守护进程、且没有可用的 todesk-privacy.pid —— 无法判断该停哪一个，拒绝施动' }
                5       { 'inputlock -Restore 恢复失败（设备可能仍被禁用），脚本为保住覆盖层提示而中止' }
                99      { '无法启动 todesk-privacy.ps1 -Stop' }
                default { '未知原因' }
            }
            Write-Info ''
            Write-Info ("[Uninstall] 中止：todesk-privacy.ps1 -Stop 退出码 {0} —— {1}" -f $stopRc, $why) 'Red'
            Write-Info '[Uninstall] 未删除计划任务、未删除快捷方式、未清理 overlay.pid（不带病继续）' 'Red'
            Write-Info ''
            Write-Info '  建议（任选其一后重跑本命令）：' 'Yellow'
            Write-Info ("    1) 确认目标后让 -Stop 显式结束全部匹配：pwsh `"{0}`" -Stop -Force" -f $GuardScript)
            Write-Info ("    2) 修好 pid 台账后重试：Remove-Item `"{0}`" ; pwsh `"{1}`" -Stop" -f (Join-Path $ScriptDir 'todesk-privacy.pid'), $GuardScript)
            Write-Info '    3) 仅诊断用途：本命令加 -SkipGuardStop 可绕过该检查（设备可能停留在禁用状态、覆盖层残留）'
            Write-Info ''
            exit $stopRc
        }
        Write-Info '[Uninstall] -Stop 退出码 0：设备已恢复、覆盖层已撤、守护已结束' 'Green'
    }
    else {
        Write-Info ("[Uninstall] 守护脚本不存在，跳过 -Stop：{0}" -f $GuardScript) 'Yellow'
        # 兜底：至少把覆盖层撤掉
        if (Test-Path -LiteralPath $OverlayScript) { & $PwshPath -NoProfile -ExecutionPolicy Bypass -File $OverlayScript -Hide | ForEach-Object { Write-Host ("  " + $_) } }
        if (Test-Path -LiteralPath $InputLockScript) { & $PwshPath -NoProfile -ExecutionPolicy Bypass -File $InputLockScript -Restore | ForEach-Object { Write-Host ("  " + $_) } }
    }

    # 2) 删除计划任务（Unregister 的 ByPath 参数集支持 -Confirm，与 Register 不同）
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Info ("[Uninstall] 计划任务已删除：{0}" -f $TaskName) 'Green'
    }
    else {
        Write-Info ("[Uninstall] 计划任务不存在（幂等）：{0}" -f $TaskName)
    }

    # 3) 删除桌面快捷方式
    if (Test-Path -LiteralPath $CmdPath) {
        Remove-Item -LiteralPath $CmdPath -Force
        Write-Info ("[Uninstall] 已删除快捷方式：{0}" -f $CmdPath) 'Green'
    }
    else {
        Write-Info ("[Uninstall] 快捷方式不存在（幂等）：{0}" -f $CmdPath)
    }

    # 4) 清理陈旧 overlay.pid（指向已死进程 / 空 / 内容非法）
    Remove-StaleOverlayPid

    Write-Info ''
    if ($SkipGuardStop) {
        Write-Info '[Uninstall] 完成：任务/快捷方式/陈旧台账均已清理（-SkipGuardStop：守护与覆盖层未被动过）' 'Cyan'
    }
    else {
        Write-Info '[Uninstall] 完成：-Stop 退出码 0 + 无守护进程、无覆盖层、无陈旧台账、无计划任务、无快捷方式' 'Cyan'
    }
    Write-Host ''
}

function Show-UninstallPlan {
    Write-Info ''
    Write-Info '=== [WhatIf] 将要执行的卸载步骤（不执行）===' 'Cyan'
    if ($SkipGuardStop) {
        Write-Info '  1) 跳过 todesk-privacy.ps1 -Stop（-SkipGuardStop 诊断用，守护/覆盖层不动，安全检查被绕过）'
    }
    else {
        Write-Info ("  1) {0} -NoProfile -ExecutionPolicy Bypass -File `"{1}`" -Stop   (Restore 键鼠 -> Hide 覆盖层 -> 结束守护)" -f $PwshPath, $GuardScript)
        Write-Info '     检查 -Stop 退出码：非 0（如 4=多匹配且无 pid 台账、拒动）则立即中止，后面 2)/3)/4) 全部不执行、退出码非 0'
    }
    Write-Info ("  2) Unregister-ScheduledTask -TaskName {0} -Confirm:`$false" -f $TaskName)
    Write-Info ("  3) Remove-Item -LiteralPath `"{0}`"" -f $CmdPath)
    Write-Info ("  4) 清理陈旧 overlay.pid（内容非 PID / PID 已死 / 空 -> 删除）：{0}" -f $OverlayPidFile)
    Write-Info '=== [WhatIf] 未结束任何进程、未删除任务、未删除文件 ===' 'Yellow'
    Write-Host ''
}

# ---------------------------------------------------------------- 入口
switch ($PSCmdlet.ParameterSetName) {
    'Install' {
        if ($WhatIf) { Show-Plan } else { Invoke-Install }
    }
    'Uninstall' {
        if ($WhatIf) { Show-UninstallPlan } else { Invoke-Uninstall }
    }
    default {
        if ($WhatIf) { Show-Plan }
        else {
            Write-Info ''
            Write-Info 'ToDeskPrivacyGuard 安装器 —— 用法：' 'Cyan'
            Write-Info '  pwsh install.ps1 -WhatIf      预览（只打印，不创建任何东西；含 run-guard.cmd 的解释器解析结果）'
            Write-Info '  pwsh install.ps1 -Install     创建计划任务（动作 = cmd.exe /c run-guard.cmd）+ 桌面快捷方式'
            Write-Info '  pwsh install.ps1 -Uninstall   结束守护（检查 -Stop 退出码）、恢复键鼠、撤覆盖层、删任务、删快捷方式、清陈旧 overlay.pid'
            Write-Info '  pwsh install.ps1 -Uninstall -SkipGuardStop   【诊断用】绕过 -Stop 的安全检查（默认不跳过；设备可能停留在禁用状态）'
            Write-Info '  pwsh install.ps1 -Install -AllowPs51        【诊断用】即使只解析到 PowerShell 5.1（PS51_ONLY）也注册（任务登录时不工作）'
            Write-Host ''
        }
    }
}
exit 0
