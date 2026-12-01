@echo off
setlocal EnableExtensions
REM ===========================================================================
REM  ToDesk Privacy Guard - one-click UNINSTALLER
REM
REM  Pure ASCII on purpose (cmd.exe reads .cmd in the OEM code page).
REM  Paths come from %~dp0 at run time, never hard-coded, so the package works
REM  from any folder including Chinese names and names containing spaces.
REM
REM  What this removes: the scheduled task ToDeskPrivacyGuard, the guard
REM  process, the black overlay, and it re-enables every input device the guard
REM  disabled. It does NOT touch registry settings and does NOT uninstall
REM  ToDesk itself.
REM
REM  Usage: double-click  (asks for administrator)
REM ===========================================================================

set "ROOT=%~dp0"
if "%ROOT:~-1%"=="\" set "ROOT=%ROOT:~0,-1%"
set "TOOLS=%ROOT%\tools"
REM ---- layout gate: TOOLS below is bound to %~dp0tools, so these .cmd files
REM  only work while they sit next to the tools\ folder (release zip layout).
REM  In a source checkout they live in install\, where %~dp0tools does not
REM  exist and %~dp0..\tools does: say that here, instead of reporting a bogus
REM  "PowerShell 7 (pwsh) was not found" further down.
REM  (%~dp0..\tools\run-guard.cmd is deliberately NOT accepted as an
REM   alternative root: this file never resolves through it.)
if exist "%~dp0tools\run-guard.cmd" goto :HaveTools
echo.
echo [!] This .cmd must sit next to the tools\ folder (as in the release zip).
echo     In the source repo, use:  pwsh tools\install.ps1 -Install
echo.
pause
exit /b 2

:HaveTools

net session >nul 2>&1
if not errorlevel 1 goto :Elevated

echo [uninstall] Requesting administrator privileges...
powershell -NoProfile -ExecutionPolicy Bypass -Command "try { Start-Process -FilePath '%~f0' -Verb RunAs } catch { exit 1 }"
if errorlevel 1 goto :NoAdmin
exit /b 0

:NoAdmin
echo.
echo [uninstall] Elevation was refused or failed.
echo [uninstall] Right-click this file and choose "Run as administrator".
echo.
pause
exit /b 1

:Elevated
echo [uninstall] package root : %ROOT%
call :ResolvePwsh
if not defined PWSH goto :NoPwsh
echo [uninstall] interpreter  : %PWSH%
echo [uninstall] stopping guard, restoring input devices, removing task ...
echo.
"%PWSH%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%TOOLS%\install.ps1" -Uninstall
set "RC=%ERRORLEVEL%"
echo.
if "%RC%"=="0" goto :Ok
echo [uninstall] FAILED with exit code %RC%. Read the messages above.
echo [uninstall] If input devices still look disabled, run:
echo             tools\inputlock.ps1 -Restore
echo.
pause
exit /b %RC%

:Ok
echo [uninstall] Done. The tool is no longer running or auto-starting.
echo.
pause
exit /b 0

:NoPwsh
echo.
echo [uninstall] Windows PowerShell 7 (pwsh) was not found on this computer.
echo [uninstall] Install it first, then run this file again:
echo.
echo     winget install --id Microsoft.PowerShell -e
echo.
echo [uninstall] If it was installed with this package, just delete this folder
echo [uninstall] and remove the scheduled task ToDeskPrivacyGuard by hand.
echo.
pause
exit /b 9

REM ---- interpreter resolution: run-guard.cmd is the single source of truth --
:ResolvePwsh
set "PWSH="
set "PS51="
if not exist "%TOOLS%\run-guard.cmd" goto :eof
for /f "delims=" %%P in ('call "%TOOLS%\run-guard.cmd" --print-exe 2^>nul') do call :TakeLine "%%P"
if defined PS51 set "PWSH="
goto :eof

:TakeLine
if /I "%~1"=="PS51_ONLY" goto :Mark51
if defined PWSH goto :eof
set "PWSH=%~1"
goto :eof

:Mark51
set "PS51=1"
goto :eof
