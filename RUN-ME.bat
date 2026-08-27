@echo off
setlocal EnableExtensions
title PC Hardware Check

REM Double-clickable launcher. Handles the three things that stop a .ps1 from
REM running on someone else's machine: execution policy, Mark-of-the-Web, and
REM the console window vanishing before you can read the result.

cd /d "%~dp0"

REM --- elevate if we are not already admin ---------------------------------
net session >nul 2>&1
if %errorlevel% neq 0 (
    echo.
    echo  This check needs Administrator to read drive health and CPU temperature.
    echo  Approving the prompt gets you the drive's real age - the single most
    echo  useful number in the whole report.
    echo.
    echo  Press any key to request Administrator, or close this window to run
    echo  without it ^(most checks still work^).
    echo.
    pause >nul
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs" 2>nul
    if %errorlevel% equ 0 exit /b
    echo  Not elevated - continuing with reduced checks.
    echo.
)

cls
echo ============================================================
echo   USED PC HARDWARE CHECK
echo ============================================================
echo.
echo  Nothing is installed. Nothing is written to this PC's drives.
echo  The report is saved next to this file.
echo.

REM --- what is the seller claiming? ----------------------------------------
set "CLAIM="
echo  Type what the seller says this PC is, then press Enter.
echo  Example: Ryzen 5 5500 / RTX 5060 8GB / 16GB / 1TB SSD / 3 months old
echo.
set /p CLAIM=  Claim:
if not defined CLAIM set "CLAIM=(not supplied)"

REM --- ambient temp, without which no temperature can be judged -------------
set "AMBIENT="
echo.
echo  Roughly how warm is the room in Celsius? ^(just guess - 25 is typical^)
set /p AMBIENT=  Room temp C:
if not defined AMBIENT set "AMBIENT=25"

REM --- how long do we have? ------------------------------------------------
echo.
echo   [1] Quick    ~5 minutes   identity, drive age, basic speed
echo   [2] Full     ~15 minutes  adds VRAM test, CPU stress, thermals
echo.
set "MODE="
set /p MODE=  Choose 1 or 2 [1]:
if "%MODE%"=="2" (set "TIER=") else (set "TIER=-Quick")

echo.
echo  Running... do not use the PC while this runs.
echo.

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Collect-RigReport.ps1" ^
    -Claim "%CLAIM%" -AmbientC %AMBIENT% %TIER%

echo.
echo ============================================================
echo   DONE
echo ============================================================
echo.
echo  The report is the newest .json file in the "reports" folder
echo  next to this launcher. Send that file to Claude and ask
echo  whether the PC is what the seller claims.
echo.
echo  Opening the reports folder now.
echo.
if exist "%~dp0reports" start "" "%~dp0reports"
pause
