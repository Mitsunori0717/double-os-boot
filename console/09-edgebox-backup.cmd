@echo off
setlocal DisableDelayedExpansion
set "EDGEBOX_CONSOLE=%~dp0backup\console.ps1"
if not exist "%EDGEBOX_CONSOLE%" (
    echo Install or update double-os-boot first.
    pause
    exit /b 1
)
cd /d "%SystemRoot%\System32" || exit /b 1
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; $q=[char]34; $user=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()); if ($user.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { & $env:EDGEBOX_CONSOLE } else { $a='-NoProfile -STA -ExecutionPolicy Bypass -File '+$q+$env:EDGEBOX_CONSOLE+$q; Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -Verb RunAs -ArgumentList $a -WorkingDirectory ([Environment]::SystemDirectory) }"
if errorlevel 1 pause
endlocal
