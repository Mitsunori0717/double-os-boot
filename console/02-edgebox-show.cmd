@echo off
chcp 65001 > nul
rem Edge Box の画面を表示する (Ctrl+Alt+E と同じ)
rem 管理者タスク (EdgeBox-Console) が登録済みなら UAC なしで開き、無ければ管理者として直接開く。
schtasks /run /tn "EdgeBox-Console" > nul 2>&1
if not errorlevel 1 exit /b 0
set "CS_FILE=%~dp0windows-host\10-restart-edgebox.ps1"
set "CS_ARGS=-ShowOnly"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell.exe -Verb RunAs -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File \"' + $env:CS_FILE + '\" ' + $env:CS_ARGS)"
