#requires -Version 5.1
# Only marker files inside the unique temporary directory are real. Never
# import the recovery module dependencies, open a device or touch a real task.
$ErrorActionPreference='Stop'
$WarningPreference='SilentlyContinue'
$path=(Resolve-Path (Join-Path $PSScriptRoot '..\..\console\backup\recovery.ps1')).Path
$ast=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$null)
# Load the real predicate without importing any VM or disk commands.
$sparePath=Join-Path (Split-Path $path -Parent) 'spare.psm1'
$spareAst=[Management.Automation.Language.Parser]::ParseFile($sparePath,[ref]$null,[ref]$null)
$predicate=@($spareAst.EndBlock.Statements | Where-Object {
    $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Test-EdgeBoxPhysicalAttachment'
})
if ($predicate.Count -ne 1) { throw 'Missing physical attachment predicate' }
. ([scriptblock]::Create($predicate[0].Extent.Text))
$null=@{} | ConvertTo-Json | ConvertFrom-Json
$PSModuleAutoLoadingPreference='None'
$testId=[guid]::NewGuid().ToString('N')
$store=Join-Path ([IO.Path]::GetTempPath()) ('EdgeBoxRecoveryTests-'+$testId)
$project=$store
$lockName='Local\EdgeBoxRecoveryTests-'+$testId
$previousSpare=$env:EDGEBOX_SPARE
$previousConfirmation=$env:EDGEBOX_WRITE_CONFIRM
$checks=0
$sid='ad'*32
$hash='be'*32
$swapFile=Join-Path $store 'exchange.json'
$bootFile=Join-Path $store 'restored.json'
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [Management.Automation.Language.FunctionDefinitionAst]) {
        $body=$node.Extent.Text.Replace('$PSScriptRoot','$store').Replace('Global\EdgeBoxPhysicalBackup',$lockName)
        if ($node.Name -eq 'Invoke-Recovery' -and -not $body.Contains($lockName)) { throw 'Test lock was not isolated' }
        . ([scriptblock]::Create($body))
    } elseif ($node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$startupTasks') {
        . ([scriptblock]::Create($node.Extent.Text))
    }
}

function Check($Value,$Label) {
    if (-not $Value) { throw "Recovery test failed: $Label" }
    $script:checks++
}
function Clear-Fixture {
    foreach ($file in [IO.Directory]::GetFiles($store)) {
        if ([IO.Path]::GetFileName($file) -notmatch '^(exchange|restored)\.json(\.[a-z0-9-]+)?$') {
            throw 'Unknown file in temporary fixture'
        }
        [IO.File]::Delete($file)
    }
}
function Save-Fixture($File,$Object) {
    Check ($File -in $swapFile,$bootFile) 'temporary markers only'
    [IO.File]::WriteAllText($File,($Object | ConvertTo-Json -Depth 10),[Text.Encoding]::UTF8)
}
function Reset-Fixture([switch]$Ready) {
    Clear-Fixture
    $script:original=[pscustomobject]@{
        VMName='EdgeBox'; VMId='vm-A'; State='Running'; HostDir=$store; CpuPlan=@{Mode='full'}
        DiskGuid='gpt-A'; UniqueId='disk-A'; DiskNumber=0; SerialNumber='original'; Size=16384; LogicalSectorSize=512
        Generation=2; Controller=[pscustomobject]@{Type='SCSI';ControllerNumber=1;ControllerLocation=7}
        Networks=@([pscustomobject]@{DynamicMacAddressEnabled=$false;MacAddress='020000000001'})
    }
    $script:registered=$true
    $script:driveId='original-drive'
    $script:diskNo=0
    $script:otherDisks=@()
    $script:source=$original.PSObject.Copy()
    $script:source.State='Off'
    $script:automatic='StartIfRunning'
    $script:tasks=@(
        [pscustomobject]@{TaskName='CpuPartition-Boot';State='Ready'},
        [pscustomobject]@{TaskName='EdgeBox-Display-Kiosk';State='Disabled'},
        [pscustomobject]@{TaskName='EdgeBox-PhysicalBackup';State='Ready'},
        [pscustomobject]@{TaskName='Other';State='Ready'}
    )
    $script:spareDisk=[pscustomobject]@{
        Number=0; SerialNumber='spare'; UniqueId='disk-B'; Size=16384; Ready=$true; IsOffline=$true
    }
    $script:marker=[pscustomobject]@{
        Version=2;DriveId=$driveId;WriteStarted=$false
        Source=$original.PSObject.Copy(); Snapshot=$sid; Digest=$hash; Auto=$automatic
        Tasks=@('CpuPartition-Boot','EdgeBox-PhysicalBackup'); Phase='ready'; Created=[DateTime]::UtcNow.ToString('o')
    }
    $script:done=[pscustomobject]@{source=$source.PSObject.Copy(); snapshot=$sid; digest=$hash; spare=$spareDisk}
    $script:fault=''
    $script:listenerRequested=$false
    $script:listenerReads=0
    $script:reads=0
    $script:changes=@()
    $env:EDGEBOX_SPARE=$null
    $env:EDGEBOX_WRITE_CONFIRM=$null
    if ($Ready) {
        Save-Fixture $swapFile $marker
        $script:registered=$false
        $script:original.State='Off'
        $script:automatic='Nothing'
        $script:tasks[0].State=$script:tasks[2].State='Disabled'
    }
}
function Write-Host { }
function Out-Host { process {} }
function Read-Host($Prompt) {
    Check ($script:inputQueue.Count -gt 0) "unexpected confirmation $Prompt"
    $script:inputQueue.Dequeue()
}
function Import-Module($Name,$Scope,[switch]$Force) {
    Check ((Split-Path $Name -Leaf) -in 'spare.psm1','vm-shutdown.psm1','cpu-boot.psm1') 'known mock module'
}
function Move-Item($LiteralPath,$Destination) {
    Check ($LiteralPath -in $swapFile,$bootFile -and [IO.Path]::GetDirectoryName($Destination) -eq $store) 'move inside temp only'
    [IO.File]::Move($LiteralPath,$Destination)
}
function Get-VerifiedImage($Id) {
    Check ($Id -ceq $sid) 'verify exact selected generation'
    if ($script:fault -eq 'verify') { throw 'invalid image' }
    $script:verified=$true
    $digest=if ($script:fault -eq 'digest') { 'wrong' } else { $hash }
    [pscustomobject]@{digest=$digest;header=@{source=$script:source}}
}
function Get-BackupTarget($ProjectRoot) {
    if (!$script:registered) { throw 'disk is not attached' }
    $script:original.PSObject.Copy()
}
function Get-RegisteredBackupDisk($ProjectRoot) {
    Check ($ProjectRoot -eq $store) 'uses trusted registration'
    if ($script:fault -eq 'missing') { throw 'original disk missing' }
    [pscustomobject]@{
        Number=$script:diskNo;SerialNumber=$original.SerialNumber;UniqueId=$original.UniqueId;Guid=$original.DiskGuid
        Size=$original.Size;LogicalSectorSize=$original.LogicalSectorSize;PartitionStyle='GPT'
        IsOffline=($script:fault -ne 'online');IsBoot=$false;IsSystem=$false
    }
}
function Get-Disk {
    $item=Get-RegisteredBackupDisk $store
    if ($script:fault -eq 'replaceDisk') { $item.UniqueId='new' }
    $item
    $script:otherDisks
}
function Get-ScheduledTask($TaskPath) {
    Check ($TaskPath -eq '\') 'task folder'
    if ($script:listenerRequested) {
        $script:listenerReads++
        if ($script:listenerReads -eq 2) {
            switch ($script:fault) {
                'idle-listener' { $script:tasks[1].State='Ready' }
                'listener-disappears' { $script:tasks[1].State='Disabled' }
                'other-task-starts' { $script:tasks[0].State='Running' }
            }
        }
    }
    $script:tasks
}
function Stop-EdgeBoxShutdownListener($VMId) {
    Check ($VMId -ceq 'vm-A' -and $script:tasks[1].State -eq 'Running' -and !$script:listenerRequested) 'signal only the selected listener once'
    $script:listenerRequested=$true
    $script:changes+='listener'
    return $script:fault -ne 'no-listener'
}
function Disable-ScheduledTask($InputObject) {
    Check ($InputObject.TaskName -in $script:marker.Tasks) 'disable only active Edge Box tasks'
    Check ($InputObject.State -eq 'Ready') 'never disable a running task'
    $script:changes+='disable'
    if ($script:fault -ne 'disable') { $InputObject.State='Disabled' }
}
function Enable-ScheduledTask($TaskName,$TaskPath) {
    Check ($TaskName -in $script:marker.Tasks -and $TaskPath -eq '\') 'restore original tasks'
    $script:changes+='enable'
    foreach ($task in $script:tasks) { if ($task.TaskName -eq $TaskName) { $task.State='Ready' } }
}
function Get-VM($Id) {
    if ($PSBoundParameters.ContainsKey('Id')) { Check ($Id -eq 'vm-A') 'query selected VM only' }
    $vm=[pscustomobject]@{Id='vm-A';Name='EdgeBox';State=$original.State;Generation=2;AutomaticStartAction=$script:automatic}
    if ($script:fault -eq 'vm-id') { $vm.Id='wrong' }
    if ($script:fault -eq 'vm-generation') { $vm.Generation=1 }
    $vm
    if ($script:fault -eq 'isolated') { [pscustomobject]@{Id='vm-test';Name='EdgeBox-Isolated-abc'} }
    if ($script:fault -eq 'owned') { [pscustomobject]@{Id='vm-B';Name='Other'} }
    if ($script:fault -eq 'duplicate') { $vm.PSObject.Copy() }
}
function Get-VMHardDiskDrive($VM) {
    if ($VM.Id -eq 'vm-B') { [pscustomobject]@{DiskNumber=$script:diskNo}; return }
    Check ($VM.Id -eq 'vm-A') 'look up original VM disk only'
    if (!$script:registered) { return }
    $drive=[pscustomobject]@{
        Id=$script:driveId;DiskNumber=$script:diskNo;ControllerType='SCSI';ControllerNumber=1;ControllerLocation=7;Path=$null
    }
    if ($script:fault -eq 'changed-slot') { $drive.ControllerLocation=4 }
    if ($script:fault -eq 'virtual') { $drive.Path='unrelated.vhdx' }
    if ($script:fault -eq 'label') { $drive.Path="ディスク $script:diskNo 12.50 GB バス 2 LUN 3 ターゲット 4" }
    if ($script:fault -eq 'wrong-label') { $drive.Path='ディスク 7 12.50 GB バス 2 LUN 3 ターゲット 4' }
    if ($script:fault -eq 'wrong-registration' -and $original.State -eq 'Off') { $drive.Id='changed' }
    $drive
    if ($script:fault -eq 'second-drive') { $drive.PSObject.Copy() }
}
function Remove-VMHardDiskDrive($VMHardDiskDrive) {
    $record=Get-Content -LiteralPath $swapFile -Raw | ConvertFrom-Json
    Check ($record.Phase -eq 'detaching' -and !$record.WriteStarted -and $record.DriveId -eq $VMHardDiskDrive.Id) 'record before detach'
    Check ($registered -and $VMHardDiskDrive.DiskNumber -eq $script:diskNo -and $VMHardDiskDrive.ControllerLocation -eq 7) 'detach only exact drive'
    Check ($original.State -eq 'Off' -and $automatic -eq 'Nothing' -and $tasks[0].State -eq 'Disabled') 'detach after hold'
    $script:changes+='detach'
    if ($script:fault -ne 'detach') { $script:registered=$false }
    if ($script:fault -eq 'interrupted-detach') { throw 'detached before crash' }
}
function Add-VMHardDiskDrive($VM,$DiskNumber,$ControllerType,$ControllerNumber,$ControllerLocation) {
    $record=Get-Content -LiteralPath $swapFile -Raw | ConvertFrom-Json
    Check ($record.Phase -eq 'reconnecting' -and !$record.WriteStarted) 'record before attach'
    Check (!$registered -and $VM.Id -eq 'vm-A' -and $VM.State -eq 'Off' -and $automatic -eq 'Nothing') 'attach only to empty held VM'
    Check ($DiskNumber -eq $script:diskNo -and $ControllerType -eq 'SCSI' -and $ControllerNumber -eq 1 -and $ControllerLocation -eq 7) 'reconnect current number at exact saved address'
    $script:changes+='attach'
    if ($script:fault -ne 'attach') { $script:registered=$true; $script:driveId='new-drive' }
    if ($script:fault -eq 'interrupted-attach') { throw 'attached before crash' }
}
function Set-VMFirmware($VM,$FirstBootDevice) {
    Check ($VM.Id -eq 'vm-A' -and $VM.State -eq 'Off' -and $registered -and $FirstBootDevice.Id -eq 'new-drive') 'boot from reconnected disk only'
    $script:changes+='firmware'
    if ($script:fault -eq 'firmware') { throw 'firmware rejected' }
}
function Set-VM($VM,$AutomaticStartAction) {
    Check ($VM.Id -eq 'vm-A' -and $AutomaticStartAction -in 'StartIfRunning','Nothing') 'auto-start only'
    $script:automatic=$AutomaticStartAction
    $script:changes+=$AutomaticStartAction
}
function Wait-EdgeBoxShutdown($VMName,$ExpectedVmId,$TimeoutSec) {
    Check ($VMName -eq 'EdgeBox' -and $ExpectedVmId -eq 'vm-A' -and $TimeoutSec -eq 180) 'shutdown bound to original VM'
    Check ((Get-Content -LiteralPath $swapFile -Raw | ConvertFrom-Json).Phase -eq 'preparing') 'hold written first'
    $script:changes+='shutdown'
    if ($script:fault -eq 'timeout') { throw 'shutdown timeout' }
    if ($script:fault -ne 'running') { $script:original.State='Off' }
}
function Invoke-EdgeBoxCpuPreparation($VMName) {
    Check ($VMName -eq 'EdgeBox' -and $original.State -eq 'Off') 'prepare stopped VM'
    $script:changes+='cpu'
    return $script:fault -ne 'cpu'
}
function Start-VM($VM) {
    Check ($registered -and $VM.Id -eq 'vm-A' -and $VM.State -eq 'Off' -and $script:changes[-1] -eq 'cpu') 'guarded resume'
    $script:changes+='start'
    if ($script:fault -ne 'start') { $script:original.State='Running' }
}
function Get-SpareCandidate($Source,$DiskNumber) {
    Check ($Source.UniqueId -eq 'disk-A') 'candidate excludes source'
    $script:reads++
    if ($PSBoundParameters.ContainsKey('DiskNumber')) {
        Check ($DiskNumber -eq 0 -and $spareDisk.Ready) 'recheck exact prepared candidate'
    }
    $candidateInfo=$spareDisk.PSObject.Copy()
    if ($script:fault -eq "replace$script:reads") { $candidateInfo.UniqueId='disk-C' }
    $candidateInfo
}
function Prepare-SpareCandidate($Source,$DiskNumber,$SerialNumber,$UniqueId) {
    Check ($DiskNumber -eq 0 -and $SerialNumber -eq 'spare' -and $UniqueId -eq 'disk-B') 'prepare confirmed spare'
    $script:changes+='prepare'
    $script:spareDisk.Ready=$true
}
function ConvertTo-Argument($Value) { $Value.UniqueId }
function Invoke-Worker($Parameters) {
    Check ((Get-Content -LiteralPath $swapFile -Raw | ConvertFrom-Json).WriteStarted) 'write marker before worker launch'
    Check (($Parameters -join ' ') -ceq "restore --snapshot $sid") 'restore verified snapshot only'
    Check ($env:EDGEBOX_SPARE -ceq 'disk-B' -and $env:EDGEBOX_WRITE_CONFIRM -ceq ($sid+':spare')) 'bound erase confirmation'
    Check ($script:reads -ge 3 -and -not [IO.File]::Exists($bootFile)) 'last recheck and no stale receipt'
    $script:changes+='write'
    if ($script:fault -eq 'write') { throw 'restore interrupted' }
    Save-Fixture $bootFile $done
}
function Start-SpareBootTest($Source,$DiskNumber,$SerialNumber,$UniqueId) {
    Check ($Source.VMId -eq 'vm-A' -and $DiskNumber -eq 0 -and $SerialNumber -ceq 'spare' -and $UniqueId -ceq 'disk-B') 'boot restored copy'
    Check ($script:verified -and $Source -eq $script:source -and $Source.Networks[0].MacAddress -ceq '020000000001') 'only newly verified image supplies adapter'
    $script:changes+='boot'
    if ($script:fault -eq 'boot') { throw 'boot rejected' }
    [pscustomobject]@{VMName='test-isolated'}
}
function Start-Process($FilePath,$ArgumentList) {
    Check ((Split-Path $FilePath -Leaf) -eq 'vmconnect.exe' -and ($ArgumentList -join ',') -eq 'localhost,test-isolated') 'only isolated VM console'
    $script:changes+='console'
}
function Run-Step($Action,[string[]]$Answers=@(),$Expected='', $Reject='',
                 [string]$Snapshot=$sid,[int]$DiskNumber=0,[switch]$NoDisk) {
    $diskSelected=-not $NoDisk
    $script:verified=$false
    $script:inputQueue=[Collections.Generic.Queue[string]]::new()
    foreach ($a in $Answers) { $script:inputQueue.Enqueue($a) }
    $script:changes=@()
    $script:reads=0
    $err=''
    try { Invoke-Recovery } catch { $err=$_.Exception.Message }
    if ($Reject) { Check ($err -match $Reject -and $err -notmatch 'test failed') "expected $Reject on $Action but saw '$err'" }
    else { Check (-not $err) "$Action returned '$err'" }
    Check ($script:inputQueue.Count -eq 0) "$Action confirmation skipped"
    Check (($script:changes -join ',') -ceq $Expected) "$Action changes [$script:changes] expected $Expected"
}

if (Test-Path -LiteralPath $store) { throw 'Unexpected test path' }
$null=[IO.Directory]::CreateDirectory($store)
try {
    $stopping='disable,disable,Nothing,shutdown'
    $holdDone="$stopping,detach"
    $resume='StartIfRunning,enable,enable'
    Reset-Fixture
    $busy = [Threading.Mutex]::new($true,$lockName)
    try { Run-Step PrepareSwap -Reject '実行中' } finally { $busy.ReleaseMutex(); $busy.Dispose() }
    Run-Step Restore -Reject '交換準備'
    Run-Step PrepareSwap 'hold' -Reject '入力'
    $original.State='Saved'
    Run-Step PrepareSwap -Reject '不確実'
    $original.State='Running'
    $tasks[0].State='Running'
    Run-Step PrepareSwap -Reject 'タスク'
    $tasks[1].State='Running'
    Run-Step PrepareSwap -Reject 'タスク'
    Reset-Fixture
    $tasks[1].State='Running'
    Run-Step PrepareSwap NO -Reject '入力'
    foreach ($errorMode in 'no-listener','listener-stays-busy','listener-disappears','other-task-starts') {
        Reset-Fixture
        $tasks[1].State='Running'
        $script:fault=$errorMode
        Run-Step PrepareSwap HOLD listener 'タスク'
        Check (-not [IO.File]::Exists($swapFile)) 'listener release failure must precede swap changes'
        if ($errorMode -eq 'no-listener') { Check ($script:listenerReads -eq 0) 'do not wait for an active display task' }
    }
    Reset-Fixture
    $tasks[1].State='Running'
    $script:marker.Tasks+='EdgeBox-Display-Kiosk'
    $script:fault='idle-listener'
    Run-Step PrepareSwap HOLD 'listener,disable,disable,disable,Nothing,shutdown,detach'
    Check ((Get-Content -LiteralPath $swapFile -Raw | ConvertFrom-Json).Tasks -contains 'EdgeBox-Display-Kiosk') 'restore the released task on cancellation'
    foreach ($key in 'VMId','VMName','DiskGuid','UniqueId','SerialNumber','Size','LogicalSectorSize') {
        Reset-Fixture
        $source.$key='changed'
        $expectedLabel = switch ($key) { 'VMId' { '登録 ID' } 'VMName' { '登録名' } default { $key } }
        Run-Step PrepareSwap -Reject $expectedLabel
    }
    Reset-Fixture
    $script:fault='label'
    Run-Step PrepareSwap HOLD $holdDone
    Check ((Get-Content -LiteralPath $swapFile -Raw | ConvertFrom-Json).Phase -eq 'ready') 'verified ready marker'
    Run-Step PrepareSwap -Reject '既に'
    Run-Step CancelSwap NO -Reject '入力'
    $script:diskNo=4
    Run-Step CancelSwap RESUME "attach,firmware,cpu,start,$resume"
    Check (-not [IO.File]::Exists($swapFile) -and $tasks[1].State -eq 'Disabled' -and $tasks[3].State -eq 'Ready') 'cancelled without changing unrelated tasks'
    Reset-Fixture
    $original.State='Off'
    Run-Step PrepareSwap HOLD $holdDone
    Run-Step CancelSwap RESUME "attach,firmware,$resume"
    Check ($original.State -eq 'Off') 'initially stopped stays stopped'
    foreach ($errorMode in 'running','timeout','disable') {
        Reset-Fixture
        $script:fault=$errorMode
        Run-Step PrepareSwap HOLD $stopping '中止|timeout'
        Run-Step Restore -Reject '完了していません'
    }
    foreach ($errorMode in 'changed-slot','virtual','second-drive','wrong-label') {
        Reset-Fixture
        $script:fault=$errorMode
        Run-Step PrepareSwap -Reject 'SCSI'
    }
    Reset-Fixture
    $script:fault='wrong-registration'
    Run-Step PrepareSwap HOLD $stopping '登録が変わった'
    Reset-Fixture
    $script:fault='detach'
    Run-Step PrepareSwap HOLD $holdDone '切り離しを確認'
    Run-Step CancelSwap RESUME "cpu,start,$resume"
    Reset-Fixture
    $script:fault='interrupted-detach'
    Run-Step PrepareSwap HOLD $holdDone 'detached before crash'
    Run-Step Restore -Reject '完了していません'
    $script:fault=''
    Run-Step CancelSwap RESUME "attach,firmware,cpu,start,$resume"
    foreach ($errorMode in 'vm-id','vm-generation','duplicate','missing','online','replaceDisk','owned','isolated') {
        Reset-Fixture -Ready
        $script:fault=$errorMode
        Run-Step CancelSwap -Reject '元の EdgeBox|missing|オフライン|接続が変わり|別のシステム|隔離試験'
    }
    foreach ($other in @([pscustomobject]@{Number=3;Size=16384;PartitionStyle='RAW'},
                        [pscustomobject]@{Number=4;Guid='gpt-A'},[pscustomobject]@{Number=5;SerialNumber='original'})) {
        Reset-Fixture -Ready
        $script:otherDisks=@($other)
        Run-Step CancelSwap -Reject '予備 SSD'
    }
    Reset-Fixture -Ready
    $script:registered=$true
    Run-Step Restore -Reject 'ディスク登録'
    Reset-Fixture -Ready
    $script:fault='attach'
    Run-Step CancelSwap RESUME attach '再接続を確認'
    Run-Step Restore -Reject '完了していません'
    $script:fault='interrupted-attach'
    Run-Step CancelSwap RESUME attach 'attached before crash'
    $script:fault='firmware'
    Run-Step CancelSwap RESUME firmware 'firmware rejected'
    $script:fault=''
    Run-Step CancelSwap RESUME "firmware,cpu,start,$resume"
    Reset-Fixture -Ready
    $original.UniqueId='disk-C'
    Run-Step CancelSwap -Reject 'UniqueId'
    Reset-Fixture -Ready
    $marker.Auto='unexpected'
    Save-Fixture $swapFile $marker
    Run-Step CancelSwap -Reject '不正'
    Reset-Fixture -Ready
    $marker.Tasks+=@('Other')
    Save-Fixture $swapFile $marker
    Run-Step CancelSwap -Reject '不正'
    Reset-Fixture -Ready
    $script:fault='cpu'
    Run-Step CancelSwap RESUME 'attach,firmware,cpu' 'CPU'
    $script:fault='start'
    Run-Step CancelSwap RESUME 'cpu,start' '復帰'
    Check ([IO.File]::Exists($swapFile)) 'failed cancel remains recoverable'

    Reset-Fixture -Ready
    Run-Step Candidates
    Run-Step Restore -Snapshot ('ff'*32) -Reject '保存ID'
    Run-Step Restore -DiskNumber 1 -Reject '番号'
    Run-Step Restore -NoDisk -Reject '番号'
    $marker.Digest='wrong'
    Save-Fixture $swapFile $marker
    Run-Step Restore -Reject '保存内容'
    Reset-Fixture -Ready
    $script:fault='verify'
    Run-Step Restore -Reject 'invalid image'
    $script:fault=''
    $spareDisk.Ready=$false
    Run-Step Restore NO -Reject '入力'
    Run-Step Restore @('PREPARE','ERASE original') prepare '入力'
    Check (!(Get-Content -LiteralPath $swapFile -Raw | ConvertFrom-Json).WriteStarted) 'aborting before write still recoverable'
    $script:fault='replace2'
    Run-Step Restore -Reject '予備SSDが変更'
    $script:fault='replace3'
    Run-Step Restore 'ERASE spare' -Reject '直前'
    Save-Fixture $bootFile $done
    $script:fault='write'
    Run-Step Restore 'ERASE spare' write 'interrupted'
    Check (-not [IO.File]::Exists($bootFile)) 'failed restore cannot reuse stale receipt'
    Run-Step CancelSwap -Reject '復元を開始'

    Reset-Fixture -Ready
    $spareDisk.Ready=$false
    Run-Step Restore @('PREPARE','ERASE spare') 'prepare,write'
    Run-Step CancelSwap -Reject '復元を開始'
    Run-Step BootTest NO -Reject '入力'
    $script:fault='verify'
    Run-Step BootTest -Reject 'invalid image'
    $script:fault='digest'
    Run-Step BootTest -Reject '保存内容'
    $script:fault=''
    $script:source.DiskGuid='other-gpt'
    Run-Step BootTest -Reject 'DiskGuid'
    $script:source.DiskGuid='gpt-A'
    # Neither a changed receipt nor an edited exchange record can choose a MAC.
    $done.source.Networks=@([pscustomobject]@{DynamicMacAddressEnabled=$false;MacAddress='020000000099'})
    Save-Fixture $bootFile $done
    $changed=Get-Content -LiteralPath $swapFile -Raw | ConvertFrom-Json
    $changed.Source.Networks=@([pscustomobject]@{DynamicMacAddressEnabled=$false;MacAddress='020000000098'})
    Save-Fixture $swapFile $changed
    $script:fault='boot'
    Run-Step BootTest BOOT boot 'boot rejected'
    $script:fault=''
    Run-Step BootTest BOOT 'boot,console'
    foreach ($field in 'digest','snapshot','source.VMId','source.UniqueId') {
        Reset-Fixture -Ready
        $marker.WriteStarted=$true
        Save-Fixture $swapFile $marker
        if ($field -like 'source.*') { $done.source.($field.Split('.')[1])='changed' }
        else { $done.$field='wrong' }
        Save-Fixture $bootFile $done
        Run-Step BootTest -Reject '完了記録'
    }
    "PASS recovery checks=$checks (mock task, VM, worker and disk operations)"
} finally {
    $env:EDGEBOX_SPARE=$previousSpare
    $env:EDGEBOX_WRITE_CONFIRM=$previousConfirmation
    Clear-Fixture
    [IO.Directory]::Delete($store)
}
