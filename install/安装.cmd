@echo off
setlocal EnableExtensions
REM ===========================================================================
REM  ToDesk Privacy Guard - one-click INSTALLER
REM
REM  This file is pure ASCII on purpose. cmd.exe parses a .cmd in the OEM code
REM  page, so any non-ASCII byte written here would turn into a garbage command.
REM  Every path is derived from %~dp0 at run time and nothing is hard-coded,
REM  so the package works from any folder - including Chinese names and names
REM  containing spaces.
REM
REM  Usage:
REM    double-click           install (asks for administrator, registers task)
REM    ToDesk-Privacy-v1.0.0> install.cmd --whatif     preview, changes nothing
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

if /I "%~1"=="--whatif" goto :WhatIf
if /I "%~1"=="-whatif" goto :WhatIf
if /I "%~1"=="/whatif" goto :WhatIf

REM ---- administrator is required: the task runs with RunLevel=Highest -------
net session >nul 2>&1
if not errorlevel 1 goto :Elevated

echo [install] Requesting administrator privileges...
powershell -NoProfile -ExecutionPolicy Bypass -Command "try { Start-Process -FilePath '%~f0' -Verb RunAs } catch { exit 1 }"
if errorlevel 1 goto :NoAdmin
exit /b 0

:NoAdmin
echo.
echo [install] Elevation was refused or failed.
echo [install] Right-click this file and choose "Run as administrator".
echo.
pause
exit /b 1

:Elevated
echo [install] package root : %ROOT%
call :ResolvePwsh
if not defined PWSH goto :NoPwsh
echo [install] interpreter  : %PWSH%
echo [install] registering scheduled task ToDeskPrivacyGuard ...
echo.
"%PWSH%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%TOOLS%\install.ps1" -Install
set "RC=%ERRORLEVEL%"
echo.
if "%RC%"=="0" goto :Ok
echo [install] FAILED with exit code %RC%. Read the messages above.
echo.
pause
exit /b %RC%

:Ok
echo [install] Done. Background guard is active from now on (starts at logon).
echo [install] Double-click the status file any time to check it.
echo.
pause
exit /b 0

:WhatIf
echo [install] preview mode - nothing will be created or changed
echo [install] package root : %ROOT%
call :ResolvePwsh
if not defined PWSH goto :NoPwsh
echo [install] interpreter  : %PWSH%
echo.
"%PWSH%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%TOOLS%\install.ps1" -WhatIf
set "RC=%ERRORLEVEL%"
echo.
echo [install] preview finished with exit code %RC%
echo.
pause
exit /b %RC%

:NoPwsh
echo.
echo [install] Windows PowerShell 7 (pwsh) was not found on this computer.
echo [install] This tool CANNOT run on Windows PowerShell 5.1.
echo [install] Install it first (any one of these), then run this file again:
echo.
echo     winget install --id Microsoft.PowerShell -e
echo.
echo [install] Details: see run-guard.log in the tools folder.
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
