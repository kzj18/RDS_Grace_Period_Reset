@echo off
setlocal
set "HERE=%~dp0"
if "%HERE:~-1%"=="\" set "HERE=%HERE:~0,-1%"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0RDS_Grace_Reset.ps1" -Action Reset -DataDirectory "%HERE%"
set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" (
  if /I not "%1"=="auto" pause
  exit /b %RC%
)
if /I "%1"=="auto" (
  shutdown.exe /r /t 10 /c "RDS grace reset complete; restarting"
  exit /b 0
)
choice /C YN /M "Restart the server now"
if errorlevel 2 exit /b 0
shutdown.exe /r /t 5 /c "RDS grace reset complete; restarting"
exit /b 0
