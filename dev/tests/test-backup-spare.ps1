#requires -Version 5.1
# In-memory fakes only. Never access storage, modify tasks or run a guest.
$ErrorActionPreference='Stop'
$module=Import-Module (Join-Path $PSScriptRoot '..\..\console\backup\spare.psm1') -DisableNameChecking -Force -PassThru
try {
    & $module {
        $PSModuleAutoLoadingPreference='None'
        $WarningPreference='SilentlyContinue'
        $script:checks=0
        function Check($condition,$label) {
            if (-not $condition) { throw "Spare test failed: $label" }
            $script:checks++
        }
        function Reject([scriptblock]$op,$label) {
            $errorSeen=''
            try { & $op | Out-Null } catch { $errorSeen=$_.Exception.Message }
            Check ($errorSeen -and $errorSeen -notmatch 'test failed|not recognized') $label
        }
        function Reset-Fixture {
            $script:src=[pscustomobject]@{
                VMId=[guid]::NewGuid().ToString();VMName='EdgeBox';DiskGuid=[guid]::NewGuid().ToString()
                SerialNumber='original';UniqueId='old';Size=8GB;LogicalSectorSize=512;Generation=2
                ProcessorCount=2;MemoryStartup=2GB;DiskNumber=0
                Controller=[pscustomobject]@{Type='SCSI';ControllerNumber=0;ControllerLocation=0}
            }
            $script:argsSpare=@{Source=$script:src;DiskNumber=0;SerialNumber='replacement';UniqueId='new'}
            $script:diskItem=[pscustomobject]@{
                Number=0; FriendlyName='Test SSD'; SerialNumber='replacement';UniqueId='new';Size=8GB
                LogicalSectorSize=512; BusType='NVMe'; MediaType='SSD'; PartitionStyle='RAW'; NumberOfPartitions=0
                IsOffline=$true;IsReadOnly=$false;IsClustered=$false;IsBoot=$false;IsSystem=$false;Guid=$null
            }
            $script:inventory=@($script:diskItem,[pscustomobject]@{Number=1;UniqueId='win';SerialNumber='win'})
            $script:originalVM=[pscustomobject]@{Id=$script:src.VMId;Name='EdgeBox';State='Off';Generation=2;AutomaticStartAction='Nothing'}
            $script:machines=@($script:originalVM)
            $script:attachments=@{}
            $script:cards=@([pscustomobject]@{Name='disconnected'})
            $script:task='Disabled'
            $script:partsList=@([pscustomobject]@{DiskNumber=1;DriveLetter='C'})
            $script:events=@()
            $script:fault=''
        }
        function Use-RestoredFixture {
            $script:diskItem.PartitionStyle='GPT'
            $script:diskItem.Guid=$script:src.DiskGuid
            $script:diskItem.NumberOfPartitions=1
            $script:partsList+=[pscustomobject]@{DiskNumber=0;DriveLetter=[char]0;AccessPaths=@()}
        }
        function Use-OldDrive {
            $script:attachments[$script:src.VMId]=@([pscustomobject]@{
                Id='old-drive';DiskNumber=0;ControllerType='SCSI';ControllerNumber=0;ControllerLocation=0
            })
        }
        function Get-Disk { $script:inventory }
        function Get-PhysicalDisk { $script:inventory }
        function Get-Partition($DriveLetter) {
            if ($DriveLetter) { $script:partsList[0] } else { $script:partsList }
        }
        function Get-VM($Id) {
            if ($script:fault -eq 'denied') { throw 'access denied' }
            $script:machines | Where-Object { -not $Id -or $_.Id -eq $Id }
        }
        function Get-VMHardDiskDrive($VM) {
            if ($script:attachments.ContainsKey($VM.Id)) { $script:attachments[$VM.Id] }
        }
        function Get-ScheduledTask($TaskPath) { [pscustomobject]@{TaskName='CpuPartition-Boot';State=$script:task} }
        function Set-VM($VM,$ProcessorCount,$AutomaticStartAction,$AutomaticStopAction,$CheckpointType,$AutomaticCheckpointsEnabled) {
            Check ($VM.State -eq 'Off' -and $AutomaticStartAction -eq 'Nothing') 'autostart only disabled'
            $VM.AutomaticStartAction=$AutomaticStartAction
            if ($VM.Id -ne $script:src.VMId) {
                $VM.AutomaticStopAction=$AutomaticStopAction
                $VM.CheckpointType=$CheckpointType
                Check ($ProcessorCount -eq 2 -and $AutomaticCheckpointsEnabled -eq $false) 'new VM parameters'
            }
            $script:events+='settings'
        }
        function Remove-VMHardDiskDrive { throw 'Spare test failed: cannot detach here' }
        function Set-Disk($UniqueId,$IsOffline) {
            Check ($UniqueId -eq 'new' -and $IsOffline -eq $true) 'offline only the spare'
            if ($script:fault -ne 'offline-failed') { $script:diskItem.IsOffline=$true }
            $script:events+='offline'
        }
        function Update-Disk($UniqueId) {
            Check ($UniqueId -eq 'new') 'refresh only the spare'
            $script:events+='refresh'
            if ($script:fault -eq 'refresh') { Use-RestoredFixture }
        }
        function New-VM($Name,$Generation,[switch]$NoVHD,$MemoryStartupBytes,$SwitchName) {
            Check ($Name -like 'EdgeBox-Isolated-*' -and $Generation -eq 2 -and $NoVHD -and
                -not $SwitchName -and $MemoryStartupBytes -eq 2GB) 'new isolated guest'
            $script:trial=[pscustomobject]@{
                Name=$Name;Id=[guid]::NewGuid().ToString();State='Off';Generation=2
                AutomaticStartAction='StartIfRunning';AutomaticStopAction='Save';CheckpointType='Production'
                SecureBoot='On'
            }
            $script:machines+=$script:trial
            $script:events+='create'
            $script:trial
        }
        function Get-VMNetworkAdapter($VM) { $script:cards }
        function Remove-VMNetworkAdapter($VMNetworkAdapter) {
            $script:events+='remove-nic'
            if ($script:fault -ne 'network') { $script:cards=@() }
        }
        function Set-VMFirmware($VM,$EnableSecureBoot,$FirstBootDevice) {
            Check ($VM.Id -eq $script:trial.Id) 'only test firmware'
            if ($EnableSecureBoot) { $VM.SecureBoot=$EnableSecureBoot }
            if ($FirstBootDevice -and $script:fault -eq 'attached-after') { $script:diskItem.UniqueId='swapped' }
        }
        function Get-VMFirmware($VM) { $VM }
        function Add-VMHardDiskDrive($VM,$DiskNumber) {
            Check ($VM.Id -eq $script:trial.Id -and $DiskNumber -eq 0) 'attach only spare'
            $script:attachments[$VM.Id]=@([pscustomobject]@{DiskNumber=$DiskNumber})
            $script:events+='attach'
            if ($script:fault -eq 'extra') { $script:attachments[$VM.Id]+=[pscustomobject]@{Path='extra.vhdx'} }
        }
        function Start-VM($VM) {
            Check ($VM.Id -eq $script:trial.Id -and $script:cards.Count -eq 0 -and $VM.SecureBoot -eq 'Off') 'isolated start'
            $script:events+='start'
            if ($script:fault -ne 'no-start') { $VM.State='Running' }
        }
        function Remove-VM { throw 'Spare test failed: VM removal' }
        function Stop-VM { throw 'Spare test failed: VM stop' }
        function Restart-Computer { throw 'Spare test failed: restart' }

        Reset-Fixture
        Check ((Get-SpareCandidate -Source $src -DiskNumber 0).Ready -and -not $script:events.Count) 'ready, no writes'
        foreach ($change in @(
            { $script:inventory+=[pscustomobject]@{Number=2;UniqueId='old'} },
            { $script:inventory+=[pscustomobject]@{Number=2;SerialNumber='original'} },
            { $script:diskItem.Size=9GB }, { $script:diskItem.LogicalSectorSize=4096 },
            { $script:diskItem.PartitionStyle='MBR' }, { $script:diskItem.NumberOfPartitions=1 },
            { $script:diskItem.IsBoot=$true }, { $script:diskItem.IsSystem=$true },
            { $script:diskItem.IsReadOnly=$true }, { $script:diskItem.IsClustered=$true },
            { $script:diskItem.BusType='USB' }, { $script:diskItem.MediaType='HDD' },
            { $script:diskItem.SerialNumber='' }, { $script:diskItem.IsOffline=$null },
            { $script:partsList[0].DiskNumber=0 }, { $script:originalVM.State='Saved' },
            { Use-OldDrive }, { $script:machines=@() }, { $script:originalVM.AutomaticStartAction='Start' },
            { $script:originalVM.Id='changed' }, { $script:task='Ready' }, { $script:fault='denied' },
            { $script:machines+=[pscustomobject]@{Id='other'}; $script:attachments['other']=@([pscustomobject]@{DiskNumber=0}) },
            { $clone=$script:diskItem.PSObject.Copy(); $clone.Number=5; $clone.UniqueId='two'; $clone.SerialNumber='another'; $script:inventory+=$clone }
        )) {
            Reset-Fixture; & $change
            Reject { Prepare-SpareCandidate @argsSpare } "$change"
            Check (-not $script:events.Count) 'unsafe source/target never modified'
        }
        Reset-Fixture
        $script:diskItem.IsOffline=$false
        $item=Get-SpareCandidate -Source $src
        Check (-not $item.Ready -and $item.Number -eq 0) 'online spare preview'
        Reject { Get-SpareCandidate -Source $src -DiskNumber 0 } 'unprepared'
        Check ((Prepare-SpareCandidate @argsSpare).Ready -and ($script:events -join ',') -eq 'offline') 'verified preparation'
        Reset-Fixture
        $script:diskItem.IsOffline=$false
        $script:fault='offline-failed'
        Reject { Prepare-SpareCandidate @argsSpare } 'offline failure'
        Reset-Fixture; Use-RestoredFixture
        $script:diskItem.Guid=[guid]::NewGuid().ToString()
        Reject { Start-SpareBootTest @argsSpare } 'foreign GPT'
        Check (-not $script:events.Count) 'no action against foreign GPT'
        foreach ($case in 'network','extra','attached-after','no-start') {
            Reset-Fixture; Use-RestoredFixture
            $script:fault=$case
            Reject { Start-SpareBootTest @argsSpare } $case
            if ($case -ne 'no-start') { Check ('start' -notin $script:events) 'no unsafe start' }
        }
        Reset-Fixture
        $script:fault='refresh'
        $result=Start-SpareBootTest @argsSpare
        Check ($result.State -eq 'Running' -and $result.VMName -like 'EdgeBox-Isolated-*') 'post-write isolated test'
        Check (($script:events -join ',') -eq 'refresh,create,settings,remove-nic,attach,start') 'safe order'
        Check ($script:originalVM.State -eq 'Off') 'original guest remains off'
        Write-Output "PASS spare checks=$script:checks (mock only)"
    }
} finally { Remove-Module $module -Force }
