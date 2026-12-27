@echo off
setlocal
set "INTERVAL=%~1"
if "%INTERVAL%"=="" set "INTERVAL=60"
set "AT=%~2"
if "%AT%"=="" set "AT=02:00"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0RDS_Grace_Reset.ps1" -Action InstallTask -IntervalDays %INTERVAL% -StartTime %AT% -DataDirectory "%~dp0"
set "RC=%ERRORLEVEL%"
pause
exit /b %RC%
