# Known limitations

An honest list. If something is not listed here, it is not because it was overlooked —
it is because we have not measured it yet.

## 1. Toast notifications are unavailable on this host

PowerShell 7.7 removed the WinRT projection; all three loading paths fail. The guard
therefore uses a `NotifyIcon` balloon, which can only prove "the call succeeded", not
that it was actually rendered.

## 2. The launcher fails honestly instead of pretending

`todesk-privacy.ps1` starts with `#Requires -Version 7.0`. If the launcher can only find
PowerShell 5.1, it **refuses to start** (stderr `FATAL` + `RESULT: PS51_ONLY` + exit 9),
and `install.ps1` refuses to register the task (exit 3, unless the diagnostic-only
`-AllowPs51` is passed). In other words: on a machine without pwsh 7, autostart does not
silently break — it fails loudly and leaves a diagnosable log.

## 3. GDI capture evidence does not cover DXGI

Veil invisibility was verified through GDI capture (including a negative control). If
ToDesk uses Desktop Duplication, the final evidence must be "the remote side sees the
real desktop".

## 4. Keyboard hooks are session-scoped

Low-level hooks only cover the session they run in. The guard must run inside the physical
user's session (the scheduled task is logon-triggered, which satisfies this).

## 5. Ctrl+Alt+Del bypasses the hook

By OS design — it is the safety valve.

## 6. Detector residual false-positive scenario

Local injected input (macro keyboard, AutoHotkey, an agent's own `SendInput`) plus a real
session shape plus 15 s of no physical input can still be judged `controlled`. Mitigated
by `-ConfirmStreak 3`: the first two confirmations only show the veil, no locking.

## 7. `overlay.ps1 -Show` clears `overlay.log`

History cannot be used as health evidence; rely on `overlay.pid` plus process validation
instead.

## 8. Keyboard device disable is blocked by Windows policy

Disabling the whole device subtree that contains Keyboard children returns
`0x8004100C (not supported)`; `pnputil` reports `Cannot disable critical system device
(0xE0000231)`; `i8042prt` has no stop control (`ControlService FAILED 1052`).
That is why the keyboard is blocked with a hook rather than by disabling hardware.
