@echo off
setlocal
set "HERE=%~dp0"
if "%HERE:~-1%"=="\" set "HERE=%HERE:~0,-1%"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0RDS_Grace_Reset.ps1" -Action Reset -DataDirectory "%HERE%"
set "RC=%ERRORLEVEL%"
if /I not "%1"=="auto" pause
exit /b %RC%
