@echo off
setlocal
set "EDGEBOX_CONSOLE=%~dp0console\backup\console.ps1"
if not exist "%EDGEBOX_CONSOLE%" (
    echo Edge Box backup console not found.
    pause
    exit /b 1
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; $script=$env:EDGEBOX_CONSOLE; $user=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()); if ($user.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { & $script } else { $params='-NoProfile -ExecutionPolicy Bypass -File '+[char]34+$script+[char]34; Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -Verb RunAs -ArgumentList $params }"
if errorlevel 1 pause
endlocal
