@echo off
setlocal
set "SCRIPT=%~dp0Patch-FH2-Yo.ps1"

if not exist "%SCRIPT%" (
  echo Не найден Patch-FH2-Yo.ps1 рядом с этим BAT-файлом.
  pause
  exit /b 1
)

if "%~1"=="" (
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
) else (
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" "%~1"
)

echo.
pause
