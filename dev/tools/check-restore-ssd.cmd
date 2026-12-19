@echo off
setlocal DisableDelayedExpansion
title Edge Box - Step 04 SSD check (read only)
cd /d "%SystemRoot%\System32" || exit /b 1
set "PSModulePath=%SystemRoot%\System32\WindowsPowerShell\v1.0\Modules"
echo Edge Box - SSD check for restore menu 2. Read only.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -Command ^
  "$ErrorActionPreference='Stop';" ^
  "try {" ^
  "if(!([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Right-click this file and choose Run as administrator.'};" ^
  "$cfg=Get-Content -LiteralPath 'C:\double-os-boot\setup\settings.json' -Encoding UTF8 -Raw | ConvertFrom-Json;" ^
  "if(!$cfg.VMId -or !$cfg.VMName -or !$cfg.DiskUniqueId){throw 'Incomplete step 04 registration.'};" ^
  "$vms=@(Get-VM -ErrorAction Stop);" ^
  "$local=@($vms | Where-Object { [string]$_.Id -ceq $cfg.VMId -and $_.Name -ceq $cfg.VMName });" ^
  "if($local.Count -ne 1){throw 'EdgeBox identity differs from step 04.'};" ^
  "$drives=@(Get-VMHardDiskDrive -VM $local[0] -ErrorAction Stop);" ^
  "if($drives.Count -ne 1 -or $null -eq $drives[0].DiskNumber){throw 'Expected one physical SSD attached to EdgeBox in step 04.'};" ^
  "$number=$drives[0].DiskNumber; $all=@(Get-Disk -ErrorAction Stop); $disk=@($all | Where-Object Number -eq $number);" ^
  "if($disk.Count -ne 1){throw 'Cannot match the EdgeBox disk number.'}; $d=$disk[0];" ^
  "$id=([string]$d.UniqueId).Trim(); $sn=([string]$d.SerialNumber).Trim();" ^
  "$same=($id -and $id -ceq ([string]$cfg.DiskUniqueId).Trim());" ^
  "Write-Host ('EdgeBox state = {0}    Disk = {1}    Match step 04 = {2}' -f $local[0].State,$number,$same);" ^
  "if(!$same){throw 'SSD identity changed. Do not restore.'};" ^
  "function Value($x){if($null -eq $x){return 'unknown'}; return [string]$x};" ^
  "Write-Host ('Model = {0}    Size = {1} bytes' -f $d.FriendlyName,$d.Size);" ^
  "Write-Host ('PartitionStyle = {0}    Partitions = {1}' -f (Value $d.PartitionStyle),(Value $d.NumberOfPartitions));" ^
  "Write-Host ('Logical sector = {0} bytes    Bus = {1}' -f (Value $d.LogicalSectorSize),(Value $d.BusType));" ^
  "Write-Host ('Offline = {0}    ReadOnly = {1}    Clustered = {2}' -f (Value $d.IsOffline),(Value $d.IsReadOnly),(Value $d.IsClustered));" ^
  "Write-Host ('Boot = {0}    System = {1}' -f (Value $d.IsBoot),(Value $d.IsSystem));" ^
  "$os=@(Get-Partition -DriveLetter $env:SystemDrive[0] -ErrorAction Stop);" ^
  "if($os.Count -ne 1 -or $os[0].DiskNumber -eq $number -or $d.IsBoot -ne $false -or $d.IsSystem -ne $false){throw 'Windows disk guard. Do not restore.'};" ^
  "$parts=@(Get-Partition -ErrorAction Stop | Where-Object DiskNumber -eq $number);" ^
  "Write-Host ('Partition list count = {0}    Types = {1}' -f $parts.Count,(@($parts | ForEach-Object Type) -join ','));" ^
  "$peers=@($all | Where-Object { ([string]$_.UniqueId).Trim() -eq $id -or ([string]$_.SerialNumber).Trim() -eq $sn });" ^
  "Write-Host ('Serial available = {0}    Unique disk record = {1}' -f [bool]$sn,($peers.Count -eq 1));" ^
  "$p=@(Get-PhysicalDisk -ErrorAction Stop | Where-Object { $sn -and ([string]$_.SerialNumber).Trim() -eq $sn });" ^
  "Write-Host ('Physical serial matches = {0}' -f $p.Count);" ^
  "if($p.Count -eq 1){Write-Host ('Media = {0}    Physical bus = {1}' -f (Value $p[0].MediaType),(Value $p[0].BusType))};" ^
  "$other=@($vms | Where-Object Id -ne $local[0].Id | ForEach-Object {Get-VMHardDiskDrive -VM $_ -ErrorAction Stop} | Where-Object { $null -ne $_.DiskNumber -and $_.DiskNumber -eq $number });" ^
  "Write-Host ('Attachments to other systems = {0}' -f $other.Count);" ^
  "Write-Host 'Diagnosis only. No restore authorized. Do not initialize or erase the SSD.';" ^
  "}catch{Write-Host ('STOP: '+$_.Exception.Message) -ForegroundColor Yellow;exit 1}"
if errorlevel 1 (
    pause
    exit /b 1
)
pause
exit /b 0
