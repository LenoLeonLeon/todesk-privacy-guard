# Contributing

Thanks for helping improve the ToDesk privacy guard.

## Ground rules

1. **Never commit machine-specific state.** No `device-state.json`, `overlay.pid`,
   `todesk-privacy.pid`, logs, or screenshots from a real machine.
2. **Script encoding matters on this platform.** `.cmd` files must be pure ASCII
   (cmd.exe parses them as GBK); `.ps1` files must be UTF-8 with BOM for
   PowerShell 5.1. See `docs/limitations.md`.
3. **The guard must fail honestly.** If it cannot fully lock input it must
   `Restore → Hide → degraded`, never pretend to be protecting.
4. **Safety first.** Any change to `inputlock.ps1` or `overlay.ps1` needs a
   written recovery path (`-Restore` / `-Hide`) and a measured test.

## Development setup

```powershell
# state + status (no side effects)
pwsh tools/todesk-privacy.ps1 -Status
pwsh tools/check-clean.ps1

# simulated run, no real locking
pwsh tools/todesk-privacy.ps1 -Simulate -DryRun
```

## Pull request checklist

- [ ] `pwsh tools/check-clean.ps1` reports no residue
- [ ] `-Simulate -DryRun` timeline is correct (full lock only after ConfirmStreak)
- [ ] recovery paths (`-Restore`, `-Hide`, `-Stop`) still work
- [ ] no personal paths or secrets introduced
- [ ] docs updated for behaviour changes
