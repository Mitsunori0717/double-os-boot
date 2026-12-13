@echo off
chcp 65001 > nul
rem Edge Box を正常終了してから Windows を終了・再起動する
rem 管理者タスク (EdgeBox-Shutdown-All) が登録済みなら UAC なしで開き、無ければ管理者として直接開く。
schtasks /run /tn "EdgeBox-Shutdown-All" > nul 2>&1
if not errorlevel 1 exit /b 0
set "CS_FILE=%~dp0windows-host\05-shutdown-all.ps1"
set "CS_ARGS="
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell.exe -Verb RunAs -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File \"' + $env:CS_FILE + '\" ' + $env:CS_ARGS)"
