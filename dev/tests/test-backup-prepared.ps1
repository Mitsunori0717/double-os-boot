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
    $script:fault=''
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
        BusType='NVMe';MediaType='SSD';Guid=$null;PartitionStyle='RAW';NumberOfPartitions=0
    }
    $script:driveNow=[pscustomobject]@{Id='drive1';DiskNumber=0;ControllerType='SCSI';ControllerNumber=0;ControllerLocation=1}
    $script:config04=[pscustomobject]@{VMName='EdgeBox';VMId=$localVM.Id;DiskUniqueId='localssd';SwitchId=$adapter.SwitchId}
    $script:registration=[ordered]@{SchemaVersion=1;UniqueId='localssd';SerialNumber='spare-serial';Size=8GB}
    Save-TestJson $settingsFile $script:config04
    $env:EDGEBOX_SPARE='before'
    $env:EDGEBOX_WRITE_CONFIRM='prior'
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
    Check ($Id -ceq ('ab'*32)) 'snapshot verified'
    if ($script:fault -eq 'badimage') { throw 'invalid image' }
    [pscustomobject]@{digest='cd'*32;header=@{source=$script:sourceVM}}
}
function Get-VM {
    $script:localVM
    if ($script:fault -eq 'other') { [pscustomobject]@{Id='another';Name='Other'} }
    if ($script:fault -eq 'clone') { [pscustomobject]@{Id='another';Name='EdgeBox'} }
}
function Get-VMFirmware { [pscustomobject]@{SecureBoot='Off'} }
function Get-VMDvdDrive {}
function Get-VMNetworkAdapter($VM) {
    if ($VM.Id -eq $script:localVM.Id) { $script:adapter }
    if ($script:fault -eq 'extranIC') { [pscustomobject]@{Id='extra'} }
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
        $ExpectedSize -eq 8GB -and $script:project -ceq $script:root) 'normal backup resolves the test SSD'
    $script:ssd
}
function Get-Partition($DriveLetter) {
    [pscustomobject]@{DiskNumber=1;DriveLetter='C'}
    if (!$DriveLetter -and $script:ssd.NumberOfPartitions) { [pscustomobject]@{DiskNumber=0;DriveLetter=[char]0;AccessPaths=@()} }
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
    Check (($Parameters -join ' ') -eq ('restore --snapshot '+('ab'*32))) 'only restore verified image'
    Check (!$script:driveNow -and !$script:adapter.Connected -and $script:localVM.State -eq 'Off' -and (Read-Phase) -eq 'writing') 'offline isolated write only'
    Check ($env:EDGEBOX_WRITE_CONFIRM -ceq (('ab'*32)+':spare-serial')) 'specific write confirmation'
    $script:events+='write'
    if ($script:fault -eq 'write') { throw 'write failure' }
    $receipt=[pscustomobject]@{snapshot='ab'*32;digest='cd'*32;source=$script:sourceVM;spare=($env:EDGEBOX_SPARE | ConvertFrom-Json)}
    if ($script:fault -eq 'receipt') { $receipt.digest='ee'*32 }
    Save-TestJson $done $receipt
}
function Update-Disk($UniqueId) {
    Check ($UniqueId -eq 'localssd' -and (Read-Phase) -eq 'readback') 'refresh after readback'
    $script:ssd.PartitionStyle='GPT'
    $script:ssd.Guid=$script:sourceVM.DiskGuid
    $script:ssd.NumberOfPartitions=1
    if ($script:fault -eq 'gpt') { $script:ssd.Guid=[guid]::NewGuid().ToString() }
    $script:events+='update'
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
    $script:adapter.MacAddress='020304050607'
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
    Reset-Fixture
    $Action='PreparedCandidates'
    Invoke-PreparedRecovery
    Check (!$events.Count -and ![IO.File]::Exists($record)) 'no change on inspection'
    Reject { Get-SpareCandidate -Source $sourceVM -NewHost } '同じ名前'
    $Action='PreparedRestore'
    $diskSelected=$false
    Reject { Invoke-PreparedRecovery } '番号'
    $diskSelected=$true
    $DiskNumber=2
    Reject { Invoke-PreparedRecovery } '番号'
    foreach ($candidate in $identities) {
        Reset-Fixture
        $registration.SerialNumber='other'
        Save-TestJson $candidate $registration
        $before=[IO.File]::ReadAllText($candidate)
        Reject { Invoke-PreparedRecovery } '既存のバックアップ対象'
        Check (!$events.Count -and [IO.File]::ReadAllText($candidate) -ceq $before) 'conflicting registration unchanged before hold'
    }
    foreach ($case in 'badimage','other','clone','extranIC','substitution','task','running','source','mbr','wrongDisk','cancel') {
        Reset-Fixture
        $fault=$case
        $pattern=switch ($case) {
            'badimage' { 'invalid image' }
            'other' { '専用 SSD' }
            'clone' { '識別情報' }
            'extranIC' { '仮想 NIC' }
            'substitution' { 'SerialNumber' }
            'task' { $taskState='Ready'; 'タスク' }
            'running' { $localVM.State='Running'; '識別情報' }
            'source' { $sourceVM.VMId=$localVM.Id; '別の VM' }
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
