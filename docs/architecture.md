# Architecture & State Machine

This document is for whoever is going to change this project. It explains what each
component owns, how detection becomes true, how state flows, and what "verified"
means here.

---

## 1. Components

```
                    ┌──────────────────────────────────────────┐
                    │  run-guard.cmd  (scheduled-task action)  │
                    │  five-level interpreter resolution       │
                    └───────────────────┬──────────────────────┘
                                        │ start
                    ┌───────────────────▼──────────────────────┐
                    │  todesk-privacy.ps1  (state-machine guard)│
                    │  every -PollMs(1500):                    │
                    │   1. ask detector for a verdict          │
                    │   2. maintain a 10s sliding window       │
                    │   3. act: veil / lock / restore / backoff│
                    └───┬───────────────┬──────────────────┬───┘
                        │ in-process    │ child            │ child
              ┌─────────▼──────┐  ┌─────▼──────────┐  ┌────▼──────────┐
              │sessiondetect   │  │overlay.ps1     │  │inputlock.ps1  │
              │gates A/B/C     │  │full-screen veil│  │hook + PnP off │
              └────────────────┘  └────────────────┘  └────┬──────────┘
                                                            │ ledger
                                              ┌─────────────▼──────────┐
                                              │ device-state.json      │
                                              └────────────────────────┘
```

The generated desktop shortcut calls `run-guard.cmd --print-exe` instead of writing its
own pwsh path (Store PowerShell updates change the directory name; a hard-coded path
would break).

---

## 2. Detection: three gates (`sessiondetect.ps1`)

A verdict has exactly four values: `idle` / `session_unknown` / `controlled` / `local_control`.
`controlled` requires **all three** gates below — none alone is enough.

### Gate A · Veto precondition: ToDesk must be running

```
no ToDesk process → idle immediately, gates B and C are not evaluated
```

This is how "only applies to ToDesk" is implemented, and the first filter against
false positives. It is a veto, not a conclusion: passing A only means "eligible to
continue judging".

### Gate B · Strong session shape: b1 / b2 / b3 corroborate each other

| Signal | What it checks | Why it is needed |
|---|---|---|
| `b1` | ToDesk **session window** exists (class/title features) | Main window always resident ≠ someone connected; the session window is "this connection" |
| `b2` | **Session process shape** (name + launch args / parent-child) | `ToDesk.exe` alone cannot distinguish "idle" from "being controlled" |
| `b3` | **Connection endpoint / listening port** matches | A session must have a peer to be remote |

The three signals corroborate by design: b1 alone is fooled by a window left open;
b3 alone is disturbed by unrelated local network activity.

### Gate C · Real input evidence: a non-physical input event must be observed

Windows, process and connection are not enough — the **Raw Input layer** must show an
event that is **not from a physical device**. That is the direct evidence of "someone
is actually operating", and what separates "connected but idle" (`session_unknown`)
from "being controlled" (`controlled`).

> `local_control` is the dual condition: a **physical** input event was seen. The guard
> treats it as "a human is at the desk" and immediately releases the lock (safety exit 1
> in §5).

For troubleshooting use `-Explain`: it prints each gate's predicate, current value and
what is missing, and writes no files.

---

## 3. State machine (`todesk-privacy.ps1`)

```
                  ┌────────────────────────────────────────┐
                  │                                        │
        ┌─────────▼─────────┐   streak >= VeilAtStreak(2)
        │       idle        ├──────────────────────────────┐
        │   (do nothing)    │                              │
        └─────────▲─────────┘                    ┌─────────▼─────────┐
                  │                              │ locked stage=veil │
                  │ session gone / local input    │ veil only, no lock│
                  │ / -Stop                     └─────────┬─────────┘
                  │                                        │ streak >= ConfirmStreak(3)
                  │                              ┌─────────▼─────────┐
                  │                              │ locked stage=full │
                  │                              │ veil + input lock │
                  │                              └─────────┬─────────┘
                  │                                        │ incomplete lock /
                  │                                        │ undecidable / rc error
                  │                              ┌─────────▼─────────┐
                  └──────────────────────────────┤     degraded      │
                     Restore → Hide → backoff 60s│ all-or-nothing rollback
                                                 └───────────────────┘
```

- **`idle`**: verdict is not `controlled` and outside the hysteresis window. Nothing is done.
- **`locked` (stage=`veil`)**: second confirmation passed, veil only. **Not a single
  device is disabled** — the cheapest intermediate state against false positives.
- **`locked` (stage=`full`)**: third confirmation passed; `inputlock -Apply` locks
  keyboard/mouse, overlay comes up, watchdog is started.
- **`degraded`**: lock incomplete (locked < expected − `-AllowPartialLock`), or the
  verdict is untrustworthy (detector failures above threshold), or `inputlock` returned
  an error code. Order is fixed: **`Restore → Hide → degraded`**, then back off
  `-DegradedBackoffSec`(60). During backoff, `controlled` verdicts do not trigger new
  lock attempts — avoiding a retry storm every round and avoiding "half-locked".

### Sliding window, not "N consecutive rounds"

`-ConfirmWindowSec`(10) is a **time window**: how many `controlled` rounds appeared in
the last 10 seconds — not "how many consecutive rounds".

The reason is practical: human typing is bursty (type 1 s, pause 2 s). At 1.5 s polling,
"strictly consecutive" almost never accumulates a streak, so protection never engages.
Window counting correctly accumulates "intermittent but sustained remote operation" and
lets an isolated false positive decay to zero when it leaves the window.

Each `controlled` round records a timestamp; out-of-window records are dropped.
**Non-`controlled` rounds do not reset the counter** — the window just expires naturally.

---

## 4. Two-stage hysteresis (anti-flicker)

The screen does not come back immediately after the session ends, otherwise every remote
pause would flash black and back.

| Stage | Trigger | Behaviour | Default |
|---|---|---|---|
| **Stage 1 · `session_unknown`** | Session shape still present, no input right now (remote is reading) | Keep the lock **untouched**: no unlock, no veil removal, no `Restore` | `-HoldLockSec 20` |
| **Stage 2 · `idle`** | Session window/process gone (session really ended) | Keep a few seconds to absorb jitter, then `Restore → Hide` | `-HoldIdleSec 3` |

The two stages separate "remote reading a document for 30 s" from "remote truly
disconnected". The former is untouched for 20 s, the latter restores within 3 s.
Measured: disconnect to full recovery **3.9 s**.

---

## 5. Safety exits (highest priority first)

1. **Local physical input** → verdict flips to `local_control` → immediate `Restore → Hide`.
   The highest-priority exit: **no confirmation, no streak**.
2. **`Ctrl+Alt+Del`** → handled by Windows itself, no user-mode hook involved. Neither
   the veil nor the keyboard lock can touch it. The user can end `pwsh` from the security screen.
3. **`emergency-unlock.ps1`** → status → `inputlock -Query` → list processes →
   `inputlock -Restore` → `overlay -Hide` → `todesk-privacy -Stop` → re-check Error devices.
4. **Hard kill** → watchdog + Job object (below).

### Watchdog and Job object

- `inputlock -Apply` records the owner PID; `watchdog.ps1 -OwnerPid` watches it. If the
  owner disappears while the ledger still has entries → automatic `Restore` (the ledger
  uses **generation protection** so an old-generation watchdog cannot clear a new ledger).
- The overlay process is placed in a Job object; when the owner is terminated at kernel
  level the Job closes → the overlay is reclaimed, never leaving an orphan black screen.

Measured: **hard-killing the guard → 2.58 s** device recovery, veil reclaimed, ledger cleared.

### All or nothing

Default `-AllowPartialLock 0`: the number of successfully locked devices must equal the
expected count, otherwise `degraded`. The expected count is learned on first run and
**pinned** in `todesk-privacy.expected.json`; every round compares the live ledger against
it — so shrinking the ledger (5 entries) is not mistaken for "fully locked". To tolerate
a device that cannot be disabled, set `-AllowPartialLock 1`; `status.json` then reports
`partialLock=true` and lists `missing[]`.

---

## 6. What "verified" means here

Every conclusion needs a reproducible control. "Looks right" is not accepted.

| Claim | Method | Result |
|---|---|---|
| Veil invisible to screen capture | Same frame captured twice: normal `-Show` (should see desktop) vs `-Show -NoExclude` (should see black). Compare mean GDI brightness | 72.5 (desktop) vs 1.66 (black), 43× |
| Remote keys not swallowed | Hook counter delta during one remote typing interval while locked | `passed 2→26`, `swallowed=0` |
| No flicker | Continuous capture during lock, count non-black frames | 775 frames, 0 black |
| Timely recovery | Last `controlled` → `-Query` reports unlocked | 3.9 s |
| Recovery after guard killed | Hard-kill guard PID, time to device recovery + veil reclaim | 2.58 s |
| No false positives | 130 idle samples + `-SelfTest` offline vectors | 0 false positives, 7/7 |

Capture control (diagnostics only, not for daily use):

```powershell
pwsh tools\overlay.ps1 -Show -NoExclude   # negative control: veil is capturable
pwsh tools\overlay.ps1 -Hide              # cleanup, confirm overlay.pid is gone
```

> The screenshot in the README was taken with `-NoExclude`: **the veil only appears in a
> capture when capture exclusion is disabled**. At runtime it is not capturable — which is
> exactly why it can hide under ToDesk.

---

## 7. Files and runtime artifacts

| File | Location | In VCS | Notes |
|---|---|---|---|
| `device-state.json` | `tools\` | ❌ | Disable ledger. **Do not delete manually** — may leave disabled devices with nobody responsible for restoring |
| `todesk-privacy.expected.json` | `tools\` | ❌ | Pinned expected device count, **learned per machine** |
| `session-baseline.json` | `tools\` | ❌ | Detector's learned session baseline |
| `overlay.pid` | `tools\` | ❌ | Overlay PID; must disappear after `-Hide` |
| `todesk-privacy.pid` | `tools\` | ❌ | Guard PID |
| `*.log` | `tools\` | ❌ | `todesk-privacy.log` / `overlay.log` / `sessiondetect.log` / `run-guard.log` |
| `status.json` | `%LOCALAPPDATA%\ToDeskPrivacy\` | — (system location) | User-visible status, records reason when `degraded` |
| Scheduled task | `ToDeskPrivacyGuard` | — (system object) | Logon trigger, highest privileges |

Always diagnose with `check-clean.ps1`: it checks residual processes, state files,
device Error count, scheduled task and hook processes — the last command before you leave.
