@echo off
setlocal DisableDelayedExpansion
title Edge Box - CPU check
cd /d "%SystemRoot%\System32" || exit /b 1
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0twinbe_check.ps1" -Monitor
set "result=%errorlevel%"
if not "%result%"=="0" pause
exit /b %result%
