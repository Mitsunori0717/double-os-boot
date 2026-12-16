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
                Networks=@()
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
            $script:drivePath=$null
            $script:cards=@([pscustomobject]@{Name='disconnected'})
            $script:otherCards=@()
            $script:trial=$null
            $script:static='0200001234AB'
            $script:task='Disabled'
            $script:partsList=@([pscustomobject]@{DiskNumber=1;DriveLetter='C'})
            $script:events=@()
            $script:fault=''
        }
        function Use-StaticFixture {
            $script:src.Networks=@([pscustomobject]@{
                Name='Source';SwitchName='NotCopied';DynamicMacAddressEnabled=$false;MacAddress=$script:static
            })
        }
        function Use-OtherVM {
            $script:machines+=[pscustomobject]@{Name='Other';Id=[guid]::NewGuid().ToString();State='Off'}
            $script:otherCards=@([pscustomobject]@{MacAddress='02-00-00-12-34-ab'})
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
        function Get-VMNetworkAdapter($VM) {
            if ($script:trial -and $VM.Id -eq $script:trial.Id) { $script:cards }
            else { $script:otherCards }
        }
        function Add-VMNetworkAdapter($VM,$Name,$StaticMacAddress,$SwitchName) {
            Check ($VM.Id -eq $script:trial.Id -and $VM.State -eq 'Off' -and !$script:cards.Count) 'no adapter added to another VM'
            Check ($StaticMacAddress -ceq $script:static -and !$SwitchName -and $Name -eq 'EdgeBox-Isolated') 'only source address and no switch'
            $script:cards=@([pscustomobject]@{
                MacAddress=$StaticMacAddress;DynamicMacAddressEnabled=$false;Connected=$false
                SwitchName='';SwitchId=[guid]::Empty;MacAddressSpoofing='On'
            })
            $script:events+='inherit'
            if ($script:fault -eq 'switch') { $script:cards[0].SwitchName='external' }
            if ($script:fault -eq 'wrong-mac') { $script:cards[0].MacAddress='020000009999' }
            if ($script:fault -eq 'dynamic') { $script:cards[0].DynamicMacAddressEnabled=$true }
        }
        function Set-VMNetworkAdapter($VMNetworkAdapter,$MacAddressSpoofing) {
            Check ($VMNetworkAdapter -eq $script:cards[0] -and $MacAddressSpoofing -ceq 'Off') 'only disabling spoofing'
            $script:events+='spoofing-off'
            if ($script:fault -ne 'spoofing') { $VMNetworkAdapter.MacAddressSpoofing='Off' }
        }
        function Connect-VMNetworkAdapter { throw 'Spare test failed: must not connect a switch' }
        function Remove-VMNetworkAdapter($VMNetworkAdapter) {
            $script:events+='remove-nic'
            if ($script:fault -ne 'network') { $script:cards=@() }
        }
        function Set-VMFirmware($VM,$EnableSecureBoot,$FirstBootDevice) {
            Check ($VM.Id -eq $script:trial.Id) 'only test firmware'
            if ($EnableSecureBoot) { $VM.SecureBoot=$EnableSecureBoot }
            if ($FirstBootDevice -and $script:fault -eq 'attached-after') { $script:diskItem.UniqueId='swapped' }
            if ($FirstBootDevice -and $script:fault -eq 'late-nic') { $script:cards[0].Connected=$true }
            if ($FirstBootDevice -and $script:fault -eq 'late-duplicate') { Use-OtherVM }
            if ($FirstBootDevice -and $script:fault -eq 'late-original') { $script:machines+=$script:originalVM }
            if ($FirstBootDevice -and $script:fault -eq 'late-enable') { $script:originalVM.AutomaticStartAction='Start' }
        }
        function Get-VMFirmware($VM) { $VM }
        function Add-VMHardDiskDrive($VM,$DiskNumber) {
            Check ($VM.Id -eq $script:trial.Id -and $DiskNumber -eq 0) 'attach only spare'
            $script:attachments[$VM.Id]=@([pscustomobject]@{DiskNumber=$DiskNumber;Path=$script:drivePath})
            $script:events+='attach'
            if ($script:fault -eq 'extra') { $script:attachments[$VM.Id]+=[pscustomobject]@{Path='extra.vhdx'} }
        }
        function Start-VM($VM) {
            Check ($VM.Id -eq $script:trial.Id -and $VM.SecureBoot -eq 'Off') 'isolated start'
            if ($script:cards.Count) {
                Check ($script:cards.Count -eq 1 -and $script:cards[0].MacAddress -ceq $script:static -and !$script:cards[0].Connected -and
                    !$script:cards[0].SwitchName -and $script:cards[0].MacAddressSpoofing -eq 'Off') 'one disconnected source NIC'
            }
            $script:events+='start'
            if ($script:fault -ne 'no-start') { $VM.State='Running' }
            if ($script:fault -eq 'post-connected') { $script:cards[0].Connected=$true }
            if ($script:fault -eq 'post-spoof') { $script:cards[0].MacAddressSpoofing='On' }
            if ($script:fault -eq 'post-switch') { $script:cards[0].SwitchId=[guid]::NewGuid() }
            if ($script:fault -eq 'post-duplicate') { Use-OtherVM }
            if ($script:fault -eq 'post-extra') { $script:cards+=$script:cards[0].PSObject.Copy() }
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
        $label='ディスク 0 8.00 GB バス 2 LUN 0 ターゲット 4'
        foreach ($path in $label,'Disk 0 8.00 GB Bus 2 LUN 0 Target 4','') {
            Reset-Fixture; Use-RestoredFixture
            $script:drivePath=$path
            $result=Start-SpareBootTest @argsSpare
            Check ($result.State -eq 'Running' -and $result.DiskNumber -eq 0) 'physical drive label or empty path'
        }
        foreach ($path in 'ディスク 1 8.00 GB バス 2 LUN 0 ターゲット 4','unknown',
                 'Disk 1 8.00 GB Bus 2 LUN 0 Target 4','D:\other.vhdx','ディスク 0',
                 ("D:\"+$label),($label+'.vhdx'),($label+[char]10)) {
            Reset-Fixture; Use-RestoredFixture
            $script:drivePath=$path
            Reject { Start-SpareBootTest @argsSpare } 'invalid physical disk path'
            Check ('start' -notin $script:events) 'unexpected path cannot start'
        }
        foreach ($number in $null,1,'') {
            $attachment=[pscustomobject]@{DiskNumber=$number;Path=$label}
            Check (!(Test-EdgeBoxPhysicalAttachment $attachment 0)) 'display label alone cannot identify a disk'
        }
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
        foreach ($change in @(
            { $script:machines=@($script:originalVM) },
            { $script:originalVM.Name='Other'; $script:machines=@($script:originalVM) },
            { $script:originalVM.Id=[guid]::NewGuid().ToString(); $script:machines=@($script:originalVM) },
            { $script:task='Ready' }, { $script:partsList[0].DiskNumber=0 },
            { $script:diskItem.BusType='USB' }, { $script:diskItem.IsBoot=$true },
            { $script:diskItem.LogicalSectorSize=4096 }, { $script:diskItem.Size=7GB },
            { $script:diskItem.SerialNumber='original' }, { $script:diskItem.UniqueId='old' },
            { $script:inventory+=[pscustomobject]@{Number=2;Guid=$script:src.DiskGuid} },
            { $script:machines+=[pscustomobject]@{Name='EdgeBox-Isolated-other';Id='other'} },
            { $script:machines+=[pscustomobject]@{Id='other'}; $script:attachments['other']=@([pscustomobject]@{DiskNumber=0}) },
            { $clone=$script:diskItem.PSObject.Copy(); $clone.Number=5; $clone.UniqueId='two'; $clone.SerialNumber='another'; $script:inventory+=$clone }
        )) {
            Reset-Fixture; $script:machines=@(); $script:diskItem.IsOffline=$false; & $change
            Reject { Prepare-SpareCandidate @argsSpare -NewHost } "new host $change"
            Check (!$script:events.Count) 'no unsafe new host operation'
        }
        Reset-Fixture; $script:machines=@(); $script:diskItem.IsOffline=$false
        Check (!(Get-SpareCandidate -Source $src -NewHost).Ready) 'new host preview'
        Check ((Prepare-SpareCandidate @argsSpare -NewHost).Ready -and ($script:events -join ',') -eq 'offline') 'prepare on new host only'
        foreach ($value in '','000000000000','not-a-mac','FFFFFFFFFFFF','010000000001','0200000000000') {
            Reset-Fixture; Use-StaticFixture; $script:src.Networks[0].MacAddress=$value
            Reject { Get-SpareCandidate -Source $src } 'reject invalid static address'
        }
        foreach ($isNew in $true,$false) {
            Reset-Fixture; Use-StaticFixture; Use-RestoredFixture
            if ($isNew) { $script:machines=@() }
            $result=Start-SpareBootTest @argsSpare -NewHost:$isNew
            Check ($result.NetworkAdapters -eq 1 -and ($script:events -join ',') -eq 'refresh,create,settings,remove-nic,inherit,spoofing-off,attach,start') 'isolated static NIC'
            foreach ($case in 'switch','wrong-mac','dynamic','spoofing','late-nic','late-duplicate','post-connected','post-spoof','post-switch','post-duplicate','post-extra') {
                Reset-Fixture; Use-StaticFixture; Use-RestoredFixture
                if ($isNew) { $script:machines=@() }
                $script:fault=$case
                Reject { Start-SpareBootTest @argsSpare -NewHost:$isNew } $case
                Check (('start' -in $script:events) -eq ($case -like 'post-*')) 'refuse before starting or detect drift after'
            }
            Reset-Fixture; Use-StaticFixture; Use-RestoredFixture
            if ($isNew) { $script:machines=@(); $script:fault='late-original' } else { $script:fault='late-enable' }
            Reject { Start-SpareBootTest @argsSpare -NewHost:$isNew } 'original VM changed'
            Check ('start' -notin $script:events) 'never start after conflicting source'
            Reset-Fixture; Use-StaticFixture
            if ($isNew) { $script:machines=@() }
            Use-OtherVM
            Reject { Get-SpareCandidate -Source $src -NewHost:$isNew } 'same MAC belongs to other VM'
            foreach ($fallback in 'dynamic','multiple') {
                Reset-Fixture; Use-StaticFixture; Use-RestoredFixture
                if ($isNew) { $script:machines=@() }
                if ($fallback -eq 'dynamic') { $script:src.Networks[0].DynamicMacAddressEnabled=$true }
                else { $script:src.Networks+=$script:src.Networks[0].PSObject.Copy() }
                $result=Start-SpareBootTest @argsSpare -NewHost:$isNew
                Check ($result.NetworkAdapters -eq 0 -and 'inherit' -notin $script:events) 'no inferred address'
            }
        }
        Write-Output "PASS spare checks=$script:checks (mock only)"
    }
} finally { Remove-Module $module -Force }
