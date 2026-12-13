@echo off
chcp 65001 > nul
cd /d "%~dp0"
rem 全体診断: 何も変更せず、足りないもの・まだクリックしていない手順・次にクリックするファイルを表示する。
rem 結果は setup\logs\日時-check-*\ に残す。正確に確認するため管理者で開き直す (UAC で「はい」)。
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0engine\setup-all.ps1" -Check %*
set "setupExit=%errorlevel%"
exit /b %setupExit%
