@echo off
chcp 65001 > nul
rem 画面が黒いまま操作できないときの復旧 (管理者にしない: デスクトップを通常の権限で起動し直すため)
call "%~dp0windows-host\fix-black-screen.cmd"
