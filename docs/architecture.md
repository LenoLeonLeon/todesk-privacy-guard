# 架构与状态机

本文写给要改这个项目的人。它说明每个组件负责什么、判定怎么成立、状态怎么流转、
以及"已验证"这件事在本项目里具体指什么。

---

## 1. 组件一览

```
                    ┌──────────────────────────────────────────┐
                    │  run-guard.cmd  （计划任务的动作）        │
                    │  五级解析解释器 → pwsh -File ...          │
                    └───────────────────┬──────────────────────┘
                                        │ 启动
                    ┌───────────────────▼──────────────────────┐
                    │  todesk-privacy.ps1  （状态机守护）       │
                    │  每 -PollMs(1500) 一轮：                  │
                    │   1. 问 detector 要一个 verdict           │
                    │   2. 维护 10s 滑动窗口，算 streak          │
                    │   3. 按状态机执行：遮 / 锁 / 撤 / 退避     │
                    └───┬───────────────┬──────────────────┬───┘
                        │ 同进程调用     │ 子进程            │ 子进程
              ┌─────────▼──────┐  ┌─────▼──────────┐  ┌────▼──────────┐
              │sessiondetect   │  │overlay.ps1     │  │inputlock.ps1  │
              │三道门槛 A/B/C  │  │全屏黑层        │  │钩子 + PnP 禁用 │
              └────────────────┘  └────────────────┘  └────┬──────────┘
                                                            │ 台账
                                              ┌─────────────▼──────────┐
                                              │ device-state.json      │
                                              │ （禁用了哪些设备）      │
                                              └─────────────┬──────────┘
                                                            │ 监视
                                              ┌─────────────▼──────────┐
                                              │ watchdog.ps1 + Job 对象 │
                                              └────────────────────────┘
```

| 组件 | 职责 | 关键接口 |
|---|---|---|
| `todesk-privacy.ps1` | 状态机守护：唯一决定"遮/锁/撤"的地方 | `-Start` `-Stop` `-Status` `-Simulate` `-DryRun` |
| `sessiondetect.ps1` | 只读判定：输出一个 verdict，不改任何东西 | `-Once` `-Replay` `-Reset` `-Explain` `-SelfTest` |
| `inputlock.ps1` | 键鼠封锁与恢复 | `-List` `-ListJson` `-Apply` `-Restore` `-Query` |
| `overlay.ps1` | 黑屏层 | `-Show` `-Hide` `-DurationSeconds`（`-NoExclude` 仅诊断） |
| `watchdog.ps1` | 台账换代保护 + 超时恢复 | `-OwnerPid` `-TimeoutSec` |
| `install.ps1` | 计划任务注册/卸载 | `-Install` `-Uninstall` `-WhatIf` |
| `run-guard.cmd` | 运行时找解释器（单一解析源） | 无参 / `--dryrun` / `--print-exe` |

**一条设计约束**：解释器的解析逻辑只存在于 `run-guard.cmd` 一处。`install.ps1`
生成的桌面快捷方式调 `run-guard.cmd --print-exe`，而不是自己再写一份 pwsh 路径
（Store 版 PowerShell 升级会改目录名，硬写就会失效）。

---

## 2. 判定：三道门槛（`sessiondetect.ps1`）

verdict 只有四个值：`idle` / `session_unknown` / `controlled` / `local_control`。
判 `controlled` 必须**同时**满足下面三道，缺一不可。

### 门槛 A · 否决性前置：ToDesk 必须在运行

```
没有 ToDesk 进程 → 直接 idle，后面两道不用看
```

这是"只对 ToDesk 生效"的实现方式，也是把误报压下去的第一道闸。它是否会否决一切：
不会——A 通过不代表是远程操控，只代表"有资格继续判"。

### 门槛 B · 强会话结构：b1 / b2 / b3 互相印证

| 信号 | 看什么 | 为什么需要它 |
|---|---|---|
| `b1` | ToDesk 的**会话窗口**存在（窗口类名/标题特征） | 主界面常驻 ≠ 有人在连；会话窗口才是"这次连接" |
| `b2` | **会话进程形态**（进程名 + 启动参数/父子关系特征） | 单纯有 `ToDesk.exe` 不够，要区分"待机"和"被连" |
| `b3` | **连接端点/监听端口**能对上 | 会话结构里要有对端，才叫远程 |

三个信号设计成互相印证而不是任一即可：只有 b1 就容易被"窗口留着没关"骗到；
只有 b3 容易被本机其他网络活动干扰。

### 门槛 C · 真实输入证据：必须看到非物理输入事件

光有窗口、光有进程、光有连接都不够——必须在本机 **Raw Input 层**观察到
**不是来自物理设备**的输入事件。这是"真的有人在操作"的直接证据，也是把
"连上了但没人动"（`session_unknown`）和"正在被操控"（`controlled`）分开的依据。

> 判定为 `local_control` 的条件是对偶的：看到了**物理**输入事件。守护把它当成
> "有人坐在电脑前"，立即放弃锁定并还屏（见第 5 节的安全出口 1）。

排障时用 `-Explain`：它打印每道门槛的判据、当前值和"还差什么"，且不写任何文件。

---

## 3. 状态机（`todesk-privacy.ps1`）

```
                  ┌────────────────────────────────────────┐
                  │                                        │
        ┌─────────▼─────────┐   累计 streak >= VeilAtStreak(2)
        │       idle        ├──────────────────────────────┐
        │ （什么都不做）      │                              │
        └─────────▲─────────┘                    ┌─────────▼─────────┐
                  │                              │ locked stage=veil │
                  │  会话消失 / 本机物理输入        │ 只遮挡，不锁设备    │
                  │  / -Stop                     └─────────┬─────────┘
                  │                                        │ streak >= ConfirmStreak(3)
                  │                              ┌─────────▼─────────┐
                  │                              │ locked stage=full │
                  │                              │ 遮挡 + 键鼠封锁    │
                  │                              └─────────┬─────────┘
                  │                                        │ 锁定不完整 /
                  │                                        │ 不可判定 / rc 异常
                  │                              ┌─────────▼─────────┐
                  └──────────────────────────────┤     degraded      │
                     Restore → Hide → 退避 60s   │ 全有或全无的回滚   │
                                                 └───────────────────┘
```

- **`idle`**：verdict 非 `controlled` 且不在迟滞窗口内。什么都不做。
- **`locked` (stage=`veil`)**：已过第 2 次确认，只上黑屏。此时**设备一台都没禁**——
  这是"误报成本最低"的中间态。
- **`locked` (stage=`full`)**：已过第 3 次确认，`inputlock -Apply` 锁键鼠，并拉起覆盖层，
  再拉看门狗。
- **`degraded`**：锁定不完整（锁上的 < 应锁的 - `-AllowPartialLock`）、或判定不可信
  （detector 连续失败超阈值）、或 `inputlock` 返回异常码。处理顺序固定
  **`Restore → Hide → degraded`**，然后退避 `-DegradedBackoffSec`(60) 秒。退避期间
  即使 detector 报 `controlled` 也不再尝试锁定——避免每轮刷屏重试、避免"半锁着"。

### 滑动窗口而不是"连续 N 次"

`-ConfirmWindowSec`(10) 是**时间窗**，计的是"最近 10 秒内出现过几轮 `controlled`"，
不是"连续几轮"。

原因很实际：真人打字是断续的（敲 1 秒停 2 秒）。在 1.5 秒的轮询粒度下，
"严格连续"几乎永远凑不满 streak，于是保护永远不生效。窗口计数把"断续但持续的
远程操作"正确地累加，同时让偶发单次误报在窗口过期后自然归零。

每轮 `controlled` 记一个时间戳；超窗记录自动剔除。**非 `controlled` 轮不清零**，
只让窗口自然过期。

---

## 4. 两档迟滞（防闪屏）

会话结束后不立刻还屏，否则远程一停顿就黑一下、又亮一下。

| 档 | 触发条件 | 行为 | 默认 |
|---|---|---|---|
| **档 1 · `session_unknown`** | 会话结构还在，只是此刻没有输入（远程在停下来看屏幕） | 保持锁定**不动**：不解锁、不撤覆盖层、不 `Restore` | `-HoldLockSec 20` |
| **档 2 · `idle`** | 会话窗口/会话进程都消失了（会话真的结束） | 只留几秒吃掉瞬时抖动，然后 `Restore → Hide` | `-HoldIdleSec 3` |

两档分开的意义：把"远程看文档的 30 秒"和"远程真的断了"区分开。前者 20 秒内不动，
后者 3 秒内还屏。实测断连到完全恢复 **3.9 秒**。

---

## 5. 安全出口（优先级从高到低）

1. **本机物理输入** → verdict 转 `local_control` → 守护立即 `Restore → Hide`。
   这是最高优先级的出口，**不经过任何确认、不看 streak**。
2. **`Ctrl+Alt+Del`** → 由 Windows 自己处理，不经过任何用户态钩子。黑屏和锁键盘
   都不影响它。用户可以从安全界面结束 `pwsh`。
3. **`emergency-unlock.ps1`** → 依次：看状态 → `inputlock -Query` → 列相关进程 →
   `inputlock -Restore` → `overlay -Hide` → `todesk-privacy -Stop` → 复查 Error 设备数。
4. **强制结束进程** → 看门狗 + Job 对象兜底（见下）。

### 看门狗与 Job 对象

- `inputlock -Apply` 时记录 owner PID；`watchdog.ps1 -OwnerPid` 监视它。owner 消失
  且台账仍有条目 → 自动 `Restore`（台账带**换代保护**，旧代 watchdog 不会误清新一代的台账）。
- 覆盖层进程被放进 Job 对象，owner 内核级终止时 Job 关闭 → 覆盖层被回收，
  不会留下一块没人管的黑屏。

实测：**硬杀守护 → 2.58 秒**设备恢复、覆盖层回收、台账清空。

### 全有或全无

默认 `-AllowPartialLock 0`：锁上的台数必须等于应锁台数，否则判 `degraded`。
"应锁台数"在首次运行时学习并**钉住**在 `todesk-privacy.expected.json`，
之后每轮拿实时台账与它比对——所以把台账改小（5 条）不会被当成"全锁上了"。
需要容忍特殊情况（某台设备禁不掉）时显式设 `-AllowPartialLock 1`，
此时 `status.json` 会标 `partialLock=true` 并列出 `missing[]`。

---

## 6. "已验证"在本项目里指什么

每条结论都要有可复现的对照，不接受"看起来对"。

| 结论 | 验证方法 | 结果 |
|---|---|---|
| 黑屏层对抓屏不可见 | 同一帧两种抓法：正常 `-Show`（应看到桌面）vs `-Show -NoExclude`（应看到黑屏）。比较 GDI 抓屏平均亮度 | 72.5（桌面）vs 1.66（全黑），43 倍 |
| 远程按键不被吞 | 锁定时统计钩子计数器在一次远程打字区间内的增量 | `passed 2→26`、`swallowed=0` |
| 黑屏不闪 | 锁定期间连续抓屏，统计"非全黑帧" | 775 帧，全黑帧 0 |
| 断开及时恢复 | 最后一次 `controlled` → `-Query` 报未锁的耗时 | 3.9 s |
| 守护被杀也能恢复 | 硬杀守护 PID，计时到设备恢复 + 覆盖层回收 | 2.58 s |
| 判定不误报 | 130 轮空闲采样 + `-SelfTest` 离线向量 | 0 误报，7/7 |

抓屏对照的做法（诊断用，不要在日常使用）：

```powershell
pwsh tools\overlay.ps1 -Show -NoExclude   # 负向对照：黑层可被抓到
pwsh tools\overlay.ps1 -Hide              # 收尾，务必确认 overlay.pid 已消失
```

> README 里那张截图正是用 `-NoExclude` 拍的——**只有不设抓屏排除，黑屏层才会
> 出现在图里**。正常运行时它抓不到，这也是它能在 ToDesk 底下隐身的原因。

---

## 7. 文件与运行时产物

| 文件 | 位置 | 是否进版本库 | 说明 |
|---|---|---|---|
| `device-state.json` | `tools\` | ❌ | 禁用台账。**不要手动删**，否则可能留下被禁用却没人负责恢复的设备 |
| `todesk-privacy.expected.json` | `tools\` | ❌ | 钉住的应锁台数，**每台机器各自学习** |
| `session-baseline.json` | `tools\` | ❌ | 检测器学到的会话基线 |
| `overlay.pid` | `tools\` | ❌ | 覆盖层 PID；`-Hide` 后必须消失 |
| `todesk-privacy.pid` | `tools\` | ❌ | 守护 PID |
| `*.log` | `tools\` | ❌ | `todesk-privacy.log` / `overlay.log` / `sessiondetect.log` / `run-guard.log` |
| `status.json` | `%LOCALAPPDATA%\ToDeskPrivacy\` | —（系统位置） | 用户可见状态，`degraded` 时写原因 |
| 计划任务 | `ToDeskPrivacyGuard` | —（系统对象） | 登录触发、最高权限 |

诊断一律用 `check-clean.ps1`：它检查残留进程、状态文件、设备 Error 数、计划任务、
键盘钩子进程，是"收工前最后一条命令"。
