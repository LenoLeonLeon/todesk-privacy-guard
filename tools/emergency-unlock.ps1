$ErrorActionPreference = 'Continue'

# ---- 定位：基于脚本自身目录，绝不写死本机路径 ---------------------------------
# 绿色包可以被拷到任意目录（含中文/空格），所以 tools 目录一律从 $PSScriptRoot 取。
$dir = $PSScriptRoot
if (-not $dir) { $dir = Split-Path -Parent $MyInvocation.MyCommand.Path }

# ---- 解释器：解析逻辑只存在于 run-guard.cmd 一处 -------------------------------
# 与 install.ps1 生成的状态 .cmd 同源：问 run-guard.cmd --print-exe 要解释器，
# 不再写死 Microsoft.PowerShell_<版本>_x64__<hash>（Store 版升级会改目录名）。
function Resolve-Pwsh {
    $rg = Join-Path $dir 'run-guard.cmd'
    if (Test-Path -LiteralPath $rg) {
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $env:ComSpec
            $psi.Arguments = '/c ""' + $rg + '" --print-exe"'
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.CreateNoWindow = $true
            $p = [System.Diagnostics.Process]::Start($psi)
            $raw = $p.StandardOutput.ReadToEnd()
            $null = $p.WaitForExit(60000)
            $lines = @($raw -split "\r?\n" | Where-Object { $_ -and $_.Trim() })
            if (-not ($lines -match '^PS51_ONLY')) {
                $exe = @($lines | Where-Object { $_ -notmatch '^(PS51_ONLY|NONE)$' })
                if ($exe.Count -gt 0) { return $exe[0] }
            }
        }
        catch {
            # 解析链不可用时落到下面的兜底，不中断应急解锁
        }
    }
    # 兜底：本脚本本身就跑在 pwsh 里，当前进程即解释器
    $self = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    if ($self -and (Split-Path -Leaf $self) -ieq 'pwsh.exe') { return $self }
    return $null
}

$pwsh = Resolve-Pwsh
if (-not $pwsh) {
    '[FATAL] 找不到 PowerShell 7 (pwsh)。安装：winget install --id Microsoft.PowerShell -e'
    '        本工具需要 PowerShell 7；Windows PowerShell 5.1 无法运行守护。'
    exit 1
}
"using pwsh: $pwsh"
"tools dir : $dir"

"===== 1) 守护状态 ====="
& $pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'todesk-privacy.ps1') -Status 2>&1 | Select-Object -First 18

"===== 2) inputlock -Query ====="
$q = & $pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'inputlock.ps1') -Query 2>&1
"rc=$LASTEXITCODE"
$q | Select-Object -First 2

"===== 3) 覆盖层 / 钩子进程 ====="
Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" |
  Where-Object { $_.CommandLine -match 'overlay\.ps1|HookBlock|watchdog\.ps1|todesk-privacy\.ps1' } |
  Select-Object ProcessId, @{n = 'cmd'; e = { $_.CommandLine.Substring(0, [Math]::Min(110, $_.CommandLine.Length)) } } | Format-Table -AutoSize

"===== 4) 强制解锁 ====="
"--- inputlock -Restore ---"
& $pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'inputlock.ps1') -Restore 2>&1 | Select-Object -Last 6
"restoreRc=$LASTEXITCODE"
"--- overlay -Hide ---"
& $pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'overlay.ps1') -Hide 2>&1 | Select-Object -Last 4
"--- todesk-privacy -Stop ---"
& $pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'todesk-privacy.ps1') -Stop 2>&1 | Select-Object -Last 4

"===== 5) 解锁后设备状态 ====="
Get-PnpDevice -Class Keyboard, Mouse, HIDClass |
  Where-Object { $_.Status -eq 'Error' } |
  Select-Object Status, Class, FriendlyName | Format-Table -AutoSize
"inputErrorCount=" + @(Get-PnpDevice -Class Keyboard, Mouse, HIDClass | Where-Object { $_.Status -eq 'Error' }).Count
