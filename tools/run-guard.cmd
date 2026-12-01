@echo off
setlocal EnableExtensions EnableDelayedExpansion
REM ===========================================================================
REM  ToDeskPrivacyGuard launcher  ->  run-guard.cmd
REM
REM  Why this file exists: the Scheduled Task action runs
REM      cmd.exe /c "<tools>\run-guard.cmd"
REM  instead of a versioned interpreter path, so a Microsoft Store PowerShell
REM  update (which renames Microsoft.PowerShell_<version>_x64__<hash>) can no
REM  longer silently break autostart.
REM
REM  Interpreter search order (first hit wins):
REM    L1   where pwsh                          (first hit on PATH)
REM    L2   %ProgramFiles%\PowerShell\7\pwsh.exe
REM    L3a  %LOCALAPPDATA%\Microsoft\WindowsApps\pwsh.exe
REM    L3b  %ProgramFiles%\WindowsApps\Microsoft.PowerShell_*_x64__*\pwsh.exe
REM         (newest version segment wins: 7.10.0.0 beats 7.9.0.0)
REM    L4   %SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe
REM
REM  Every run appends the chosen interpreter AND the reason it won to
REM  run-guard.log next to this file (ASCII only, timestamped) so a broken
REM  autostart can be diagnosed after the fact.
REM
REM  Usage:
REM    run-guard.cmd               start the guard (todesk-privacy.ps1 -Start)
REM    run-guard.cmd --dryrun      print the resolution, start NOTHING
REM    run-guard.cmd --print-exe   print the interpreter path, then a second
REM                                line PS51_ONLY when only 5.1 was found
REM
REM  L4 is DEGRADED, it never works: todesk-privacy.ps1 starts with
REM  "#Requires -Version 7.0", so Windows PowerShell 5.1 can never run the
REM  guard. When L4 is the only hit this launcher deliberately starts NOTHING:
REM    - run-guard.log gets "RESULT: PS51_ONLY" plus the reason line
REM    - one FATAL line goes to stderr (visible when run by hand)
REM    - exit code 9, the same failure class as "no interpreter at all",
REM      while the log and the wording keep the two apart
REM    - --dryrun exits 9 as well; --print-exe still prints the 5.1 path
REM      followed by the PS51_ONLY marker so install.ps1 can refuse before it
REM      registers a task that could never run
REM
REM  Test-only overrides (default = production path; used to verify the chain):
REM    RG_PF7, RG_WINAPPS_LOCAL, RG_STORE_ROOT, RG_PS51, RG_SKIP_L1
REM    RG_SKIP_L1=1 skips L1. Needed because a Microsoft Store pwsh prepends its
REM    own WindowsApps alias directory to PATH when it starts, so a PATH-only
REM    simulation cannot remove L1 while the caller is that same pwsh.
REM
REM  Keep this file pure ASCII: cmd.exe reads it in the OEM code page while the
REM  tools directory contains non-ASCII characters. Own location is taken at
REM  run time from %~dp0 and never hard-coded.
REM ===========================================================================

REM ---- own directory (trailing backslash stripped) --------------------------
set "TOOLS=%~dp0"
if "%TOOLS:~-1%"=="\" set "TOOLS=%TOOLS:~0,-1%"
set "GUARD=%TOOLS%\todesk-privacy.ps1"
set "LOG=%TOOLS%\run-guard.log"

REM ---- mode ----------------------------------------------------------------
set "MODE=start"
if /I "%~1"=="--dryrun"    set "MODE=dryrun"
if /I "%~1"=="-whatif"     set "MODE=dryrun"
if /I "%~1"=="/dryrun"     set "MODE=dryrun"
if /I "%~1"=="--print-exe" set "MODE=print"
if /I "%~1"=="--printexe"  set "MODE=print"
if not "%~2"==""           set "MODE=badmode"

REM ---- timestamp, ASCII only (%DATE% is localized, e.g. "<weekday> 2026/11/29") ----
REM Keep whichever token looks like a numeric date; never echo the weekday.
set "DTS="
set "TMS="
for /f "tokens=1,2,3 delims= " %%A in ("%DATE%") do call :PickDate "%%A" "%%B" "%%C"
for /f "tokens=1 delims=. " %%T in ("%TIME%") do if not defined TMS set "TMS=%%T"
set "STAMP=%DTS% %TMS%"

set "PS="
set "DEGRADED="
if "%MODE%"=="badmode" goto :BadMode
call :Log "begin mode=%MODE%"

REM ====================  L1: pwsh anywhere on PATH  ==========================
if /I "%RG_SKIP_L1%"=="1" call :Log "L1 skip (RG_SKIP_L1=1)"
if /I "%RG_SKIP_L1%"=="1" goto :L1done
for /f "delims=" %%P in ('where pwsh 2^>nul') do if not defined PS if exist "%%P" set "PS=%%P"
if defined PS call :Log "L1 HIT  where pwsh gave %PS%"
if defined PS goto :Resolved
call :Log "L1 miss where pwsh found no pwsh.exe on PATH"
:L1done

REM ====================  L2: fixed PowerShell 7 install  =====================
if not defined RG_PF7 set "RG_PF7=%ProgramFiles%\PowerShell\7\pwsh.exe"
if exist "%RG_PF7%" (
    set "PS=%RG_PF7%"
    call :Log "L2 HIT  %RG_PF7%"
    goto :Resolved
)
call :Log "L2 miss %RG_PF7% not found"

REM ====================  L3a: per-user WindowsApps alias  ====================
if not defined RG_WINAPPS_LOCAL set "RG_WINAPPS_LOCAL=%LOCALAPPDATA%\Microsoft\WindowsApps\pwsh.exe"
if exist "%RG_WINAPPS_LOCAL%" (
    set "PS=%RG_WINAPPS_LOCAL%"
    call :Log "L3a HIT  %RG_WINAPPS_LOCAL%"
    goto :Resolved
)
call :Log "L3a miss %RG_WINAPPS_LOCAL% not found"

REM ====================  L3b: Store package directories  =====================
if not defined RG_STORE_ROOT set "RG_STORE_ROOT=%ProgramFiles%\WindowsApps"
set "NEWDIR="
set "NEWKEY="
for /d %%D in ("%RG_STORE_ROOT%\Microsoft.PowerShell_*_x64__*") do call :OfferDir "%%~nxD" "%%~fD"
if defined NEWDIR (
    set "PS=%NEWDIR%\pwsh.exe"
    call :Log "L3b HIT  %NEWDIR%\pwsh.exe , newest package dir, key=%NEWKEY%"
    goto :Resolved
)
call :Log "L3b miss no pwsh.exe under %RG_STORE_ROOT%\Microsoft.PowerShell_*_x64__*"

REM ====================  L4: Windows PowerShell 5.1  =========================
if not defined RG_PS51 set "RG_PS51=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%RG_PS51%" (
    set "PS=%RG_PS51%"
    set "DEGRADED=PS51_ONLY"
    call :Log "L4 HIT  %RG_PS51% , last resort Windows PowerShell 5.1 , DEGRADED"
    goto :Resolved
)
call :Log "L4 miss %RG_PS51% not found"
goto :NoInterpreter

:NoInterpreter
call :Log "RESULT: NONE - every level from L1 to L4 failed"
echo [run-guard] FATAL: no PowerShell interpreter found.
echo [run-guard] Tried: PATH, Program Files\PowerShell\7, WindowsApps, System32\WindowsPowerShell\v1.0
echo [run-guard] See run-guard.log next to this launcher. Guard NOT started.
exit /b 9

:Resolved
if defined DEGRADED (
    call :Log "RESULT: PS51_ONLY"
    call :Log "reason: guard requires PowerShell 7; 5.1 cannot run it"
) else (
    call :Log "RESULT: %PS%"
)
if "%MODE%"=="print" (
    echo %PS%
    if defined DEGRADED echo PS51_ONLY
    exit /b 0
)
if "%MODE%"=="dryrun" (
    echo [run-guard] mode       : dryrun - guard NOT started
    echo [run-guard] launcher   : %TOOLS%\run-guard.cmd
    echo [run-guard] guard      : %GUARD%
    echo [run-guard] interpreter: %PS%
    if defined DEGRADED echo [run-guard] degraded   : PS51_ONLY - guard requires PowerShell 7, 5.1 cannot run it
    if not defined DEGRADED echo [run-guard] degraded   : no - PowerShell 7 resolved
    echo [run-guard] reason     : see run-guard.log
    if defined DEGRADED goto :DryDegraded
    exit /b 0
)
goto :Start

:DryDegraded
exit /b 9

:Start
if defined DEGRADED goto :Ps51Only
if not exist "%GUARD%" (
    call :Log "FATAL guard script not found: %GUARD%"
    echo [run-guard] FATAL: todesk-privacy.ps1 not found next to this launcher.
    exit /b 3
)
call :Log "exec %PS% -File todesk-privacy.ps1 -Start"
"%PS%" -NoProfile -NoLogo -ExecutionPolicy Bypass -WindowStyle Hidden -File "%GUARD%" -Start
set "RC=%ERRORLEVEL%"
call :Log "end guard exit code %RC%"
exit /b %RC%

:Ps51Only
call :Log "REFUSED: PS51_ONLY - guard requires PowerShell 7; 5.1 cannot run it; guard NOT started"
echo [run-guard] FATAL: only Windows PowerShell 5.1 was found; the guard requires PowerShell 7 pwsh and was NOT started. 1>&2
exit /b 9

:BadMode
call :Log "bad argument mode=badmode arg=%~1"
echo [run-guard] ERROR: unsupported argument "%~1".
echo [run-guard] usage: run-guard.cmd [--dryrun ^| --print-exe]
exit /b 2

REM ====================  helpers  ============================================

:PickDate
REM the first argument that looks like a numeric date wins
set "DTS="
call :MaybeDate "%~1"
if defined DTS goto :eof
call :MaybeDate "%~2"
if defined DTS goto :eof
call :MaybeDate "%~3"
goto :eof

:MaybeDate
echo %~1| findstr /r /c:"[0-9][0-9]*[/.-][0-9]" >nul 2>nul && set "DTS=%~1"
goto :eof

:Log
REM Append one timestamped ASCII line to run-guard.log.
if not exist "%LOG%" >>"%LOG%" echo REM run-guard.log - interpreter resolution trace, appended on every start.
>>"%LOG%" echo [%STAMP%] %~1
goto :eof

:OfferDir
REM L3b candidate: keep the highest version segment that really has pwsh.exe.
if not exist "%~2\pwsh.exe" goto :eof
call :VerKey "%~1"
if not defined NEWKEY goto :OfferTake
if "%VKEY%" GTR "%NEWKEY%" goto :OfferTake
goto :eof
:OfferTake
set "NEWDIR=%~2"
set "NEWKEY=%VKEY%"
goto :eof

:VerKey
REM "Microsoft.PowerShell_7.7.0.0_x64__8wekyb3d8bbwe" -> VKEY=000007000007000000000000
for /f "tokens=2 delims=_" %%V in ("%~1") do call :VerParts "%%V"
goto :eof

:VerParts
for /f "tokens=1,2,3,4 delims=." %%A in ("%~1") do call :VerPad "%%A" "%%B" "%%C" "%%D"
goto :eof

:VerPad
REM zero-pad every segment to 6 digits so plain string compare == version order
set "PA=000000%~1"
set "PB=000000%~2"
set "PC=000000%~3"
set "PD=000000%~4"
set "VKEY=%PA:~-6%%PB:~-6%%PC:~-6%%PD:~-6%"
goto :eof
