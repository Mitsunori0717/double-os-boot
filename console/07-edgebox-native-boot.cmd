@echo off
chcp 65001 > nul
rem 次の 1 回だけ Edge Box を単独で起動する (その次は Windows に戻る)
rem 管理者タスク (EdgeBox-Native-Boot) が登録済みなら UAC なしで開き、無ければ管理者として直接開く。
schtasks /run /tn "EdgeBox-Native-Boot" > nul 2>&1
if not errorlevel 1 exit /b 0
set "CS_FILE=%~dp0windows-host\04-reboot-to-field-native.ps1"
set "CS_ARGS="
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell.exe -Verb RunAs -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File \"' + $env:CS_FILE + '\" ' + $env:CS_ARGS)"
