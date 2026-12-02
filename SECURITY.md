# Security Policy

## Reporting a vulnerability

Please **do not** open a public issue for security problems.

This project touches input hooks, display affinity and PnP device state, so a
security report here can matter. Report privately through GitHub's
[private vulnerability reporting](https://github.com/LenoLeonLeon/todesk-privacy-guard/security/advisories/new)
or open a draft security advisory on this repository. Include:

- affected version / commit
- Windows build and ToDesk version
- reproduction steps and observed vs expected behaviour
- whether the issue can be triggered remotely

We aim to acknowledge within 72 hours.

## Scope notes

- The guard runs in the physical user session; `Ctrl+Alt+Del` is intentionally
  not intercepted (OS-level safety valve).
- The overlay uses `WDA_EXCLUDEFROMCAPTURE`; anything that bypasses it is a
  finding worth reporting.
- Keyboard hook only swallows non-injected events by design — injected input is
  allowed through so remote control keeps working.

## Supported versions

| Version | Supported |
|---|---|
| 1.x | ✅ |
