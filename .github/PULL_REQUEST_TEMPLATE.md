## 这个 PR 做了什么

<!-- 一句话说清楚。比如：多屏时给每块显示器各起一个覆盖层。 -->

## 为什么

<!-- 问题背景。有 issue 编号请写上：Closes #12 -->

## 改了哪些文件

<!-- 只列关键项，比如 tools/overlay.ps1、docs/limitations.md -->

-

## 怎么验证的

请把**环境和数字**填上——没有数字的"应该没问题"会被打回。

| 项 | 值 |
|---|---|
| Windows 版本 | <!-- 如 Windows 11 24H2 (26100.2314) --> |
| PowerShell 版本 | <!-- `$PSVersionTable.PSVersion` --> |
| 显示器 | <!-- 单屏 2560×1600 / 双屏混合缩放 … --> |
| 是否真机远程复现 | <!-- 是 / 否（否的话说明用了什么替代验证） --> |

验证步骤与结果：

1.
2.

## 自查清单

- [ ] `pwsh -File tools\sessiondetect.ps1 -SelfTest` 7 个向量全过
- [ ] `pwsh -File tools\todesk-privacy.ps1 -Start -DryRun` 观察过一轮真实判定
- [ ] 改到锁定/解锁行为的，重测了三个安全出口（本机输入立即解锁 / `Ctrl+Alt+Del` / `emergency-unlock.ps1`）
- [ ] `pwsh -File tools\check-clean.ps1` 无残留：无守护/覆盖层进程、无 `overlay.pid`、无 `device-state.json`、输入设备全 OK
- [ ] `.cmd` 内容仍是纯 ASCII（含注释）；`.ps1` 仍是 UTF-8 with BOM
- [ ] `git status --porcelain` 里没有 `*.log` / `*.pid` / `device-state.json` / `session-baseline.json` / `todesk-privacy.expected.json` / `*.zip`
- [ ] 改了行为或数字的，同步更新了 `README.md` 的实测证据表与 `CHANGELOG.md`
- [ ] 没有把本机路径、设备 InstanceId、内网 IP 写进代码或文档

## 破坏性变更？

<!-- 有没有改变默认参数、退出码、文件格式（device-state.json / status.json / expected.json）？
     有的话说明升级时用户要做什么。没有就写"无"。 -->
