@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0RDS_Grace_Reset.ps1" -Action Reset -DataDirectory "%~dp0"
set "RC=%ERRORLEVEL%"
if /I not "%1"=="auto" pause
exit /b %RC%
