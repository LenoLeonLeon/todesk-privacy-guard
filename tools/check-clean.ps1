$ErrorActionPreference = 'SilentlyContinue'

# 定位：基于脚本自身目录（绿色包可拷到任意目录，含中文/空格）
$dir = $PSScriptRoot
if (-not $dir) { $dir = Split-Path -Parent $MyInvocation.MyCommand.Path }

"=== 1) 残留进程（守护/覆盖层/看门狗/钩子） ==="
$pat = 'todesk-privacy\.ps1|overlay\.ps1|watchdog\.ps1|inputlock\.ps1|HookBlock|sessiondetect\.ps1'
$procs = @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" | Where-Object { $_.CommandLine -match $pat })
if ($procs.Count -eq 0) { "  无残留 pwsh 进程 ✔" } else { $procs | Select-Object ProcessId, @{n='c';e={$_.CommandLine.Substring(0,[Math]::Min(120,$_.CommandLine.Length))}} | Format-Table -AutoSize }

"=== 2) 状态文件 ==="
foreach ($f in 'device-state.json', 'overlay.pid', 'todesk-privacy.pid') {
  $p = Join-Path $dir $f
  "  $f : " + $(if (Test-Path $p) { "存在（需清理！）" } else { "不存在 ✔" })
}

"=== 3) 输入设备状态（应全 OK；Error 表示仍被禁用） ==="
# 不硬编码任何 InstanceId：现场枚举本机当前的键盘/鼠标/HID 设备。
# 一台设备都没有（虚拟机、无人登录的会话）时只打印一行说明，不算失败。
$dev = @(Get-PnpDevice -Class Keyboard, Mouse, HIDClass -ErrorAction SilentlyContinue |
         Where-Object { $_.Status -eq 'OK' } |
         Sort-Object Class, FriendlyName |
         Select-Object -First 8)
if ($dev.Count -eq 0) {
  "  未发现可用的键盘/鼠标/HID 设备（虚拟机或非交互会话上正常）"
} else {
  $dev | Select-Object Class, FriendlyName, Status | Format-Table -AutoSize
}
$bad = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Error' })
"  Error 状态设备总数: " + $bad.Count
if ($bad.Count -gt 0) { $bad | Select-Object Class, FriendlyName, InstanceId | Format-Table -AutoSize }

"=== 4) 计划任务 ==="
$t = @(Get-ScheduledTask | Where-Object { $_.TaskName -match 'ToDeskPrivacy' })
if ($t.Count -eq 0) { "  无 ToDeskPrivacy 相关任务 ✔" } else { $t | Select-Object TaskName, State | Format-Table -AutoSize }

"=== 5) 键盘钩子是否存在 ==="
$hk = @(Get-Process | Where-Object { $_.ProcessName -match 'HookBlock' })
"  HookBlock 进程数: " + $hk.Count
