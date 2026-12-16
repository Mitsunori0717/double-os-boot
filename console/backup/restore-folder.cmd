@echo off
setlocal DisableDelayedExpansion
set "EDGEBOX_FOLDER=%~dp0."
set "EDGEBOX_CONSOLE=%SystemDrive%\double-os-boot\console\backup\console.ps1"
if not exist "%EDGEBOX_CONSOLE%" (
    echo Install or update double-os-boot first.
    echo https://github.com/Mitsunori0717/double-os-boot
    if exist "%~dp0System\setup\04-edgebox-vm.cmd" echo See the bundled System folder for initial setup.
    echo For a custom install, open BACKUP - R - 2 and choose this folder.
    pause
    exit /b 1
)
cd /d "%SystemRoot%\System32" || exit /b 1
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; $q=[char]34; $path=[IO.Path]::GetFullPath($env:EDGEBOX_FOLDER).TrimEnd([char]92); if ($path.Length -lt 3) { throw 'Choose a recovery subfolder.' } $user=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()); if ($user.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { & $env:EDGEBOX_CONSOLE -RecoveryFolder $path } else { $a='-NoProfile -STA -ExecutionPolicy Bypass -File '+$q+$env:EDGEBOX_CONSOLE+$q+' -RecoveryFolder '+$q+$path+$q; Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -Verb RunAs -ArgumentList $a -WorkingDirectory ([Environment]::SystemDirectory) }"
if errorlevel 1 pause
endlocal
