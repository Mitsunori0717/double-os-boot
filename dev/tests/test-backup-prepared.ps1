#requires -Version 5.1
# Load function definitions only. All host, VM, partition, disk, CPU, network,
# viewer and backup calls are local fakes. Only temporary JSON/lock files are real.
$ErrorActionPreference='Stop'
$WarningPreference='SilentlyContinue'
$null=@{} | ConvertTo-Json | ConvertFrom-Json
$testId=[guid]::NewGuid().ToString('N')
$root=Join-Path ([IO.Path]::GetTempPath()) ('EdgeBoxPrepared-'+$testId)
$project=$root
$store=Join-Path $root 'state'
$setupFolder=Join-Path $root 'setup'
$settingsFile=Join-Path $setupFolder 'settings.json'
$record=Join-Path $store 'prepared.json'
$done=Join-Path $store 'restored.json'
$registrationDirs=@(foreach ($relative in 'console\backup','setup\windows-host','console\windows-host','windows-host') {
    Join-Path $root $relative
})
$identities=@(foreach ($dir in $registrationDirs) { Join-Path $dir 'field-disk.identity.json' })
$identityFile=$identities[0]
$oldSpare=$env:EDGEBOX_SPARE
$oldConfirm=$env:EDGEBOX_WRITE_CONFIRM
$PSModuleAutoLoadingPreference='None'
$lockName='Local\EdgeBoxPreparedTests-'+$testId
foreach ($name in 'portable.ps1','spare.psm1','prepared.ps1','vm-guard.psm1') {
    $path=(Resolve-Path (Join-Path $PSScriptRoot ('..\..\console\backup\'+$name))).Path
    $parseErrors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$parseErrors)
    if ($parseErrors.Count) { throw $parseErrors[0].Message }
    foreach ($node in $ast.EndBlock.Statements) {
        if ($node -is [Management.Automation.Language.FunctionDefinitionAst]) {
            if ($name -eq 'vm-guard.psm1' -and $node.Name -ne 'Get-RegisteredBackupDisk') { continue }
            $body=$node.Extent.Text.Replace('$PSScriptRoot','$project').Replace('Global\EdgeBoxPhysicalBackup',$lockName)
            if ($node.Name -eq 'Invoke-PreparedRecovery' -and !$body.Contains($lockName)) { throw 'Production lock not isolated' }
            . ([scriptblock]::Create($body))
        }
    }
}
$checks=0
function Check($condition,$label) {
    if (!$condition) { throw "Prepared test failed: $label" }
    $script:checks++
}
function Reject([scriptblock]$operation,$pattern) {
    $reason=''
    try { & $operation | Out-Null } catch { $reason=$_.Exception.Message }
    Check ($reason -and $reason -notlike 'Prepared test failed*' -and $reason -match $pattern) "expected $pattern, got $reason"
}
function Save-TestJson($File,$Value) {
    Check ($File -in $settingsFile,$done,$record -or $File -in $identities) 'only test files'
    [IO.File]::WriteAllText($File,($Value | ConvertTo-Json -Depth 12),[Text.Encoding]::UTF8)
}
function Read-Phase { (Get-Content -LiteralPath $record -Raw -Encoding UTF8 | ConvertFrom-Json).Phase }
function Reset-Fixture {
    [IO.File]::Delete($record)
    [IO.File]::Delete($done)
    foreach ($candidate in $identities) { [IO.File]::Delete($candidate) }
    $script:Snapshot='ab'*32
    $script:diskSelected=$true
    $script:DiskNumber=0
    $script:Action='PreparedRestore'
    $script:events=@()
    $script:verifications=0
    $script:mbrChecks=0
    $script:rawChecks=0
    $script:fault=''
    $script:layout=$null
    $script:geometry=$null
    $script:taskState='Disabled'
    $script:answers=[Collections.Queue]::new()
    foreach ($answer in 'PREPARE','ERASE spare-serial','SOURCEOFF','BOOT') { $script:answers.Enqueue($answer) }
    $script:sourceVM=[pscustomobject]@{
        VMId=[guid]::NewGuid().ToString();VMName='EdgeBox';DiskGuid=[guid]::NewGuid().ToString();State='Off'
        UniqueId='source';SerialNumber='source-serial';Size=8GB;LogicalSectorSize=512;Generation=2
        ProcessorCount=8;MemoryStartup=16GB;Networks=@()
    }
    $script:localVM=[pscustomobject]@{
        Id=[guid]::NewGuid().ToString();Name='EdgeBox';State='Off';Generation=2;CheckpointType='Disabled'
        AutomaticStartAction='StartIfRunning';AutomaticStopAction='ShutDown';AutomaticStartDelay=5
        ProcessorCount=2;MemoryStartup=2GB
    }
    $script:adapter=[pscustomobject]@{Id='localnic';SwitchId=[guid]::NewGuid().ToString();SwitchName='Local'
        Connected=$true;DynamicMacAddressEnabled=$true;MacAddress='000000000000';MacAddressSpoofing='Off'}
    $script:ssd=[pscustomobject]@{
        Number=0;SerialNumber='spare-serial';UniqueId='localssd';FriendlyName='New SSD';Size=8GB
        LogicalSectorSize=512;IsOffline=$true;IsBoot=$false;IsSystem=$false;IsClustered=$false;IsReadOnly=$false
        BusType='NVMe';MediaType='SSD';Guid=$null;PartitionStyle='RAW';NumberOfPartitions=0;Signature=$null
    }
    $script:driveNow=[pscustomobject]@{Id='drive1';DiskNumber=0;ControllerType='SCSI';ControllerNumber=0;ControllerLocation=1}
    $script:config04=[pscustomobject]@{VMName='EdgeBox';VMId=$localVM.Id;DiskUniqueId='localssd';SwitchId=$adapter.SwitchId}
    $script:registration=[ordered]@{SchemaVersion=1;UniqueId='localssd';SerialNumber='spare-serial';Size=8GB}
    Save-TestJson $settingsFile $script:config04
    $env:EDGEBOX_SPARE='before'
    $env:EDGEBOX_WRITE_CONFIRM='prior'
}
function Set-EmptyMbr {
    $script:ssd.PartitionStyle='MBR'
    $script:ssd.Signature=[uint32]4045620583
}
function Set-LargerFixture($Choice) {
    Reset-Fixture
    $script:ssd.Size=24GB
    $script:layout=$Choice.ToLowerInvariant()
    $script:answers.Clear()
    foreach ($answer in $Choice,'PREPARE','ERASE spare-serial','SOURCEOFF','BOOT') { $script:answers.Enqueue($answer) }
    if ($Choice -cin 'GROW','FIT') {
        $script:geometry=[pscustomobject]@{
            verified=$true;dataNumber=9;dataOffset=1GB;oldDataSize=5GB;dataSize=21GB;dataGuid=[guid]::NewGuid().ToString()
            fsUuid=[guid]::NewGuid().ToString();fsSize=5GB;deviceId=1;swapNumber=10;oldSwapOffset=6GB;swapOffset=22GB
            swapSize=1GB;swapGuid=[guid]::NewGuid().ToString();swapSha256='ef'*32;targetSize=24GB
        }
    }
}
function Set-FitFixture([int64]$Size) {
    Set-LargerFixture 'FIT'
    $script:ssd.Size=$Size
    $script:geometry.targetSize=$Size
    $script:geometry.swapOffset=[int64]([math]::Floor(($Size-16KB-512)/1MB)*1MB)-1GB
    $script:geometry.dataSize=$script:geometry.swapOffset-1GB
    $script:geometry | Add-Member -NotePropertyName 'fitVerified' -NotePropertyValue $true
}
function Import-Module($Name,$Scope,[switch]$DisableNameChecking,[switch]$Force) {
    Check ((Split-Path $Name -Leaf) -in 'spare.psm1','cpu-tool.psm1') 'fake modules only'
}
function Enter-EdgeBoxCpuPlanLock { [Threading.Mutex]::new($true) }
function Write-Host {}
function Out-Host { process {} }
function Read-Host($Prompt) {
    Check ($script:answers.Count -gt 0) 'unexpected prompt'
    $a=$script:answers.Dequeue()
    if ($a -like 'ERASE*' -and $script:fault -eq 'substitution') { $script:ssd.SerialNumber='wrong' }
    if ($a -like 'ERASE*' -and $script:fault -eq 'changed-mbr') { $script:ssd.Signature=[uint32]1 }
    if ($a -like 'ERASE*' -and $script:fault -eq 'to-raw') { $script:ssd.PartitionStyle='RAW' }
    if ($a -like 'ERASE*' -and $script:fault -eq 'to-mbr') { Set-EmptyMbr }
    if ($a -eq 'BOOT' -and $script:fault -eq 'lan') { $script:adapter.Connected=$true }
    if ($a -eq 'CONNECT' -and $script:fault -eq 'late-switch') { $script:fault='switch' }
    if ($a -eq 'CONNECT' -and $script:fault -eq 'late-conflict') {
        Save-TestJson $identities[2] @{SchemaVersion=1;UniqueId='other';SerialNumber='other';Size=8GB}
    }
    $a
}
function Get-PortableHost($Source,[switch]$Quiet) {
    Check ($Source.Id -eq $script:localVM.Id -and $Source.MemoryStartup -eq 2GB -and $Source.ProcessorCount -eq 2) 'size for local VM'
    if ($Quiet -and ($script:fault -eq 'late-memory' -and !$script:driveNow -or $script:fault -eq 'boot-memory')) { throw 'not enough memory' }
    'NewPC'
}
function Get-VerifiedImage($Id) {
    $script:verifications++
    if ($script:fault -eq 'swapped-during-verify') { $script:ssd.UniqueId='changed' }
    Check ($Id -ceq ('ab'*32)) 'snapshot verified'
    if ($script:fault -eq 'badimage') { throw 'invalid image' }
    $rows=@([pscustomobject]@{number=9;offset=1GB;size=5GB;filesystem='btrfs';used_bytes=512MB;total_bytes=5GB},
            [pscustomobject]@{number=10;offset=6GB;size=1GB;filesystem='swap'})
    if ($script:fault -eq 'short-fs') { $rows[0].total_bytes=4GB }
    [pscustomobject]@{digest='cd'*32;header=@{source=$script:sourceVM;partitions=$rows}}
}
function Get-VM {
    if ($script:fault -eq 'no-vm') { return }
    $script:localVM
    if ($script:fault -eq 'other') { [pscustomobject]@{Id='another';Name='Other'} }
    if ($script:fault -eq 'clone') { [pscustomobject]@{Id='another';Name='EdgeBox'} }
}
function Get-VMFirmware { [pscustomobject]@{SecureBoot='Off'} }
function Get-VMDvdDrive {}
function Get-VMNetworkAdapter($VM,[switch]$All) {
    if ($All) {
        $script:adapter
        if ($script:fault -eq 'same-vm-mac') { [pscustomobject]@{MacAddress='020304050608'} }
        return
    }
    if ($VM.Id -eq $script:localVM.Id) { $script:adapter }
    if ($script:fault -eq 'extranIC') { [pscustomobject]@{Id='extra'} }
}
function Get-NetAdapter([switch]$IncludeHidden) {
    Check $IncludeHidden 'include hidden host NICs'
    if ($script:fault -eq 'same-host-mac') { [pscustomobject]@{MacAddress='02-03-04-05-06-08'} }
}
function Set-VMNetworkAdapter($VMNetworkAdapter,$StaticMacAddress) {
    Check ($VMNetworkAdapter.Id -ceq 'localnic' -and !$VMNetworkAdapter.Connected -and
        $script:localVM.State -eq 'Off' -and $VMNetworkAdapter.DynamicMacAddressEnabled -and
        $VMNetworkAdapter.MacAddressSpoofing -eq 'Off' -and $StaticMacAddress -ceq '020304050608' -and
        (Read-Phase) -ceq 'restoringOriginalAdapter') 'only verified static address on stopped isolated local adapter'
    $script:events+='static'
    if ($script:fault -ne 'set-not-applied') {
        $VMNetworkAdapter.MacAddress=$StaticMacAddress
        $VMNetworkAdapter.DynamicMacAddressEnabled=$false
    }
}
function Get-VMSwitch {
    $item=[pscustomobject]@{Name='Local';SwitchType='External';Id=$script:config04.SwitchId}
    if ($script:fault -eq 'switch') { $item.Id=[guid]::NewGuid().ToString() }
    if ($script:fault -eq 'rename') { $item.Name='Other' }
    $item
}
function Get-VMHardDiskDrive($VM) {
    if ($VM.Id -eq $script:localVM.Id) { if ($script:driveNow) { $script:driveNow } }
    else { [pscustomobject]@{Id='bad';DiskNumber=0} }
}
function Get-ScheduledTask { [pscustomobject]@{TaskName='CpuPartition-Boot';State=$script:taskState} }
function Get-Disk {
    [pscustomobject]@{Number=1;UniqueId='os';SerialNumber='windows'}
    $script:ssd
}
function Get-PhysicalDisk { $script:ssd }
function Get-EdgeBoxHostDisk($DiskNumber,$ExpectedUniqueId,$ExpectedSize,$ExpectedSerialNumber) {
    Check ($DiskNumber -eq 0 -and $ExpectedUniqueId -ceq 'localssd' -and $ExpectedSerialNumber -ceq 'spare-serial' -and
        $ExpectedSize -eq $script:ssd.Size -and $script:project -ceq $script:root) 'normal backup resolves the test SSD'
    $script:ssd
}
function Get-Partition($DriveLetter,$DiskNumber) {
    [pscustomobject]@{DiskNumber=1;DriveLetter='C'}
    if (!$DriveLetter -and $script:fault -eq 'hidden-part') { [pscustomobject]@{DiskNumber=0} }
    if (!$DriveLetter -and $script:ssd.NumberOfPartitions) {
        if ($script:geometry) {
            $offset=if ($script:fault -eq 'bad-offset') { $script:geometry.swapOffset+1MB } else { $script:geometry.swapOffset }
            [pscustomobject]@{DiskNumber=0;PartitionNumber=9;Guid=$script:geometry.dataGuid;Offset=1GB;Size=$script:geometry.dataSize}
            [pscustomobject]@{DiskNumber=0;PartitionNumber=10;Guid=$script:geometry.swapGuid;Offset=$offset;Size=1GB}
        } else { [pscustomobject]@{DiskNumber=0;DriveLetter=[char]0;AccessPaths=@()} }
    }
}
function Test-PreparedBoundary($Disk) {
    if (!$Disk.PSObject.Properties['MbrSignature']) {
        Check ($script:ssd.PartitionStyle -eq 'RAW' -and $Disk.Number -eq 0 -and $Disk.IsOffline -and
            $script:driveNow.Id -eq 'drive1' -and $script:adapter.Connected -and ![IO.File]::Exists($record)) 'RAW probe precedes changes'
        $script:rawChecks++
        if ($script:fault -eq 'bad-raw' -or ($script:fault -eq 'late-raw' -and $script:rawChecks -eq 2)) {
            throw 'unsafe RAW contents'
        }
        return
    }
    Check ($Disk.Number -eq 0 -and $Disk.UniqueId -ceq 'localssd' -and $Disk.MbrSignature -is [uint32] -and
        $Disk.MbrSignature -eq $script:ssd.Signature -and $Disk.IsOffline) 'only registered offline MBR'
    Check ($script:driveNow.Id -eq 'drive1' -and $script:adapter.Connected -and ![IO.File]::Exists($record) -and
        $script:localVM.AutomaticStartAction -eq 'StartIfRunning') 'MBR read-only probe precedes changes'
    $script:mbrChecks++
    if (!$Disk.PSObject.Properties['MbrCode']) {
        Check ($script:mbrChecks -eq 1 -or $Action -eq 'PreparedRestore') 'initial probe'
        $Disk | Add-Member -NotePropertyName MbrCode -NotePropertyValue 'windows'
    }
    if ($script:fault -eq 'bad-mbr' -or ($script:fault -eq 'late-mbr' -and $script:mbrChecks -eq 2)) {
        throw 'unsafe MBR contents'
    }
}
function Set-VM($VM,$AutomaticStartAction) {
    Check ($VM.Id -eq $script:localVM.Id -and $AutomaticStartAction -eq 'Nothing' -and (Read-Phase) -eq 'holding') 'hold before changes'
    $script:localVM.AutomaticStartAction='Nothing'
    $script:events+='hold'
}
function Disconnect-VMNetworkAdapter($VMNetworkAdapter) {
    Check ($VMNetworkAdapter.Id -eq 'localnic' -and $script:localVM.AutomaticStartAction -eq 'Nothing') 'disconnect exact NIC'
    $script:adapter.SwitchName=''
    $script:adapter.SwitchId=[guid]::Empty
    $script:adapter.Connected=$false
    $script:events+='disconnect'
}
function Connect-VMNetworkAdapter($VMNetworkAdapter,$SwitchName) {
    Check ([IO.File]::Exists($identityFile)) 'backup identity exists before LAN'
    Check ($VMNetworkAdapter.Id -ceq 'localnic' -and $SwitchName -ceq 'Local' -and $script:localVM.State -eq 'Off') 'only local switch while stopped'
    Check ($script:localVM.AutomaticStartAction -eq 'Nothing' -and (Read-Phase) -eq 'connecting') 'autostart remains held'
    $script:adapter.SwitchName=$SwitchName
    $script:adapter.SwitchId=$script:config04.SwitchId
    $script:events+='reconnect'
}
function Remove-VMHardDiskDrive($VMHardDiskDrive) {
    Check ($VMHardDiskDrive.Id -eq 'drive1' -and !$script:adapter.Connected) 'detach registered disk only'
    $script:driveNow=$null
    if ($script:fault -eq 'autostart') { $script:taskState='Ready' }
    $script:events+='detach'
}
function ConvertTo-Argument($Value) { ConvertTo-Json -InputObject $Value -Compress }
function Invoke-Worker($Parameters) {
    $expected='restore --snapshot '+('ab'*32)
    if ($script:layout) { $expected+=' --larger '+$script:layout }
    Check (($Parameters -join ' ') -ceq $expected) 'only restore verified image with selected layout'
    $intent=Get-Content -LiteralPath $record -Encoding UTF8 -Raw | ConvertFrom-Json
    Check ($intent.Larger -ceq $script:layout) 'layout saved before write'
    Check (!$script:driveNow -and !$script:adapter.Connected -and $script:localVM.State -eq 'Off' -and (Read-Phase) -eq 'writing') 'offline isolated write only'
    Check ($env:EDGEBOX_WRITE_CONFIRM -ceq (('ab'*32)+':spare-serial')) 'specific write confirmation'
    $script:events+='write'
    if ($script:fault -eq 'write') { throw 'write failure' }
    $receipt=[pscustomobject]@{snapshot='ab'*32;digest='cd'*32;source=$script:sourceVM;spare=($env:EDGEBOX_SPARE | ConvertFrom-Json)}
    if ($script:ssd.PartitionStyle -eq 'MBR') {
        Check ($receipt.spare.MbrSignature -is [int64] -and $receipt.spare.MbrSignature -eq $script:ssd.Signature -and
            $intent.Spare.MbrSignature -eq $script:ssd.Signature) 'numeric MBR signature in plan and worker input'
        Check ($receipt.spare.MbrCode -ceq 'windows' -and $intent.Spare.MbrCode -ceq 'windows') 'boot code is bound to plan and worker input'
        if ($script:fault -eq 'bad-code-receipt') { $receipt.spare.MbrCode='zero' }
        if ($script:fault -eq 'bad-mbr-receipt') { $receipt.spare.MbrSignature=1 }
        if ($script:fault -eq 'stale-signature') { $script:ssd.Signature=[uint32]1 }
        if ($script:fault -eq 'stale-raw') { $script:ssd.PartitionStyle='RAW' }
    } else {
        Check (!$receipt.spare.PSObject.Properties['MbrSignature']) 'RAW has no signature'
        if ($script:fault -eq 'stale-mbr') { Set-EmptyMbr }
    }
    if ($script:layout) {
        $receipt | Add-Member -NotePropertyName 'larger' -NotePropertyValue $script:layout
        $receipt | Add-Member -NotePropertyName 'growth' -NotePropertyValue $script:geometry
        if ($script:fault -eq 'wrong-layout') { $receipt.larger='grow' }
    }
    if ($script:fault -eq 'receipt') { $receipt.digest='ee'*32 }
    Save-TestJson $done $receipt
}
function Update-Disk($UniqueId) {
    Check ($UniqueId -eq 'localssd' -and (Read-Phase) -eq 'readback') 'refresh after readback'
    if ($script:fault -eq 'still-mbr') { return }
    $script:ssd.PartitionStyle='GPT'
    $script:ssd.Guid=$script:sourceVM.DiskGuid
    $script:ssd.NumberOfPartitions=if ($script:geometry) { 2 } else { 1 }
    if ($script:fault -eq 'gpt') { $script:ssd.Guid=[guid]::NewGuid().ToString() }
    $script:events+='update'
}
function Test-PreparedGrowth {
    Check ($script:layout -ceq 'grow') 'growth dependency preflight only for grow'
    if ($script:fault -eq 'dependency') { throw 'growth dependency missing' }
}
function Invoke-FitPreparation($Plan,$Image) {
    Check ($Plan.Larger -ceq 'fit' -and $script:layout -ceq 'fit' -and $script:answers.Count -eq 2) 'FIT after both explicit confirmations'
    Check ($Image.header.source.Size -eq 8GB -and $Plan.Spare.Size -eq $script:ssd.Size) 'trial geometry'
    Check (!$script:events.Count -and $script:localVM.AutomaticStartAction -eq 'StartIfRunning' -and
        $script:adapter.Connected -and $script:driveNow.Id -eq 'drive1' -and ![IO.File]::Exists($record)) 'trial precedes every VM change'
    $script:events+='fit'
    if ($script:fault -eq 'fit-failed') { throw 'filesystem does not fit' }
    if ($script:fault -eq 'fit-change') { $script:ssd.SerialNumber='substituted' }
}
function Invoke-PreparedGrowth($Plan,$Image,$Receipt) {
    Check ($Plan.Larger -ceq 'grow' -and $Receipt.growth.verified -and (Read-Phase) -eq 'growing') 'verified layout before growing'
    Check (!$script:driveNow -and $script:localVM.State -eq 'Off' -and !$script:adapter.Connected) 'isolated and detached'
    Check ($Image.digest -eq $Plan.Digest -and $Image.header.source.Size -eq 8GB -and $Plan.Spare.Size -eq 24GB) 'distinct geometries'
    $script:events+='growth'
    if ($script:fault -eq 'linux') { throw 'growth failed' }
}
function Add-VMHardDiskDrive($VM,$DiskNumber,$ControllerNumber,$ControllerLocation,$ControllerType) {
    Check ($VM.Id -eq $script:localVM.Id -and $DiskNumber -eq 0 -and $ControllerNumber -eq 0 -and $ControllerLocation -eq 1 -and $ControllerType -eq 'SCSI') 'preserve SCSI slot'
    $script:driveNow=[pscustomobject]@{Id='drive2';ControllerNumber=0;ControllerLocation=1;ControllerType='SCSI';DiskNumber=0}
    $script:events+='reattach'
}
function Set-VMFirmware($VM,$FirstBootDevice) {
    Check ($VM.Id -eq $script:localVM.Id -and $FirstBootDevice.Id -eq 'drive2') 'boot restored disk only'
    $script:events+='firmware'
}
function Start-VM($VM) {
    Check ($VM.Id -eq $script:localVM.Id -and !$script:adapter.Connected -and $script:driveNow.Id -eq 'drive2' -and (Read-Phase) -eq 'starting') 'isolated boot after receipt'
    $script:localVM.State='Running'
    if ($script:adapter.DynamicMacAddressEnabled) { $script:adapter.MacAddress='020304050607' }
    $script:events+='start'
}
function Start-Process { $script:events+='viewer' }
function Wait-PortableGuest($Trial) {
    Check ($Trial.VMId -eq $script:localVM.Id) 'verify local heartbeat'
    $script:events+='heartbeat'
}
try {
    Check ($project -ceq (Join-Path ([IO.Path]::GetTempPath()) ('EdgeBoxPrepared-'+$testId)) -and
        !(Test-Path -LiteralPath $root)) 'unique temporary project only'
    $null=[IO.Directory]::CreateDirectory($store)
    $null=[IO.Directory]::CreateDirectory($setupFolder)
    foreach ($dir in $registrationDirs) { $null=[IO.Directory]::CreateDirectory($dir) }
    foreach ($case in 'no-vm','online','wrong-id','partitioned','gpt','unsigned','wrong-number') {
        Reset-Fixture
        $Action='PreparedCandidates'
        $pattern='専用 SSD'
        switch ($case) {
            'no-vm' { $fault=$case; $pattern='識別情報' }
            'online' { $ssd.IsOffline=$false; $pattern='オフライン' }
            'wrong-id' { $ssd.UniqueId='other' }
            'partitioned' { Set-EmptyMbr; $ssd.NumberOfPartitions=1; $pattern='区画 1 件' }
            'gpt' { $ssd.PartitionStyle='GPT'; $pattern='GPT' }
            'unsigned' { Set-EmptyMbr; $ssd.Signature=[uint32]0; $pattern='MBR 署名' }
            'wrong-number' { $Action='PreparedRestore'; $DiskNumber=2; $pattern='番号' }
        }
        Reject { Invoke-PreparedRecovery } $pattern
        Check (!$verifications -and !$events.Count -and !$mbrChecks -and ![IO.File]::Exists($record)) "reject $case before streaming"
    }
    Reset-Fixture
    $fault='swapped-during-verify'
    Reject { Invoke-PreparedRecovery } '専用 SSD'
    Check ($verifications -eq 1 -and !$events.Count -and ![IO.File]::Exists($record)) 'never trust the early check after streaming'
    Reset-Fixture
    $Action='PreparedCandidates'
    Invoke-PreparedRecovery
    Check ($verifications -eq 1 -and $rawChecks -eq 1 -and !$events.Count -and ![IO.File]::Exists($record)) 'no change on inspection'
    Reject { Get-SpareCandidate -Source $sourceVM -NewHost } '同じ名前'
    $Action='PreparedRestore'
    $diskSelected=$false
    Reject { Invoke-PreparedRecovery } '番号'
    $diskSelected=$true
    $DiskNumber=2
    Reject { Invoke-PreparedRecovery } '番号'
    Reset-Fixture
    Set-EmptyMbr
    $Action='PreparedCandidates'
    Invoke-PreparedRecovery
    Check ($mbrChecks -eq 1 -and !$events.Count -and ![IO.File]::Exists($record)) 'inspect MBR without changing VM'
    $Action='PreparedRestore'
    Invoke-PreparedRecovery
    Check ($mbrChecks -eq 3 -and $answers.Count -eq 2 -and (Read-Phase) -eq 'ready' -and
        $ssd.PartitionStyle -eq 'GPT') 'recheck empty MBR after confirmation, accept cache only until refresh'
    $Action='PreparedBoot'
    Invoke-PreparedRecovery
    Check ((Read-Phase) -eq 'heartbeat' -and $mbrChecks -eq 3) 'verified GPT after MBR restore'
    Set-FitFixture 6GB
    Set-EmptyMbr
    Invoke-PreparedRecovery
    Check ($mbrChecks -eq 2 -and (Read-Phase) -eq 'ready') 'MBR available on step 04 FIT path'
    Reset-Fixture
    Set-EmptyMbr
    $fault='no-vm'
    Reject { Get-SpareCandidate -Source $sourceVM -NewHost } '未初期化'
    $fault=''
    $localVM.Id=$sourceVM.VMId
    $localVM.AutomaticStartAction='Nothing'
    $driveNow=$null
    Reject { Get-SpareCandidate -Source $sourceVM } '未初期化'
    foreach ($case in 'zero','max','invalid','partitioned','hidden-part','other-id','bad-mbr','late-mbr','changed-mbr','to-raw','to-mbr','no-erase') {
        Reset-Fixture
        if ($case -ne 'to-mbr') { Set-EmptyMbr }
        $fault=$case
        $pattern='専用 SSD'
        switch ($case) {
            'zero' { $ssd.Signature=[uint32]0 }
            'max' { $ssd.Signature=[uint32]::MaxValue }
            'invalid' { $ssd.Signature='123' }
            'partitioned' { $ssd.NumberOfPartitions=1 }
            'other-id' { $ssd.UniqueId='other' }
            'bad-mbr' { $Action='PreparedCandidates'; $pattern='unsafe MBR' }
            'late-mbr' { $pattern='unsafe MBR' }
            'no-erase' { $answers.Clear(); $answers.Enqueue('PREPARE'); $answers.Enqueue('NO'); $pattern='入力' }
        }
        Reject { Invoke-PreparedRecovery } $pattern
        Check (!$events.Count -and ![IO.File]::Exists($record)) "no changes on $case"
    }
    foreach ($case in 'stale-signature','stale-raw','stale-mbr','still-mbr','bad-mbr-receipt','bad-code-receipt') {
        Reset-Fixture
        if ($case -ne 'stale-mbr') { Set-EmptyMbr }
        $fault=$case
        $pattern=if ($case -in 'bad-mbr-receipt','bad-code-receipt') { 'MBR 署名' } else { '専用 SSD' }
        Reject { Invoke-PreparedRecovery } $pattern
        Check (!$driveNow -and !$adapter.Connected -and $events[-1] -eq 'write') "stay isolated on $case"
    }
    foreach ($candidate in $identities) {
        Reset-Fixture
        $registration.SerialNumber='other'
        Save-TestJson $candidate $registration
        $before=[IO.File]::ReadAllText($candidate)
        Reject { Invoke-PreparedRecovery } '既存のバックアップ対象'
        Check (!$events.Count -and [IO.File]::ReadAllText($candidate) -ceq $before) 'conflicting registration unchanged before hold'
    }
    foreach ($case in 'badimage','other','clone','extranIC','substitution','task','running','source','mbr','wrongDisk','cancel','bad-raw','late-raw') {
        Reset-Fixture
        $fault=$case
        $pattern=switch ($case) {
            'badimage' { 'invalid image' }
            'bad-raw' { $Action='PreparedCandidates'; 'unsafe RAW contents' }
            'late-raw' { 'unsafe RAW contents' }
            'other' { '専用 SSD' }
            'clone' { '識別情報' }
            'extranIC' { 'ネットワークアダプターが 1 つだけ' }
            'substitution' { 'SerialNumber' }
            'task' { $taskState='Ready'; 'タスク' }
            'running' { $localVM.State='Running'; '識別情報' }
            'source' { $sourceVM.VMId=$localVM.Id; '別の EdgeBox' }
            'mbr' { $ssd.PartitionStyle='MBR'; '未初期化' }
            'wrongDisk' { $ssd.UniqueId='not04'; '専用 SSD' }
            'cancel' { $answers.Clear(); $answers.Enqueue('NO'); '入力' }
        }
        Reject { Invoke-PreparedRecovery } $pattern
        Check (!$events.Count -and ![IO.File]::Exists($record)) "no changes on $case"
    }
    foreach ($case in 'autostart','write','receipt','gpt','late-memory') {
        Reset-Fixture
        $fault=$case
        $pattern=switch ($case) {
            'autostart' { 'タスク' }
            'write' { 'write failure' }
            'receipt' { '復元記録' }
            'gpt' { '専用 SSD' }
            'late-memory' { 'not enough memory' }
        }
        Reject { Invoke-PreparedRecovery } $pattern
        Check ($localVM.AutomaticStartAction -eq 'Nothing' -and !$adapter.Connected -and !$driveNow -and $localVM.State -eq 'Off') "safe hold on $case"
        Check ($env:EDGEBOX_SPARE -eq 'before' -and $env:EDGEBOX_WRITE_CONFIRM -eq 'prior') 'restore env'
        if ($case -in 'autostart','late-memory') { Check ('write' -notin $events) 'late change prevents write' }
        $Action='PreparedBoot'
        Reject { Invoke-PreparedRecovery } '未完了'
    }
    Reset-Fixture
    Save-TestJson $identities[1] $registration
    $legacy=[IO.File]::ReadAllText($identities[1])
    Invoke-PreparedRecovery
    Check (($events -join ',') -eq 'hold,disconnect,detach,write,update,reattach,firmware' -and (Read-Phase) -eq 'ready') 'restore with no boot'
    Reject { Invoke-PreparedRecovery } '再度上書き'
    $Action='PreparedReconnect'
    Reject { Invoke-PreparedRecovery } '応答'
    $Action='PreparedBoot'
    $Snapshot='ff'*32
    Reject { Invoke-PreparedRecovery } '保存 ID'
    $Snapshot=''
    $driveNow.Id='changed'
    Reject { Invoke-PreparedRecovery } '接続登録'
    $driveNow.Id='drive2'
    $fault='lan'
    Reject { Invoke-PreparedRecovery } '隔離'
    Check ('start' -notin $events) 'no network boot'
    $adapter.Connected=$false
    $fault='boot-memory'
    $answers.Enqueue('SOURCEOFF')
    $answers.Enqueue('BOOT')
    Reject { Invoke-PreparedRecovery } 'not enough memory'
    Check ('start' -notin $events) 'no boot when local memory is low'
    $fault=''
    $answers.Enqueue('SOURCEOFF')
    $answers.Enqueue('BOOT')
    Invoke-PreparedRecovery
    Check (($events -join ',') -like '*,firmware,start,viewer,heartbeat' -and (Read-Phase) -eq 'heartbeat') 'heartbeat'
    Check (!$adapter.Connected -and $localVM.AutomaticStartAction -eq 'Nothing' -and $adapter.DynamicMacAddressEnabled) 'no LAN, autostart or MAC change'
    Reject { Invoke-PreparedRecovery } '起動済み'
    $Action='PreparedReconnect'
    Reject { Invoke-PreparedRecovery } 'Off'
    $localVM.State='Off'
    $adapter.MacAddress='020304050608'
    Reject { Invoke-PreparedRecovery } 'アドレス'
    $adapter.MacAddress='020304050607'
    $fault='rename'
    Reject { Invoke-PreparedRecovery } '外部スイッチ'
    $fault='late-switch'
    $answers.Enqueue('SOURCEOFF')
    $answers.Enqueue('CONNECT')
    Reject { Invoke-PreparedRecovery } '外部スイッチ'
    Check ((Read-Phase) -eq 'heartbeat' -and !$adapter.SwitchName) 'no reconnect on switch change'
    $fault=''
    $answers.Enqueue('SOURCEOFF')
    $answers.Enqueue('NO')
    Reject { Invoke-PreparedRecovery } '入力'
    Check (![IO.File]::Exists($identityFile)) 'registration deferred until explicit reconnect'
    $fault='late-conflict'
    $answers.Enqueue('SOURCEOFF')
    $answers.Enqueue('CONNECT')
    Reject { Invoke-PreparedRecovery } '既存のバックアップ対象'
    Check (![IO.File]::Exists($identityFile) -and !$adapter.SwitchName) 'do not register or connect after late conflict'
    [IO.File]::Delete($identities[2])
    $fault=''
    $answers.Enqueue('SOURCEOFF')
    $answers.Enqueue('CONNECT')
    Invoke-PreparedRecovery
    Check ($events[-1] -eq 'reconnect' -and (Read-Phase) -eq 'connected') 'reconnect once, after isolation and shutdown'
    Check ($localVM.AutomaticStartAction -eq 'Nothing' -and $localVM.State -eq 'Off' -and $adapter.SwitchId -eq $config04.SwitchId) 'stopped after reconnect'
    Check ([IO.File]::ReadAllText($identities[1]) -ceq $legacy) 'matching legacy registration unchanged'
    $published=Get-Content -LiteralPath $identityFile -Encoding UTF8 -Raw | ConvertFrom-Json
    Check ($published.SchemaVersion -eq 1 -and $published.UniqueId -ceq 'localssd' -and
        $published.SerialNumber -ceq 'spare-serial' -and $published.Size -eq 8GB) 'publish restored SSD, never source'
    $registration.Extra='keep'
    Save-TestJson $identityFile $registration
    $unchanged=[IO.File]::ReadAllText($identityFile)
    Assert-PreparedIdentity $ssd -Register
    Check ([IO.File]::ReadAllText($identityFile) -ceq $unchanged) 'matching local registration never replaced'
    Reject { Invoke-PreparedRecovery } '応答'
    foreach ($mode in 'keep-local','opt-in','cancel','same-vm-mac','same-host-mac','tamper','set-not-applied','lan','multi','dynamic','preconfigured') {
        Reset-Fixture
        $savedNic=[pscustomobject]@{DynamicMacAddressEnabled=$false;MacAddress='020304050608'}
        $sourceVM.Networks=@($savedNic)
        if ($mode -eq 'multi') { $sourceVM.Networks=@($savedNic,$savedNic) }
        if ($mode -eq 'dynamic') { $savedNic.DynamicMacAddressEnabled=$true }
        if ($mode -eq 'preconfigured') { $adapter.DynamicMacAddressEnabled=$false; $adapter.MacAddress='020304050609' }
        Invoke-PreparedRecovery
        $Action='PreparedBoot'
        $answers.Clear()
        $answers.Enqueue('SOURCEOFF')
        if ($mode -ne 'keep-local') { $answers.Enqueue('STATIC') }
        $answers.Enqueue($(if ($mode -eq 'cancel') { 'cancel' } else { 'BOOT' }))
        $fault=$mode
        if ($mode -eq 'tamper') {
            $changed=Get-Content -LiteralPath $done -Raw -Encoding UTF8 | ConvertFrom-Json
            $changed.source.Networks[0].MacAddress='020304050609'
            Save-TestJson $done $changed
        }
        if ($mode -eq 'keep-local') {
            Invoke-PreparedRecovery
            Check ($adapter.DynamicMacAddressEnabled -and 'static' -notin $events) 'BOOT keeps the local address'
        } elseif ($mode -eq 'opt-in') {
            Invoke-PreparedRecovery
            $savedPlan=Get-Content -LiteralPath $record -Raw -Encoding UTF8 | ConvertFrom-Json
            Check ($savedPlan.RecoveredStaticAdapter -and $savedPlan.BootAddress -ceq $savedNic.MacAddress -and
                !$adapter.Connected -and !$adapter.DynamicMacAddressEnabled -and (Read-Phase) -ceq 'heartbeat') 'opt-in isolated boot'
            $Action='PreparedReconnect'
            $localVM.State='Off'
            $savedNic.MacAddress='02030405060A'
            Reject { Invoke-PreparedRecovery } '固定 MAC'
            $savedNic.MacAddress='020304050608'
            $answers.Enqueue('SOURCEOFF')
            $answers.Enqueue('CONNECT')
            Invoke-PreparedRecovery
            Check ($adapter.SwitchId -eq $config04.SwitchId -and $adapter.MacAddress -ceq $savedNic.MacAddress -and
                $localVM.State -eq 'Off') 'separate reconnect to registered local switch retains the verified address'
        } else {
            Reject { Invoke-PreparedRecovery } '入力|固定 MAC|隔離|Dynamic'
            Check ('start' -notin $events -and ($mode -eq 'set-not-applied' -or 'static' -notin $events)) 'unsafe NIC change or boot'
        }
    }
    Set-LargerFixture 'KEEP'
    $Action='PreparedCandidates'
    Invoke-PreparedRecovery
    Check (!$events.Count -and $answers.Count -eq 5) 'inspect larger SSD without prompts or writes'
    $ssd.Size=7GB
    Invoke-PreparedRecovery
    Check (!$events.Count -and $answers.Count -eq 5) 'smaller candidate with no trial or writes'
    $ssd.Size=2GB
    Reject { Invoke-PreparedRecovery } '固定領域'
    $ssd.Size=2GB+512MB+16KB+512
    Reject { Invoke-PreparedRecovery } '使用量'
    $ssd.Size=2GB+513MB+16KB+512
    Invoke-PreparedRecovery
    Check (!$events.Count -and $answers.Count -eq 5) 'preflight allows a trial just above used bytes, without guaranteeing shrinkability'
    $fault='short-fs'
    Reject { Invoke-PreparedRecovery } '固定領域'
    $fault=''
    $ssd.Size=7GB+1
    Reject { Invoke-PreparedRecovery } '専用 SSD'
    $ssd.Size=24GB
    $ssd.LogicalSectorSize=4096
    Reject { Invoke-PreparedRecovery } '専用 SSD'
    $ssd.LogicalSectorSize=512
    $ssd.PartitionStyle='GPT'
    Reject { Invoke-PreparedRecovery } '専用 SSD'
    $ssd.PartitionStyle='RAW'
    $localVM.Name='Other'
    $driveNow=$null
    Reject { Get-SpareCandidate -Source $sourceVM -NewHost } '同一バイト数'
    $ssd.Size=7GB
    Reject { Get-SpareCandidate -Source $sourceVM -NewHost } '同一バイト数'
    $localVM.Name='EdgeBox'
    $localVM.Id=$sourceVM.VMId
    $localVM.AutomaticStartAction='Nothing'
    Reject { Get-SpareCandidate -Source $sourceVM } '同一バイト数'
    $ssd.Size=24GB
    Reject { Get-SpareCandidate -Source $sourceVM } '同一バイト数'
    Set-LargerFixture 'NO'
    Reject { Invoke-PreparedRecovery } '選択されなかった'
    Set-LargerFixture 'GROW'
    $ssd.Size=23GB
    Reject { Invoke-PreparedRecovery } '16 GiB'
    Check (!$events.Count) 'growth minimum before changes'
    Set-LargerFixture 'GROW'
    $fault='dependency'
    Reject { Invoke-PreparedRecovery } 'dependency'
    Check (!$events.Count -and ![IO.File]::Exists($record)) 'missing dependency before hold'
    Set-LargerFixture 'KEEP'
    $fault='wrong-layout'
    Reject { Invoke-PreparedRecovery } '復元方法'
    Check (!$driveNow -and 'growth' -notin $events) 'wrong receipt remains detached'
    Set-LargerFixture 'KEEP'
    Invoke-PreparedRecovery
    Check ((Read-Phase) -ceq 'ready' -and 'growth' -notin $events) 'keep layout without Linux guest'
    $Action='PreparedBoot'
    Invoke-PreparedRecovery
    Check ((Read-Phase) -ceq 'heartbeat') 'keep isolated boot'
    Set-LargerFixture 'GROW'
    $geometry.verified=$false
    Reject { Invoke-PreparedRecovery } '拡張記録'
    Check ('growth' -notin $events -and !$driveNow) 'no growth on invalid receipt'
    Set-LargerFixture 'GROW'
    $fault='bad-offset'
    Reject { Invoke-PreparedRecovery } 'GPT'
    Check ('growth' -notin $events -and !$driveNow) 'compare partition offsets before growth'
    Set-LargerFixture 'GROW'
    $fault='linux'
    Reject { Invoke-PreparedRecovery } 'growth failed'
    Check (!$driveNow -and (Read-Phase) -ceq 'growing' -and $events[-1] -eq 'growth') 'hold on interrupted Linux stage'
    $Action='PreparedBoot'
    Reject { Invoke-PreparedRecovery } '未完了'
    $Action='PreparedCandidates'
    Invoke-PreparedRecovery
    $Action='PreparedRestore'
    $fault=''
    $validReceipt=Get-Content -LiteralPath $done -Raw -Encoding UTF8 | ConvertFrom-Json
    $badReceipt=Get-Content -LiteralPath $done -Raw -Encoding UTF8 | ConvertFrom-Json
    $badReceipt.growth.fsUuid=[guid]::NewGuid().ToString()
    Save-TestJson $done $badReceipt
    Reject { Invoke-PreparedRecovery } '拡張記録'
    Save-TestJson $done $validReceipt
    $DiskNumber=1
    Reject { Invoke-PreparedRecovery } '番号'
    $DiskNumber=0
    $answers.Clear()
    $answers.Enqueue('NO')
    Reject { Invoke-PreparedRecovery } '入力'
    $answers.Enqueue('RESUME')
    $answers.Enqueue('SOURCEOFF')
    $answers.Enqueue('BOOT')
    Invoke-PreparedRecovery
    Check ((Read-Phase) -ceq 'ready' -and ($events -join ',') -ceq 'hold,disconnect,detach,write,update,growth,growth,reattach,firmware') 'resume without rewriting SSD'
    $Action='PreparedBoot'
    $fault='bad-offset'
    Reject { Invoke-PreparedRecovery } 'GPT'
    $fault=''
    $savedPlan=Get-Content -LiteralPath $record -Raw -Encoding UTF8 | ConvertFrom-Json
    $savedPlan.GrowthComplete=$false
    Save-TestJson $record $savedPlan
    Reject { Invoke-PreparedRecovery } '拡張完了'
    $savedPlan.GrowthComplete=$true
    Save-TestJson $record $savedPlan
    Invoke-PreparedRecovery
    Check ((Read-Phase) -ceq 'heartbeat' -and !$adapter.Connected) 'isolated boot after verified growth'
    $localVM.State='Off'
    $Action='PreparedReconnect'
    $answers.Enqueue('SOURCEOFF')
    $answers.Enqueue('CONNECT')
    Invoke-PreparedRecovery
    $published=Get-Content -LiteralPath $identityFile -Encoding UTF8 -Raw | ConvertFrom-Json
    Check ($published.Size -eq 24GB -and $localVM.State -eq 'Off') 'register actual larger size without starting'
    Set-LargerFixture 'KEEP'
    $ssd.Size=8GB+512
    Reject { Invoke-PreparedRecovery } '選択されなかった'
    Check (!$events.Count) 'no KEEP when GPT copies overlap'
    Set-LargerFixture 'KEEP'
    $ssd.Size=6GB
    Reject { Invoke-PreparedRecovery } '選択されなかった'
    Check (!$events.Count) 'no KEEP on a smaller disk'
    Set-FitFixture 6GB
    $answers.Clear()
    $answers.Enqueue('FIT')
    $answers.Enqueue('PREPARE')
    $answers.Enqueue('NO')
    Reject { Invoke-PreparedRecovery } '入力'
    Check (!$events.Count -and ![IO.File]::Exists($record)) 'no trial before ERASE'
    foreach ($case in 'fit-failed','fit-change') {
        Set-FitFixture 6GB
        $fault=$case
        $errorText=if ($case -eq 'fit-failed') { 'does not fit' } else { 'SerialNumber' }
        Reject { Invoke-PreparedRecovery } $errorText
        Check (($events -join ',') -ceq 'fit' -and ![IO.File]::Exists($record) -and ![IO.File]::Exists($done) -and
            $localVM.AutomaticStartAction -eq 'StartIfRunning' -and $adapter.Connected -and $driveNow.Id -eq 'drive1') 'trial failed without touching the target'
    }
    Set-FitFixture 6GB
    $geometry.fitVerified=$false
    Reject { Invoke-PreparedRecovery } 'FIT の検証'
    Check (!$driveNow -and 'reattach' -notin $events) 'unverified filesystem remains detached'
    Set-FitFixture 6GB
    $fault='bad-offset'
    Reject { Invoke-PreparedRecovery } 'GPT'
    Check (!$driveNow -and 'reattach' -notin $events) 'FIT checks Windows GPT before reattachment'
    foreach ($capacity in 6GB,8GB,(8GB+512),(8GB+4MB),24GB) {
        Set-FitFixture $capacity
        Invoke-PreparedRecovery
        Check (($events -join ',') -ceq 'fit,hold,disconnect,detach,write,update,reattach,firmware' -and
            (Read-Phase) -ceq 'ready') "verified FIT without a second Linux step for $capacity"
        $Action='PreparedBoot'
        Invoke-PreparedRecovery
        Check ((Read-Phase) -ceq 'heartbeat' -and !$adapter.Connected) "isolated FIT startup for $capacity"
        if ($capacity -eq 6GB) {
            $localVM.State='Off'
            $Action='PreparedReconnect'
            $answers.Enqueue('SOURCEOFF')
            $answers.Enqueue('CONNECT')
            Invoke-PreparedRecovery
            $published=Get-Content -LiteralPath $identityFile -Encoding UTF8 -Raw | ConvertFrom-Json
            Check ($published.Size -eq $capacity -and $localVM.State -eq 'Off') 'smaller SSD registered at its actual size'
        }
    }
    Set-FitFixture 6GB
    $sourceVM.LogicalSectorSize=4096
    $ssd.LogicalSectorSize=4096
    Invoke-PreparedRecovery
    Check ((Read-Phase) -ceq 'ready') 'FIT matches a pair of 4 KiB logical sector devices'
    "Prepared recovery tests passed ($checks assertions)."
} finally {
    $env:EDGEBOX_SPARE=$oldSpare
    $env:EDGEBOX_WRITE_CONFIRM=$oldConfirm
    foreach ($file in $record,$done,$settingsFile,(Join-Path $setupFolder 'setup.lock')) { [IO.File]::Delete($file) }
    foreach ($file in $identities) { [IO.File]::Delete($file) }
    foreach ($folder in ($registrationDirs+@((Join-Path $root 'console'),$store,$setupFolder,$root))) {
        if ([IO.Directory]::Exists($folder)) { [IO.Directory]::Delete($folder) }
    }
}
