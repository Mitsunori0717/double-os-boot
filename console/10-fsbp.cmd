@echo off
setlocal
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0windows-host\fsbp.ps1"
if errorlevel 1 pause
