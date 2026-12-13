@echo off
chcp 65001 > nul
rem 初期設定が全部終わったあとに使う: 初期設定フォルダー (setup) 全体と、更新ツール・開発用ファイル・前の版のフォルダーを消す。
rem 消す予定を表示し、「y」で確定したときだけ消す。console フォルダー (CORE SPLIT) と PC ごとの設定は残す。
rem このバッチ自身も消えるため、管理者の PowerShell を別の窓で開いてすぐ終了する。
set "CS_FILE=%~dp0engine\remove-setup-files.ps1"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell.exe -Verb RunAs -WorkingDirectory $env:SystemRoot -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File \"' + $env:CS_FILE + '\" -Interactive')"
exit /b 0
