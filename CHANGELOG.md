# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

Nothing yet.

## [1.0.0] - 2026-12-02

First public release. Everything below was measured on real hardware
(Windows 11 24H2, PowerShell 7.7, ToDesk, single 2560×1600 display) before it
shipped; the numbers are in `README.md` and the methodology is in
`docs/architecture.md`.

### Added

- **Black overlay that capture APIs cannot see** (`tools/overlay.ps1`) —
  full-screen topmost borderless window with
  `SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)`, so local eyes see a black
  hint screen while ToDesk captures the real desktop underneath.
  `WS_EX_TRANSPARENT | WS_EX_LAYERED | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW`
  let remote clicks and keystrokes pass through to the app below; the overlay
  swallows only `WM_CLOSE` / `SC_CLOSE` (Alt+F4 resistant), and is single-instance
  via a named mutex.
- **Input locking** (`tools/inputlock.ps1`) — a `WH_KEYBOARD_LL` hook that
  swallows physical keys and passes injected ones (`LLKHF_INJECTED`), plus PnP
  device disabling for mouse/touchpad/touchscreen, with a `device-state.json`
  ledger so every disabled device is restored. Modes: `-List`, `-ListJson`,
  `-Apply`, `-Restore`, `-Query`; exit codes 0/2/3/4/5 for scripting.
- **Three-gate session detector** (`tools/sessiondetect.ps1`) — veto
  prerequisite (a ToDesk process must be running), strong session structure
  (`b1` window / `b2` process shape / `b3` endpoint-port corroboration), and
  real non-physical input evidence. Modes: `-Once`, `-Replay`, `-Reset`,
  `-Explain`, `-SelfTest`.
- **State machine guard** (`tools/todesk-privacy.ps1`) — `idle` → `veil` →
  `full` → `degraded`, driven by a sliding confirmation window
  (`-ConfirmWindowSec 10`) with two hysteresis stages (`-VeilAtStreak 2`,
  `-ConfirmStreak 3`) and a lock hold (`-HoldLockSec 20` / `-HoldIdleSec 3`).
  All-or-nothing locking by default (`-AllowPartialLock 0`): an incomplete lock
  becomes `degraded` with a visible `status.json` and a 60 s backoff, never a
  silent half-protection.
- **Recovery watchdog** (`tools/watchdog.ps1`) — watches the guard PID; a Job
  Object reclaims the overlay if the guard is killed. Measured: devices
  restored, overlay reclaimed, ledger cleared 2.58 s after a hard kill.
- **Autostart installer** (`tools/install.ps1` + `tools/run-guard.cmd`) —
  registers a logon-triggered, highest-privilege scheduled task
  `ToDeskPrivacyGuard`; `-Install` / `-Uninstall` / `-WhatIf`. The interpreter
  is resolved at run time in five steps by `run-guard.cmd` (never a versioned
  hard-coded path); on a machine with only Windows PowerShell 5.1 the launcher
  refuses with `PS51_ONLY` / exit 9 and the installer declines to register, so
  a broken autostart is never installed silently.
- **Diagnostics** (`tools/check-clean.ps1`, `tools/emergency-unlock.ps1`) —
  leftover processes / state files / device status / scheduled task / hook
  inventory, and a one-shot forced unlock.
- **Packaging** — `scripts/build-package.ps1` rebuilds the release zip from
  `tools/` plus `install/*.cmd`; `.github/workflows/release.yml` builds and
  publishes it automatically for any `v*` tag.
- **Docs** — Chinese and English READMEs, `docs/architecture.md` (checklist,
  state machine, evidence), `docs/limitations.md` (honest limits).

### Changed

- Progressive locking is the default: the first `controlled` verdict changes
  nothing on screen, the second raises the veil, the third locks the inputs.
  A single false positive can no longer black out the screen.
- Hysteresis is split into two stages: `session_unknown` (remote merely paused)
  holds the lock for `-HoldLockSec`, while `idle` (session really gone) restores
  after `-HoldIdleSec`.
- The expected device count is pinned (`todesk-privacy.expected.json`) at first
  run and compared against the live ledger, so a truncated ledger cannot pass
  as "locked".

### Fixed

- A truncated device ledger previously read as a successful full lock; it is now
  detected as `degraded` (the pinned count wins over the live count).
- Stale `todesk-privacy.pid` files are cleaned up on install instead of
  accumulating.
- Desktop status shortcut no longer embeds a versioned PowerShell path; it
  delegates to `run-guard.cmd --print-exe` as the single resolution source.

### Security

- Does not modify ToDesk, does not reverse engineer it, does not bypass any
  authorisation. No screen content is read or transmitted; all decisions are
  local.
- Three independent ways out are always available: local input immediately
  releases the lock, `Ctrl+Alt+Del` never goes through the hook, and
  `tools/emergency-unlock.ps1` forces a full release.
- No registry settings, no system security settings, no boot-time state: a
  reboot always returns every device to normal.

### Known issues

- Exclusive-fullscreen applications can sit above the black layer (input
  locking still applies).
- UAC secure desktop and the lock screen are out of scope by design.
- Degradation notifications use a `NotifyIcon` balloon because PowerShell 7.7
  dropped the WinRT toast projection; whether they render depends on the user's
  notification settings.
- Multi-monitor was not measured. Only ToDesk was measured.

[Unreleased]: https://github.com/LenoLeonLeon/todesk-privacy-guard/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/LenoLeonLeon/todesk-privacy-guard/releases/tag/v1.0.0
