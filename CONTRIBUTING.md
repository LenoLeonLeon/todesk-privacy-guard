# 贡献指南 · Contributing

谢谢你想帮忙。这个项目很小，规则也很少，但有几点务必先看。

## 第一件事：确认署名与提交身份

占位符在 v1.0.0 发布前已统一填成本仓库维护者 `LenoLeonLeon`。
如果你 fork 出来自己维护，检查这三处：

1. **版权行**（`LICENSE` 第 3 行）：

   ```
   Copyright (c) 2026 LenoLeonLeon
   ```

   `README.md` / `README.en.md` 底部的署名一并改掉。

2. **Git 提交身份**（仓库本地，不影响你的全局配置）：

   ```powershell
   git config --local user.name  "你的名字"
   git config --local user.email "你的邮箱（或 GitHub noreply 地址）"
   ```

   本仓库的本地身份是 `LenoLeonLeon <LenoLeonLeon@users.noreply.github.com>`
   （GitHub noreply 地址，不带数字前缀），它只存在于 `.git/config` 里。

3. **链接里的 owner/repo**：`README*.md`、`CHANGELOG.md`、`.github/` 里的
   `LenoLeonLeon/todesk-privacy-guard`，fork 后换成你自己的地址。

## 能改什么、别改什么

| 目录 / 文件 | 说明 |
|---|---|
| `tools/*.ps1`、`tools/*.cmd` | **程序本体。** 改之前先读 `docs/architecture.md`，里面有每道门槛的判据和已验证的数字。改完必须重新验证，并把新数字同步到 README 的"实测证据"表。 |
| `install/*.cmd` | 打包用的三个快捷入口，**必须保持纯 ASCII + CRLF**（原因见下）。它们在 Release 的 zip 顶层才可用。 |
| `docs/` | 架构、限制、截图。 |
| `scripts/build-package.ps1` | 维护者工具，重建 Release zip。 |
| `README*.md`、`CHANGELOG.md` | 面向使用者的文档。 |

### 两条硬规则（Windows 相关，踩过坑）

1. **`.cmd` / `.bat` 内容只能是 ASCII。** cmd.exe 按 OEM 代码页解析脚本，
   中文字节会变成乱码命令，报"不是内部或外部命令"。中文只放在注释以外的
   地方不行——注释也不行。文件名可以是中文（比如 `安装.cmd`），内容不行。
2. **`.ps1` 必须是 UTF-8 with BOM。** 没有 BOM 时，Windows PowerShell 5.1
   会把中文读成乱码（排障脚本仍可能被 5.1 打开）。仓库里的脚本已经有 BOM，
   编辑时别把它弄丢（VS Code 右下角选 "UTF-8 with BOM"）。
   行尾用 LF 即可（`tools/` 下现有脚本就是 LF）。

## 提交信息

用 [Conventional Commits](https://www.conventionalcommits.org/)：

```
feat: add -HoldLockSec validation
fix: restore devices when ledger is truncated
docs: clarify exclusive-fullscreen limitation
chore: bump release workflow actions
```

## 修改判定逻辑时的最低要求

检测与锁定是这个项目的全部价值，改它必须带证据：

1. 跑 `pwsh -File tools\sessiondetect.ps1 -SelfTest`（离线向量，7 个全过）；
2. 跑 `pwsh -File tools\sessiondetect.ps1 -Once`，确认只是读、不写；
3. 用 `pwsh -File tools\todesk-privacy.ps1 -Start -DryRun` 观察一轮真实判定；
4. 任何"锁定/解锁"行为的变化，都要重新测一遍**安全出口**（本机输入立即解锁、
   `emergency-unlock.ps1`、以及碰键鼠后设备状态全 OK）；
5. 收尾跑 `pwsh -File tools\check-clean.ps1`，确认无残留进程、无 `overlay.pid`、
   无 `device-state.json`、输入设备全 OK。

## Pull Request

- 一个 PR 做一件事，说明**为什么**（不只是改了哪几行）。
- Windows 相关改动请注明测试环境：系统版本、PowerShell 版本、单屏/多屏、是否真机远程。
- 涉及判定门槛或锁定时序的改动，请把复现步骤和数字写进 PR 描述——
  没有数字的"应该没问题"会被打回。
- 提交前确认 `git status --porcelain` 里没有日志/状态文件
  （`*.log`、`*.pid`、`device-state.json`、`session-baseline.json`、
  `todesk-privacy.expected.json`、`*.zip` 都已在 `.gitignore` 里）。

## 不要做的事

- 不要提交任何 `*.log`、`*.pid`、`device-state.json`、
  `session-baseline.json`、`todesk-privacy.expected.json`、`dist*`、`*.zip`。
  前四个是运行时产物，后两个是**本机学习结果**——把某台机器的
  `todesk-privacy.expected.json` 提交上去，会让别人的机器判定错误。
- 不要把本机路径、设备 InstanceId、内网 IP 写进代码或文档。
- 不要为了"更彻底"去改 ToDesk 本身、去逆向它、或去绕过它的授权。

## 行为准则

参与即表示同意 [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)。
安全问题请走 [SECURITY.md](SECURITY.md)，不要开公开 issue。
