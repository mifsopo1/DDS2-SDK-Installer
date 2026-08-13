@echo off
setlocal enabledelayedexpansion

REM ============================================================================
REM  DDS2 Cooked Editor SDK - installer launcher
REM
REM  Double-click this. It calls Install-DDS2SDK.ps1 with -ExecutionPolicy Bypass
REM  for this one process only, which leaves the machine's execution policy alone.
REM
REM  Any argument you pass here is forwarded to the script, e.g.
REM      Setup-DDS2SDK.bat -SkipBuild
REM      Setup-DDS2SDK.bat -UpdateOnly
REM      Setup-DDS2SDK.bat -CheckOnly
REM ============================================================================

set "SCRIPT_DIR=%~dp0"
set "PS_SCRIPT=%SCRIPT_DIR%Install-DDS2SDK.ps1"
set "GUI_SCRIPT=%SCRIPT_DIR%gui\Show-InstallerGui.ps1"

REM Windowed installer by default. Pass -Console as the first argument for the
REM text version, which is what you want over Remote Desktop or in a script.
if /I "%~1"=="-Console" goto :console
if not exist "%GUI_SCRIPT%" goto :console

REM The GUI hides this console itself once it starts. Deliberately NOT
REM "-WindowStyle Hidden": that flag beside -ExecutionPolicy Bypass is the
REM classic malware launcher signature, and it got v1.2.0 auto-quarantined on
REM upload to Nexus. Same result on screen, without reading like a dropper.
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%GUI_SCRIPT%"
exit /b 0

:console
REM Rebuild the argument list without -Console.
REM
REM `shift` does NOT affect %*, which keeps expanding to the original arguments - so
REM the obvious `shift` + `%*` passes -Console straight through to PowerShell, which
REM rejects it with "A parameter cannot be found that matches parameter name 'Console'".
REM The only reliable way is to collect the remaining arguments one at a time.
set "PS_ARGS="
if /I "%~1"=="-Console" shift

:collect_args
if "%~1"=="" goto :args_done
set "PS_ARGS=%PS_ARGS% %1"
shift
goto :collect_args
:args_done

if not exist "%PS_SCRIPT%" (
    echo.
    echo   ERROR: Install-DDS2SDK.ps1 was not found next to this file.
    echo   Expected: %PS_SCRIPT%
    echo.
    echo   The installer folder is incomplete. Re-extract it from the SDK archive.
    echo.
    pause
    exit /b 2
)

REM Windows PowerShell 5.1 ships with Windows and is what the script targets.
REM pwsh (7+) also works, so prefer it when present - it renders the console
REM output better - but never require it.
set "PS_EXE=powershell.exe"
where pwsh.exe >nul 2>&1 && set "PS_EXE=pwsh.exe"

echo.
echo   Launching the DDS2 SDK installer...
echo.

"%PS_EXE%" -NoProfile -ExecutionPolicy Bypass -File "%PS_SCRIPT%"%PS_ARGS%
set "EXITCODE=%ERRORLEVEL%"

echo.
if "%EXITCODE%"=="0" (
    echo   Installer finished successfully.
) else (
    echo   Installer exited with code %EXITCODE%. Scroll up for the failures,
    echo   or open the log in: %SCRIPT_DIR%logs
)
echo.
pause
exit /b %EXITCODE%
