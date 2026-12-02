# ToDesk 隐私护盾 · ToDesk Privacy Guard

> 用 ToDesk 远程帮别人（或被别人帮忙）时，你面前这块屏幕会自动变黑并显示"正在被远程操控"，本机的键盘鼠标同时锁死；而**远程端看到的还是正常的真实桌面，可以照常操作**。远程一断开，本机自动恢复。

![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)
![Platform: Windows](https://img.shields.io/badge/platform-Windows%2010%2F11%20x64-0078D6.svg)
![PowerShell 7+](https://img.shields.io/badge/PowerShell-7%2B-5391FE.svg)
![Release v1.0.0](https://img.shields.io/badge/release-v1.0.0-brightgreen.svg)

![黑屏提示](docs/images/overlay.png)

---

<!-- TOC -->
<details open>
<summary><b>目录</b></summary>

- [这是什么](#这是什么)
- [为什么需要它](#为什么需要它)
- [它是怎么做到的](#它是怎么做到的)
- [一个有意思的发现：为什么不能直接禁用键盘](#一个有意思的发现为什么不能直接禁用键盘)
- [安装](#安装)
- [使用体验（默认参数下的时序）](#使用体验默认参数下的时序)
- [三个安全出口](#三个安全出口)
- [可调参数](#可调参数)
- [实测证据](#实测证据)
- [已知限制](#已知限制)
- [兼容性](#兼容性)
- [免责声明](#免责声明)

</details>
<!-- /TOC -->

## 这是什么

一个 Windows 上的小工具。它盯着你的电脑有没有**正在被 ToDesk 远程操控**，一旦确认，就做两件事：

1. 在本机屏幕上盖一层全屏黑底提示，写着"正在被远程操控 / 本地键盘与鼠标已锁定"；
2. 把本机的物理键盘、鼠标、触摸板锁住。

关键点在于：**这层黑屏对抓屏 API 不可见**。所以远程端抓到的画面是黑屏底下的真实桌面——对方继续正常工作，完全不受影响；而这台电脑的**本地屏幕**只有黑屏。

远程断开后约 3 秒，屏幕恢复、键鼠解锁。

## 为什么需要它

远程协助时，屏幕是"共享"的。

比如同事远程帮你排查问题，或者你远程给自己家里电脑装东西——这时候坐在电脑旁边的人（室友、家人、同事、客户的员工、网吧或共享办公位的下一个人）能看到屏幕上的一切：你的聊天窗口、邮箱、密码管理器、还没发出去的文档。他们也可以顺手碰一下键盘鼠标，在你不知道的时候点开别的东西。

你需要的是：**远程的人照常干活，旁边的人什么都看不到、也什么都动不了。**

这个工具做的就是这一件事。

## 它是怎么做到的

### 一、黑屏层：对抓屏不可见，但对人眼可见

`overlay.ps1` 创建一个无边框、置顶、铺满整块屏幕的黑色窗口，自绘那几行中文提示。然后调 `SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)`（`0x11`）——这是 Windows 10 2004 之后提供的官方接口，作用是"这个窗口不要出现在屏幕抓取里"。

于是同一块屏幕出现两种画面：

- **本机显示器**：黑屏 + 提示文字（人眼看到的是合成后的画面）；
- **任何抓屏 API**（BitBlt / `Graphics.CopyFromScreen` / Desktop Duplication）：只有黑屏层底下的真实桌面。

ToDesk 抓到的就是后者。

同时窗口带 `WS_EX_TRANSPARENT | WS_EX_LAYERED | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW`：命中测试透明让远程的鼠标点击**穿透**到下层应用，不激活让键盘焦点永远留在下层应用。覆盖层自己不拦任何 `WM_MOUSE*` / `WM_KEY*`，只吞 `WM_CLOSE` / `SC_CLOSE`（防止被 Alt+F4 关掉）。

### 二、键鼠封锁：只吞"物理"按键，放行"注入"按键

这一层是分开处理的，因为键盘和鼠标的可控性完全不同：

- **键盘**：装一个 `WH_KEYBOARD_LL` 全局低级钩子。每个按键先看 `KBDLLHOOKSTRUCT.flags` 里的 `LLKHF_INJECTED` 位——**带这个位的是注入按键（远程操控走的就是注入），放行；不带的才是真手指按下的物理按键，吞掉**。所以远程能打字，本地按键盘没反应。
- **鼠标 / 触摸**：走 PnP 设备禁用（`Disable-PnpDevice`），把候选的鼠标、触摸板、触摸屏设备逐个禁用，并用一份台账（`device-state.json`）记住禁用了哪些，恢复时逐一 enable 回来。

### 三、判定：三道门槛都要过，才认为"真被操控"

`sessiondetect.ps1` 每轮给出 `idle` / `session_unknown` / `controlled` / `local_control` 之一，判 `controlled` 需要同时满足：

| 门槛 | 内容 |
|---|---|
| **A · 否决性前置** | ToDesk 进程必须正在运行。没有 ToDesk 就永远不锁——别人用别的软件操作你，这个工具不管。 |
| **B · 强会话结构** | 会话特征 `b1`（ToDesk 的会话窗口）· `b2`（会话进程形态）· `b3`（连接端点/端口）三样要能互相印证。 |
| **C · 真实输入证据** | 本机**真的观察到非物理输入事件**（Raw Input 层面看到了不是来自物理设备的事件）。光有窗口、光有进程都不够。 |

判定通过之后还要过一道**迟滞**（防误锁，也防闪屏）：

`todesk-privacy.ps1` 把连续的 `controlled` 记在 10 秒滑动窗口里：窗口内累计到**第 2 次**才上黑屏，累计到**第 3 次**才真正锁键鼠。单次误报不会让你看到黑屏。锁定之后，`session_unknown`（远程只是停下来看屏幕）在 `-HoldLockSec`（默认 20 秒）内保持锁定不动，不会一闪一闪。

## 一个有意思的发现：为什么不能直接禁用键盘

实现这个工具时最反直觉的一点：**鼠标能禁，键盘不能。**

Windows 策略保护整棵"含 Keyboard 类子孙设备"的设备子树。对键盘相关设备调用 `Disable-PnpDevice`，得到的是：

```
0x8004100C 不支持
```

这句没有信息量，于是绕过 cmdlet 直接调底层 `pnputil`，才拿到真实错误：

```
Cannot disable critical system device (0xE0000231)
```

再试键盘驱动服务本身：

```
ControlService(i8042prt) FAILED 1052
```

—— `i8042prt` 没有 stop 控制。

为了确认"这不是我们代码写错了"，做了**阳性对照**：同一台机器上取一个同样受 PnP 管理、但子树里**没有** Keyboard 类子孙的设备（`HID\VID_XXXX&PID_XXXX&MI_04`，HIDClass），用同一段代码调用同一个 API：

```
Disable-PnpDevice -InstanceId 'HID\VID_XXXX&PID_XXXX&MI_04' -Confirm:$false
→ 一次成功，状态 Disabled
```

结论清楚了：**代码没问题，是策略。** 键盘这条路上禁用设备走不通，只能退回用户态钩子——也就是上面那个只吞物理按键的 `WH_KEYBOARD_LL` 钩子。

> 顺带说明这个选择的代价与收益：钩子只在自己所在的会话里生效，所以守护进程必须跑在物理用户所在的会话（本工具用"登录时触发"的计划任务满足这一点，见 `docs/architecture.md`）。好处是不碰系统设备树，卸载干净、风险低。

## 安装

两种方式，任选一种。都需要 **PowerShell 7**（不是系统自带的 5.1）和**管理员权限**。

### 方式 A：用 Release 里的安装包（推荐给使用者）

1. 到 [Releases](../../releases) 下载 `ToDesk-Privacy-v1.0.0.zip`，解压到一个**固定目录**，例如 `D:\Tools\ToDesk-Privacy-v1.0.0`。
   - 路径里有中文或空格都没关系。
   - 装好之后不要随便移动或删除这个文件夹——开机自启是从这里启动的。
2. 确认有 PowerShell 7。打开终端输入 `pwsh -v`，能显示 `7.x` 就对了。没有的话：

   ```powershell
   winget install --id Microsoft.PowerShell -e
   ```

3. 双击目录里的 **`安装.cmd`**，UAC 弹框点"是"。
4. 看到 `[install] Done.` 就装好了。它会注册一个名为 `ToDeskPrivacyGuard` 的计划任务，你每次登录 Windows 时在后台自动启动守护。

   只想看安装会做什么、不真正安装：命令行执行 `安装.cmd --whatif`。

> 卸载：双击 `卸载.cmd`（需管理员）。它会停守护 → 恢复被禁用的键鼠 → 撤黑屏层 → 删计划任务。之后手动删掉文件夹即可。不改进程以外的注册表，也不卸载 ToDesk 本身。

### 方式 B：从源码跑（推荐给想改代码的人）

```powershell
git clone https://github.com/LenoLeonLeon/todesk-privacy-guard.git
cd todesk-privacy-guard
pwsh -File tools\install.ps1 -Install        # 注册计划任务（需管理员）
pwsh -File tools\install.ps1 -WhatIf         # 只看计划，不动系统
pwsh -File tools\todesk-privacy.ps1 -Status  # 看当前状态
```

不装自启、只想临时试一下：

```powershell
pwsh -File tools\todesk-privacy.ps1 -Start   # 前台起守护（Ctrl+C 结束）
pwsh -File tools\todesk-privacy.ps1 -Start -DryRun   # 只判定、不动任何东西
```

> 仓库里的 `install/` 目录放的是**打包用**的三个 `.cmd` 快捷入口，它们在 Release 的 zip 顶层（与 `tools/` 同级）才可用。要重建 zip 见 `scripts/build-package.ps1`。

## 使用体验（默认参数下的时序）

| 时刻 | 发生什么 |
|---|---|
| 远程端第一次操作 | 守护轮询到 `controlled`，记入 10 秒窗口 |
| **~3 秒** | 本机屏幕变黑，出现"正在被远程操控"（第 2 次确认） |
| **~4.5 秒** | 本机键鼠被锁死（第 3 次确认） |
| 远程中途停顿 | 20 秒内的停顿保持锁定，不闪屏、不一会黑一会亮 |
| **~3 秒**（断开后） | 屏幕恢复、键鼠解锁 |
| 你碰一下本机键鼠 | **立即**解锁并还屏，不用等远程断开 |

第一次运行时会自动"学习"这台机器有几台需要封锁的输入设备，并把这个数量钉住（写在 `tools\todesk-privacy.expected.json`）。学习结果**每台电脑各自生成，不要从别的电脑拷过来**——拷错了会一直判定"锁定不完整"。

锁定不完整（比如某台设备驱动特殊、禁不掉）时不会假装成功：状态转为 `degraded`，退避 60 秒，并把原因写进 `%LOCALAPPDATA%\ToDeskPrivacy\status.json` 和一条通知。

## 三个安全出口

不管发生什么，你都能出来：

1. **碰一下本机键盘或鼠标** → 立即解锁并恢复画面。（守护会把这次本机输入当成"你人在"，直接放弃锁定。）
2. **Ctrl+Alt+Del 永远有效** → 这个组合由 Windows 直接处理，不经过任何用户态钩子。黑屏时也能调出安全界面，在任务管理器里结束 `pwsh` 进程即可。
3. **强制解除**（前两个都不方便时，管理员终端）：

   ```powershell
   pwsh -File tools\emergency-unlock.ps1      # 一键：查状态 + Restore + Hide + Stop
   pwsh -File tools\todesk-privacy.ps1 -Stop  # 只停守护（内部先 Restore 再 Hide）
   pwsh -File tools\inputlock.ps1   -Restore  # 只恢复键鼠
   pwsh -File tools\overlay.ps1     -Hide     # 只撤黑屏
   pwsh -File tools\check-clean.ps1           # 查残留进程/状态文件/设备状态
   ```

> 万一键鼠完全无响应、上面都不行：长按电源键强制关机。重启后设备自动恢复正常（禁用状态不写进硬件）。

## 可调参数

一般不用动。要改，改计划任务的启动参数，或手动带参数运行 `todesk-privacy.ps1`。

| 参数 | 默认 | 作用 |
|---|---|---|
| `-VeilAtStreak` | `2` | 窗口内累计到第几次确认才上黑屏。调小＝更早黑屏。 |
| `-ConfirmStreak` | `3` | 窗口内累计到第几次确认才真正锁键鼠。调小＝更快锁。 |
| `-ConfirmWindowSec` | `10` | 上面那个"累计"的时间窗（秒）。只有窗内的确认才累加。 |
| `-HoldLockSec` | `20` | 远程停顿多久之内保持锁定不闪屏（秒）。调大＝更耐得住长时间不操作。 |
| `-HoldIdleSec` | `3` | 判定会话真的结束后，再等多久才还屏（秒）。 |
| `-AllowPartialLock` | `0` | 允许"只锁上一部分设备"仍算锁定。`0`＝必须全锁（严格）；`>0`＝可容忍最多几台锁不上。 |
| `-PollMs` | `1500` | 轮询间隔（毫秒）。 |

`-VeilAtStreak` 必须 `1 <= VeilAtStreak <= ConfirmStreak`；两者相等时黑屏和锁键鼠同时发生（没有"只遮挡"的中间态）。

其它排障用开关（正常使用不需要）：`-DryRun`（只判定不动手）、`-DetectorIsolation`（detector 改回独立进程+超时）、`-MaxOverlayRespawn`、`-DegradedBackoffSec`、`-ExpectedDeviceCount`。

## 实测证据

本机实测（Windows 11 24H2 / PowerShell 7.7 / ToDesk，2560×1600 单屏）：

| 验证项 | 结果 |
|---|---|
| **抓屏对照** | 黑屏层生效时 GDI 抓屏平均亮度 **72.5**（真实桌面；2026-11-29 验收记录，GDI 全屏抓取平均亮度）；加 `-NoExclude` 让黑屏层不设抓屏排除后 **1.66**（全黑）。差 43 倍，就是"人眼看到黑屏、抓屏看到桌面"的量化证据。 |
| **远程输入穿透** | 一段远程打字区间内钩子计数器 `passed` 从 **2 → 26**、`swallowed = 0`：远程注入的 24 个按键全部放行。 |
| **断开恢复** | 最后一次 `controlled` 到键鼠完全恢复 **3.9 秒**（默认 `-HoldIdleSec 3`）。 |
| **黑屏稳定性** | 锁定期间连续抓屏 **775 帧，全黑帧 0**（没有一帧闪回桌面）。 |
| **硬杀守护兜底** | 强制结束守护进程后，看门狗 + Job Object 在 **2.58 秒**内恢复设备、回收覆盖层、清空台账。 |
| **检测器误报** | 130 轮空闲采样 **0 误报**；离线自检 7 个向量全过（`sessiondetect.ps1 -SelfTest`）。 |

复现方法见 `docs/architecture.md`；限制与反例见 `docs/limitations.md`。

## 已知限制

诚实清单。**用之前请至少看完这一节。**

| 限制 | 说明 |
|---|---|
| **独占全屏盖不住** | 独占全屏的程序（某些全屏游戏、全屏播放器）会把自己的画面顶在最前面，黑屏层可能盖不上去——此时屏幕**可能不变黑**（键鼠封锁仍然生效）。改用窗口化 / 无边框窗口模式即可。 |
| **UAC 安全桌面 / 锁屏不在范围** | 这两个界面由系统接管，任何用户态程序都盖不住，也锁不了。 |
| **通知依赖系统设置** | 降级提示走 `NotifyIcon` 气泡（PS 7.7 移除了 WinRT Toast 投影）。关掉通知或开了"专注助手"就看不到。 |
| **多屏未实测** | 代码按"每块屏各一个覆盖层"设计，但只在单屏（2560×1600）上做过实测。多屏/混合缩放请自行验证。 |
| **只挡本机屏，不阻止对方录屏** | 它改变的是你显示器上的画面，不改变 ToDesk 的任何行为。对方录屏/截屏拿到的是真实桌面——那本来就是远程端该看到的东西。 |
| **Ctrl+Alt+Del 绕过钩子** | OS 设计如此，属安全兜底，不是漏洞。 |
| **不防病毒、不加密** | 它不是安全软件。 |
| **只对 ToDesk 生效** | 检测器的门槛 A 是"ToDesk 进程在运行"。换别的远控软件不会被识别（理论上若同样走 `SendInput` 注入，键盘那一层仍可用，但检测要自己改）。 |
| **本机注入型输入可能误判** | 宏键盘、AutoHotkey、自动化脚本自身的 `SendInput` + 真会话结构 + 你 15 秒没碰键鼠 → 仍可能判 `controlled`。已用"第 2 次才黑屏、第 3 次才锁"缓解。 |
| **`overlay.ps1 -Show` 会清空 `overlay.log`** | 历史日志不能当健康证据，要用 `overlay.pid` + 进程校验。 |

## 兼容性

- **系统**：Windows 10（2004 及以上，需要 `WDA_EXCLUDEFROMCAPTURE`）/ Windows 11，64 位。
- **解释器**：PowerShell 7.0+。系统自带的 Windows PowerShell 5.1 **不能运行**——启动器会明确拒绝并退出（`PS51_ONLY`，exit 9），不会装出一个跑不起来的任务。
- **远控软件**：ToDesk（实测）。未测试 AnyDesk / TeamViewer / 向日葵等；理论上只要它们同样走用户态 `SendInput` 注入，键盘层的"放行注入、吞掉物理"思路可复用，但**检测器需要另写**。
- **权限**：安装与锁定都需要管理员。守护以"登录时触发 + 最高权限"的计划任务运行。

## 免责声明

- 本工具**仅供个人隐私防护**：在你被别人远程协助时，遮住自己屏幕、挡住身边人的手。
- 它**不修改 ToDesk**、不逆向 ToDesk、不绕过任何授权或鉴权，不读取、不传输你的屏幕内容。它只在本机做三件事：判定是否有 ToDesk 会话、盖一层本地窗口、禁用本机输入设备。
- 它**不是**反监控 / 反取证 / 反管理的工具。在他人设备或受管理的企业设备上使用前，请确认你有权这么做。
- 按 MIT 许可"按原样"提供，不附带任何担保。锁定键鼠这件事有真实风险（理论上有卡死可能），作者已尽力提供三重安全出口，但**请务必先读上面"三个安全出口"一节**。使用风险自负。

## Star History

[![Star History Chart](https://api.star-history.com/svg?repos=LenoLeonLeon/todesk-privacy-guard&type=Date)](https://star-history.com/#LenoLeonLeon/todesk-privacy-guard&Date) [![CI](https://github.com/LenoLeonLeon/todesk-privacy-guard/actions/workflows/release.yml/badge.svg)](https://github.com/LenoLeonLeon/todesk-privacy-guard/actions/workflows/release.yml)

## License

[MIT](LICENSE) © 2026 LenoLeonLeon

---

[English version →](README.en.md)
