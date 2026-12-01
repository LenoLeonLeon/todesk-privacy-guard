@echo off
setlocal EnableExtensions
REM ===========================================================================
REM  ToDesk Privacy Guard - STATUS viewer
REM
REM  Pure ASCII on purpose (cmd.exe reads .cmd in the OEM code page).
REM  Paths come from %~dp0 at run time, never hard-coded, so this works from
REM  any folder including Chinese names and names containing spaces.
REM
REM  Prints the guard state. The verdict line is what matters:
REM    idle             = nobody is controlling this PC  (normal, expected)
REM    controlled       = a ToDesk session is controlling it (protection active)
REM    session_unknown  = session still present, no input right now
REM    local_control    = you are using the real keyboard/mouse
REM
REM  Usage: double-click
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

echo ============================================================
echo   ToDesk Privacy Guard - status
echo ============================================================
echo.

call :ResolvePwsh
if not defined PWSH goto :NoPwsh
echo [status] package root : %ROOT%
echo [status] interpreter  : %PWSH%
echo.
"%PWSH%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%TOOLS%\todesk-privacy.ps1" -Status
set "RC=%ERRORLEVEL%"
echo.
echo [status] exit code %RC%
echo.
pause
exit /b %RC%

:NoPwsh
echo [status] Windows PowerShell 7 (pwsh) was not found on this computer.
echo [status] This tool CANNOT run on Windows PowerShell 5.1.
echo [status] Install it first (any one of these), then run this file again:
echo.
echo     winget install --id Microsoft.PowerShell -e
echo.
echo [status] Details: see run-guard.log in the tools folder.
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
