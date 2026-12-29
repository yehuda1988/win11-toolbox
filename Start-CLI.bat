@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0"
echo Building the HTML report, this takes a few seconds...
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0Win11Toolbox.ps1" -Cli
echo.
pause
