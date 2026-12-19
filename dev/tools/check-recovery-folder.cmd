@echo off
setlocal DisableDelayedExpansion
title Edge Box - Check recovery folder (read only)
cd /d "%SystemRoot%\System32" || exit /b 1
set "EDGEBOX_ENTRY=%SystemDrive%\double-os-boot\console\backup\console.ps1"
if not exist "%EDGEBOX_ENTRY%" (
    echo Install the current Edge Box package on this PC first.
    pause
    exit /b 1
)
echo Edge Box - Restore menu 2 only. No SSD writes, EdgeBox changes or LAN changes.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -Command "$ErrorActionPreference='Stop'; $q=[char]34; $a='-NoProfile -STA -ExecutionPolicy Bypass -File '+$q+$env:EDGEBOX_ENTRY+$q+' -CheckOnly'; $p=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $a -Verb RunAs -WorkingDirectory ([Environment]::SystemDirectory) -PassThru -Wait; exit $p.ExitCode"
if errorlevel 1 (
    echo Check failed or cancelled. Do not restore.
    pause
    exit /b 1
)
exit /b 0
