@echo off
setlocal DisableDelayedExpansion
title Edge Box - Step 04 LAN repair
cd /d "%SystemRoot%\System32" || exit /b 1
set "PSModulePath=%SystemRoot%\System32\WindowsPowerShell\v1.0\Modules"
echo Edge Box - fix the Step 04 network argument in C:\double-os-boot.
echo No EdgeBox, network adapter, SSD or settings will be changed.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -Command ^
  "$ErrorActionPreference='Stop';" ^
  "$dir='C:\double-os-boot\setup';" ^
  "$file=$dir+'\engine\setup-engine.psm1'; $lock=$dir+'\setup.lock';" ^
  "$backup=$file+'.before-04-lan.bak'; $tmp=$file+'.'+[guid]::NewGuid().ToString('N')+'.tmp';" ^
  "function CheckPath($f){while($f){if([IO.File]::GetAttributes($f) -band [IO.FileAttributes]::ReparsePoint){throw 'Unexpected link. No repair.'};$f=[IO.Path]::GetDirectoryName($f)}};" ^
  "function Digest($b){[BitConverter]::ToString($sha.ComputeHash($b)).Replace('-','').ToLowerInvariant()};" ^
  "CheckPath $file; if([IO.File]::Exists($lock)){CheckPath $lock};" ^
  "$guard=[IO.File]::Open($lock,'OpenOrCreate','ReadWrite','None');" ^
  "try {" ^
  "  $sha=[Security.Cryptography.SHA256Cng]::new(); $utf8=[Text.UTF8Encoding]::new($false,$true);" ^
  "  $bytes=[IO.File]::ReadAllBytes($file); $src=$utf8.GetString($bytes);" ^
  "  $old='@(''-''+$k,[string]$sw[$k])'; $new='@((''-''+$k),[string]$sw[$k])';" ^
  "  $known=@('dbf8f27f6f68032074791ee48629dd54bdbafe7806bca0a2270be23bc872780e','851af7a9ff1d58d1dbbab4d2f68accc1303947cb4100acb8850460c4adc43998','0aed81484f620c29c0927f205905a412e9ce9d77cf9d2bdbd8ce3ea6068d92d5');" ^
  "  $normalized=$src.Replace(([string][char]13+[char]10),[string][char]10);" ^
  "  if((Digest $utf8.GetBytes($normalized.Replace($new,$old))) -notin $known){throw 'Unrecognized setup version. No repair.'};" ^
  "  if($src.Contains($new)){Write-Host 'Step 04 fix is already installed.';exit 0};" ^
  "  if(!$src.Contains($old) -or [IO.File]::Exists($backup)){throw 'Cannot apply this patch safely. No repair.'};" ^
  "  $fixed=$src.Replace($old,$new); $out=$utf8.GetBytes($fixed);" ^
  "  $null=[scriptblock]::Create($fixed.TrimStart([char]65279));" ^
  "  $stream=[IO.File]::Open($tmp,'CreateNew','Write','None');" ^
  "  try{$stream.Write($out,0,$out.Length);$stream.Flush($true)}finally{$stream.Dispose()};" ^
  "  if((Digest ([IO.File]::ReadAllBytes($file))) -cne (Digest $bytes) -or (Digest ([IO.File]::ReadAllBytes($tmp))) -cne (Digest $out)){throw 'Source or temporary file changed.'};" ^
  "  [IO.File]::Replace($tmp,$file,$backup);" ^
  "  if((Digest ([IO.File]::ReadAllBytes($file))) -cne (Digest $out) -or (Digest ([IO.File]::ReadAllBytes($backup))) -cne (Digest $bytes)){throw 'Read-back failed. Keep the backup.'};" ^
  "  Write-Host 'Step 04 fix verified. Previous file:' $backup" ^
  "} finally { $guard.Dispose() }"
if errorlevel 1 (
    echo STOP. Do not proceed to restore. Check the message above.
    pause
    exit /b 1
)
echo OK. Run C:\double-os-boot\setup\04-edgebox-vm.cmd again.
pause
exit /b 0
