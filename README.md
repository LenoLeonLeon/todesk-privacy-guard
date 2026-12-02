# ToDesk Privacy Guard

**[中文版](README.zh-CN.md)** · English

> While someone is controlling this PC over ToDesk, your local screen turns black and shows "remotely controlled" — and the local keyboard and mouse are locked. **The remote side still sees and operates the real desktop as usual.** When the session ends, everything comes back automatically.

![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)
![Platform: Windows](https://img.shields.io/badge/platform-Windows%2010%2F11%20x64-0078D6.svg)
![PowerShell 7+](https://img.shields.io/badge/PowerShell-7%2B-5391FE.svg)
![Release v1.0.0](https://img.shields.io/badge/release-v1.0.0-brightgreen.svg)

![The black overlay](docs/images/overlay.png)


[![CI](https://github.com/LenoLeonLeon/todesk-privacy-guard/actions/workflows/release.yml/badge.svg)](https://github.com/LenoLeonLeon/todesk-privacy-guard/actions/workflows/release.yml)


---

<!-- TOC -->
<details open>
<summary><b>Table of Contents</b></summary>

- [What it is](#what-it-is)
- [Why anyone needs this](#why-anyone-needs-this)
- [How it works](#how-it-works)
- [An interesting finding: why the keyboard cannot just be disabled](#an-interesting-finding-why-the-keyboard-cannot-just-be-disabled)
- [Installation](#installation)
- [What it feels like (default timings)](#what-it-feels-like-default-timings)
- [Three ways out](#three-ways-out)
- [Tunables](#tunables)
- [Measured evidence](#measured-evidence)
- [Known limitations](#known-limitations)
- [Compatibility](#compatibility)
- [Disclaimer](#disclaimer)

</details>
<!-- /TOC -->

## What it is

A small Windows tool. It watches whether this machine is **currently being controlled over ToDesk**, and once that is confirmed it does two things:

1. Covers the local display with a full-screen black layer reading "remotely controlled / local keyboard and mouse are locked";
2. Locks the physical keyboard, mouse and touchpad.

The important part: **that black layer is invisible to screen-capture APIs.** What the remote side captures is the real desktop underneath it — the other person keeps working exactly as before, completely unaffected — while the physical monitor in front of you shows nothing but the black screen.

About 3 seconds after the session ends, the screen is restored and the inputs are released.

## Why anyone needs this

Remote assistance means sharing a screen.

Someone helps you debug a server, or you remote into your own home desktop to install something. Meanwhile whoever is physically sitting next to that computer — a roommate, a family member, a colleague, a client's employee, the next person at a shared desk — can see everything on it: your chat windows, your mail, your password manager, the document you haven't sent yet. They can also reach over and touch the keyboard.

What you want is: **the remote person keeps working, the person next to you sees and touches nothing.**

That is the entire feature set.

## How it works

### 1. The black layer: invisible to capture, visible to eyes

`overlay.ps1` creates a borderless, topmost, full-screen black window and draws the Chinese hint text itself. It then calls `SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)` (`0x11`) — the official Windows 10 2004+ API meaning "keep this window out of screen capture".

So the same screen shows two different pictures:

- **the physical monitor**: black screen with the hint text (the composited result, which eyes see);
- **any capture API** (BitBlt / `Graphics.CopyFromScreen` / Desktop Duplication): only the real desktop that sits underneath the black layer.

ToDesk captures the latter.

The window also carries `WS_EX_TRANSPARENT | WS_EX_LAYERED | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW`: hit-test transparency lets the remote **clicks pass through** to the app below, and no-activate keeps keyboard focus on the app below forever. The overlay itself swallows nothing except `WM_CLOSE` / `SC_CLOSE` (so Alt+F4 cannot dismiss it).

### 2. Input locking: swallow physical keys, let injected ones through

Keyboard and mouse are handled separately, because they are not equally controllable:

- **Keyboard** — a `WH_KEYBOARD_LL` low-level hook checks `KBDLLHOOKSTRUCT.flags` for `LLKHF_INJECTED` on every key event. **Injected events (which is how remote control delivers input) carry that bit and are passed through; events without it are real fingers on real keys and are swallowed.** The remote side can type; the local keyboard does nothing.
- **Mouse / touch** — PnP device disabling (`Disable-PnpDevice`) across the candidate mouse, touchpad and touchscreen devices, tracked in a ledger (`device-state.json`) so every disabled device gets enabled again on release.

### 3. Detection: all three gates must agree

`sessiondetect.ps1` emits `idle` / `session_unknown` / `controlled` / `local_control` every poll. `controlled` requires all three:

| Gate | What it checks |
|---|---|
| **A · veto prerequisite** | A ToDesk process must be running. No ToDesk, never lock — this tool does not care about other remote software. |
| **B · strong session structure** | Three session signals must corroborate each other: `b1` (the ToDesk session window), `b2` (session process shape), `b3` (connection endpoint/port). |
| **C · real input evidence** | The machine must actually observe a **non-physical input event** at the Raw Input layer. A window and a process alone are not enough. |

Even then there is hysteresis, against both false positives and flicker. `todesk-privacy.ps1` records consecutive `controlled` verdicts in a 10-second sliding window: **the 2nd** occurrence raises the black layer, **the 3rd** actually locks the inputs. One spurious verdict never turns your screen black. Once locked, `session_unknown` (the remote person simply paused to read) keeps the lock for `-HoldLockSec` (20 s default) without flickering.

## An interesting finding: why the keyboard cannot just be disabled

The most counter-intuitive part of building this: **the mouse can be disabled, the keyboard cannot.**

Windows policy protects the entire device subtree containing any descendant of class Keyboard. Calling `Disable-PnpDevice` on a keyboard-related device returns:

```
0x8004100C  Not supported
```

That message carries no information, so bypass the cmdlet and call `pnputil` directly; the real error is:

```
Cannot disable critical system device (0xE0000231)
```

And the keyboard driver service itself:

```
ControlService(i8042prt) FAILED 1052
```

— `i8042prt` has no stop control.

To prove this is **not a bug in our code**, a **positive control** was run on the same machine: take a device that is likewise PnP-managed but whose subtree contains **no** Keyboard-class descendant (`HID\VID_XXXX&PID_XXXX&MI_04`, class HIDClass) and call the same API from the same code:

```
Disable-PnpDevice -InstanceId 'HID\VID_XXXX&PID_XXXX&MI_04' -Confirm:$false
→ succeeded on the first attempt, status Disabled
```

So: **the code is fine, it is policy.** Device disabling is a dead end for the keyboard, and the fallback is the user-mode hook described above — one that swallows only physical keys.

> The trade-off, stated plainly: a low-level hook only covers the session it lives in, so the guard has to run inside the physical user's session (this tool satisfies that with a "trigger at logon" scheduled task; see `docs/architecture.md`). In exchange it never touches the system device tree, which makes it easy to uninstall and low-risk to run.

## Installation

Either route. Both need **PowerShell 7** (not the built-in 5.1) and **administrator rights**.

### Route A — the release package (for users)

1. Grab `ToDesk-Privacy-v1.0.0.zip` from [Releases](../../releases) and extract it to a **fixed folder**, e.g. `D:\Tools\ToDesk-Privacy-v1.0.0`.
   - Chinese characters and spaces in the path are fine.
   - Do not move or delete that folder afterwards — autostart launches from it.
2. Make sure PowerShell 7 is present: run `pwsh -v` and expect `7.x`. If not:

   ```powershell
   winget install --id Microsoft.PowerShell -e
   ```

3. Double-click **`安装.cmd`** in that folder and accept the UAC prompt.
4. When you see `[install] Done.` you are set. It registers a scheduled task named `ToDeskPrivacyGuard` that starts the guard in the background at every logon.

   Just want to see what it would do? `安装.cmd --whatif` prints the plan and changes nothing.

> Uninstall: double-click `卸载.cmd` (admin). It stops the guard, re-enables the disabled input devices, removes the overlay and deletes the scheduled task. Then delete the folder. It does not touch the registry beyond that task, and it does not uninstall ToDesk itself.

### Route B — from source (for people who want to change the code)

```powershell
git clone https://github.com/LenoLeonLeon/todesk-privacy-guard.git
cd todesk-privacy-guard
pwsh -File tools\install.ps1 -Install        # register the scheduled task (admin)
pwsh -File tools\install.ps1 -WhatIf         # print the plan, change nothing
pwsh -File tools\todesk-privacy.ps1 -Status  # current state
```

Try it without installing autostart:

```powershell
pwsh -File tools\todesk-privacy.ps1 -Start            # foreground guard (Ctrl+C to stop)
pwsh -File tools\todesk-privacy.ps1 -Start -DryRun    # decide only, act on nothing
```

> The `install/` folder in this repo holds the three **packaging** `.cmd` entry points; they only work at the top level of the release zip, next to `tools/`. To rebuild the zip, see `scripts/build-package.ps1`.

## What it feels like (default timings)

| Moment | What happens |
|---|---|
| Remote side touches anything | the guard polls a `controlled` verdict and records it in the 10 s window |
| **~3 s** | the local screen turns black with "remotely controlled" (2nd confirmation) |
| **~4.5 s** | the local keyboard and mouse are locked (3rd confirmation) |
| remote pauses | pauses under 20 s keep the lock — no flicker, no blinking |
| **~3 s** after disconnect | screen restored, inputs released |
| you touch the local keyboard or mouse | **immediate** unlock and restore, no need to wait for the session to end |

The first run learns how many input devices need locking on this machine and pins that number (`tools\todesk-privacy.expected.json`). That result is **per machine — never copy it from another computer**, or the guard will keep reporting an incomplete lock.

An incomplete lock is never silently reported as success: the state becomes `degraded`, backs off for 60 s, and records the reason in `%LOCALAPPDATA%\ToDeskPrivacy\status.json` plus a notification.

## Three ways out

Whatever happens, you can get out:

1. **Touch the local keyboard or mouse** → immediate unlock and restore. (The guard reads that local input as "a human is here" and gives up the lock.)
2. **Ctrl+Alt+Del always works** → Windows handles that combination itself, bypassing every user-mode hook. You can raise the security screen even while the overlay is up and end the `pwsh` process in Task Manager.
3. **Force release** (admin terminal), when the first two are inconvenient:

   ```powershell
   pwsh -File tools\emergency-unlock.ps1      # status + Restore + Hide + Stop, in one go
   pwsh -File tools\todesk-privacy.ps1 -Stop  # stop the guard only (Restore then Hide inside)
   pwsh -File tools\inputlock.ps1   -Restore  # release inputs only
   pwsh -File tools\overlay.ps1     -Hide     # remove the black layer only
   pwsh -File tools\check-clean.ps1           # look for leftovers: processes, state files, devices
   ```

> If the inputs are completely dead and none of the above helps: hold the power button. After a reboot every device is back to normal (the disabled state is not written into hardware).

## Tunables

Normally you never touch these. To change them, edit the scheduled task's arguments or run `todesk-privacy.ps1` by hand with the flag.

| Parameter | Default | Effect |
|---|---|---|
| `-VeilAtStreak` | `2` | how many confirmations inside the window before the black layer appears (lower = earlier) |
| `-ConfirmStreak` | `3` | how many confirmations before the inputs are actually locked (lower = faster) |
| `-ConfirmWindowSec` | `10` | the window (seconds) those confirmations are counted in |
| `-HoldLockSec` | `20` | how long a remote pause keeps the lock without flicker (seconds) |
| `-HoldIdleSec` | `3` | grace period (seconds) after the session is judged over, before restoring |
| `-AllowPartialLock` | `0` | tolerate a partial lock. `0` = all devices must lock; `>0` = tolerate up to N failures |
| `-PollMs` | `1500` | poll interval in milliseconds |

`-VeilAtStreak` must satisfy `1 <= VeilAtStreak <= ConfirmStreak`; when they are equal, the black layer and the lock happen together (no veil-only stage).

Diagnostic switches (not needed in normal use): `-DryRun`, `-DetectorIsolation`, `-MaxOverlayRespawn`, `-DegradedBackoffSec`, `-ExpectedDeviceCount`.

## Measured evidence

Measured on a real machine (Windows 11 24H2 / PowerShell 7.7 / ToDesk, single 2560×1600 display):

| Check | Result |
|---|---|
| **Capture A/B** | with the black layer active, GDI capture mean luma **72.5** (the real desktop; 2026-11-29 acceptance run, full-screen GDI capture mean luma); with `-NoExclude` (black layer not excluded from capture) **1.66** (fully black). A 43× gap — the quantitative proof of "eyes see black, capture sees the desktop". |
| **Remote input passthrough** | across one remote typing interval the hook counters went `passed` **2 → 26** with `swallowed = 0`: all 24 remotely injected keystrokes were passed through. |
| **Recovery on disconnect** | last `controlled` verdict to fully released inputs: **3.9 s** (default `-HoldIdleSec 3`). |
| **Overlay stability** | **775** consecutive capture frames while locked, **0** black-frame drops (not one frame flickered back to the desktop). |
| **Watchdog fallback** | after killing the guard process hard, watchdog + Job Object restored the devices, reclaimed the overlay and cleared the ledger in **2.58 s**. |
| **Detector false positives** | 130 idle sampling rounds, **0** false positives; 7/7 offline self-test vectors pass (`sessiondetect.ps1 -SelfTest`). |

Reproduction details are in `docs/architecture.md`; limits and counter-examples are in `docs/limitations.md`.

## Known limitations

An honest list. **Please at least read this section before using it.**

| Limitation | Detail |
|---|---|
| **Exclusive fullscreen wins** | exclusive-fullscreen apps (some games, some video players) put themselves above everything, so the black layer may not cover them — the screen **may not turn black** (input locking still applies). Use windowed / borderless mode. |
| **UAC secure desktop / lock screen out of scope** | Both are owned by the system; no user-mode program can cover or lock them. |
| **Notifications depend on system settings** | degradation notices go through a `NotifyIcon` balloon (PS 7.7 dropped the WinRT toast projection). With notifications off or focus assist on, you will not see them. |
| **Multi-monitor untested** | The code is written for one overlay per display but was only measured on a single 2560×1600 screen. Verify multi-monitor and mixed scaling yourself. |
| **Covers the local screen only** | It changes what your monitor shows, not what ToDesk does. If the remote side records its session, it captures the real desktop — which is exactly what the remote side is supposed to see. |
| **Ctrl+Alt+Del bypasses the hook** | By OS design. That is the safety net, not a hole. |
| **Not antivirus, not encryption** | It is not security software. |
| **ToDesk only** | Gate A is "a ToDesk process is running". Other remote tools will not be recognised (the keyboard layer would still apply if they also inject via `SendInput`, but the detector needs rewriting). |
| **Locally injected input can mislead it** | Macro keyboards, AutoHotkey, an automation script's own `SendInput`, plus a real session structure and 15 s without local input can still produce `controlled`. Mitigated by "veil at #2, lock at #3". |
| **`overlay.ps1 -Show` truncates `overlay.log`** | Old logs are not health evidence; use `overlay.pid` plus process checks. |

## Compatibility

- **OS**: Windows 10 (2004 or later — `WDA_EXCLUDEFROMCAPTURE` is required) / Windows 11, 64-bit.
- **Interpreter**: PowerShell 7.0+. The built-in Windows PowerShell 5.1 **cannot run it** — the launcher refuses explicitly (`PS51_ONLY`, exit 9) instead of registering a task that would never work.
- **Remote tool**: ToDesk (measured). AnyDesk / TeamViewer / Sunlogin etc. are untested; in principle the keyboard layer's "pass injected, swallow physical" idea carries over as long as they also inject through user-mode `SendInput`, but **the detector would have to be rewritten**.
- **Privileges**: installation and locking both need administrator. The guard runs as a "trigger at logon, highest privileges" scheduled task.

## Disclaimer

- This tool is **for personal privacy protection**: while someone assists you remotely, it hides your own screen and stops the hands of whoever sits next to you.
- It does **not** modify ToDesk, does not reverse engineer it, and does not bypass any authorisation or authentication. It neither reads nor transmits your screen content. Locally it does exactly three things: decide whether a ToDesk session exists, put up a local window, and disable local input devices.
- It is **not** an anti-surveillance, anti-forensics or anti-management tool. Before using it on someone else's machine or on a managed corporate device, make sure you are allowed to.
- Provided "as is" under MIT, without warranty of any kind. Locking input carries real risk (a stuck machine is theoretically possible). The author has provided three independent ways out, but **read "Three ways out" above first**. Use at your own risk.

## Star History

[![Star History Chart](https://api.star-history.com/svg?repos=LenoLeonLeon/todesk-privacy-guard&type=Date)](https://star-history.com/#LenoLeonLeon/todesk-privacy-guard&Date)

## License

[MIT](LICENSE) © 2026 LenoLeonLeon

---

[中文版 →](README.md)
