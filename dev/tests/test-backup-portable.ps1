#requires -Version 5.1
# No child process, device, task or VM. Only temporary receipt files are real.
$ErrorActionPreference='Stop'
$WarningPreference='SilentlyContinue'
$path=(Resolve-Path (Join-Path $PSScriptRoot '..\..\console\backup\portable.ps1')).Path
$parseErrors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$parseErrors)
if ($parseErrors.Count) { throw $parseErrors[0].Message }
$null=@{} | ConvertTo-Json | ConvertFrom-Json
$PSModuleAutoLoadingPreference='None'
$testId=[guid]::NewGuid().ToString('N')
$store=Join-Path ([IO.Path]::GetTempPath()) ('EdgeBoxPortableTests-'+$testId)
$lockName='Local\EdgeBoxPortableTests-'+$testId
$receiptFile=Join-Path $store 'restored.json'
$planFile=Join-Path $store 'portable.json'
$exchangeFile=Join-Path $store 'exchange.json'
$oldSpare=$env:EDGEBOX_SPARE
$oldConfirm=$env:EDGEBOX_WRITE_CONFIRM
$checks=0
$sid='ab'*32
$hash='cd'*32
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [Management.Automation.Language.FunctionDefinitionAst]) {
        $body=$node.Extent.Text.Replace('$PSScriptRoot','$store').Replace('Global\EdgeBoxPhysicalBackup',$lockName)
        if ($node.Name -eq 'Invoke-PortableRecovery' -and !$body.Contains($lockName)) { throw 'Test lock was not isolated' }
        . ([scriptblock]::Create($body))
    }
}
function Check($Value,$Label) {
    if (!$Value) { throw "Portable test failed: $Label" }
    $script:checks++
}
function Clear-Fixture {
    foreach ($path in [IO.Directory]::GetFiles($store)) {
        if ([IO.Path]::GetFileName($path) -notmatch '^(exchange|portable|restored)\.json(\.previous-[a-f0-9]{32})?$') {
            throw 'Unexpected test file'
        }
        [IO.File]::Delete($path)
    }
}
function Save-Fixture($Path,$Value) {
    Check ($Path -in $planFile,$receiptFile,$exchangeFile) 'temporary fixtures only'
    [IO.File]::WriteAllText($Path,($Value | ConvertTo-Json -Depth 8),[Text.Encoding]::UTF8)
}
function Reset-Fixture([switch]$Restored) {
    Clear-Fixture
    $script:src=[pscustomobject]@{
        VMId=[guid]::NewGuid().ToString();VMName='EdgeBox';DiskGuid=[guid]::NewGuid().ToString();State='Off'
        UniqueId='source';SerialNumber='source-serial';Size=8GB;LogicalSectorSize=512;Generation=2
        ProcessorCount=2;MemoryStartup=2GB
    }
    $script:disk=[pscustomobject]@{
        Number=0;SerialNumber='spare';UniqueId='replacement';FriendlyName='Test SSD';Size=8GB
        LogicalSectorSize=512;IsOffline=$true;Ready=$true
    }
    $script:intent=[pscustomobject]@{Version=1;NewHost=$true;Computer='NewPC';Snapshot=$sid;Digest=$hash;Spare=$disk.PSObject.Copy()}
    $script:receipt=[pscustomobject]@{snapshot=$sid;digest=$hash;source=$src.PSObject.Copy();spare=$disk.PSObject.Copy()}
    $script:bootVM=[pscustomobject]@{VMId=[guid]::NewGuid().ToString();VMName='EdgeBox-Isolated-'+$testId;State='Running';DiskNumber=0}
    $script:original=$null
    $script:fault=''
    $env:EDGEBOX_SPARE='prior-value'
    $env:EDGEBOX_WRITE_CONFIRM='prior-confirmation'
    if ($Restored) { Save-Fixture $planFile $intent; Save-Fixture $receiptFile $receipt }
}
function Import-Module($Name,$Scope,[switch]$DisableNameChecking,[switch]$Force) {
    Check ((Split-Path $Name -Leaf) -eq 'spare.psm1') 'only fake spare module'
}
function Write-Host { }
function Out-Host { process {} }
function Read-Host($Prompt) {
    Check ($script:answers.Count -gt 0) "unexpected prompt $Prompt"
    $script:answers.Dequeue()
}
function Test-Path($LiteralPath,$PathType) {
    if ($LiteralPath -eq (Join-Path $env:SystemRoot 'System32\vmconnect.exe')) { return $script:fault -ne 'no-viewer' }
    Check ($LiteralPath -in $planFile,$receiptFile,$exchangeFile) 'no real files probed'
    [IO.File]::Exists($LiteralPath)
}
function Get-CimInstance($ClassName) {
    if ($ClassName -eq 'Win32_ComputerSystem') {
        $script:hostReads++
        $cores=if ($script:fault -eq 'cpu') { 1 } else { 8 }
        [pscustomobject]@{NumberOfLogicalProcessors=$cores;Name='NewPC';HypervisorPresent=($script:fault -ne 'hypervisor')}
    } elseif ($ClassName -eq 'Win32_OperatingSystem') {
        $free=if ($script:fault -eq 'ram' -or ($script:fault -eq 'late-ram' -and $script:hostReads -gt 1)) { 512MB } else { 8GB }
        [pscustomobject]@{FreePhysicalMemory=$free/1KB}
    } else { throw 'Portable test failed: invalid CIM class' }
}
function Get-Service($Name) {
    Check ($Name -eq 'vmms') 'only require Hyper-V management service'
    if ($script:fault -ne 'vmms') { [pscustomobject]@{Status='Running'} }
}
function Get-VMHost { if ($script:fault -ne 'no-host') { [pscustomobject]@{Name='NewPC'} } }
function Get-VerifiedImage($Id) {
    Check ($Id -ceq $sid) 'verify selected snapshot'
    if ($script:fault -eq 'verify') { throw 'bad image' }
    $script:verified=$true
    [pscustomobject]@{digest=$hash;header=@{source=$script:src}}
}
function Get-SpareCandidate($Source,$DiskNumber,[switch]$NewHost) {
    Check ([bool]$NewHost -eq (!$script:original) -and $script:verified -and $Source.UniqueId -eq 'source') 'verified source and new host only'
    if ($script:fault -eq 'unsafe') { throw 'unsafe candidate' }
    if ($PSBoundParameters.ContainsKey('DiskNumber')) { Check ($DiskNumber -eq 0 -and $script:disk.IsOffline) 'recheck selected spare' }
    $script:reads++
    $copy=$script:disk.PSObject.Copy()
    if ($script:fault -eq "change$script:reads") { $copy.SerialNumber='other' }
    $copy
}
function Prepare-SpareCandidate($Source,$DiskNumber,$SerialNumber,$UniqueId,[switch]$NewHost) {
    Check ([bool]$NewHost -eq (!$script:original) -and $DiskNumber -eq 0 -and $SerialNumber -eq 'spare' -and $UniqueId -eq 'replacement') 'offline only chosen spare'
    $script:actions+='offline'
    $script:disk.IsOffline=$script:disk.Ready=$true
}
function ConvertTo-Argument($Value) { $Value.UniqueId }
function Invoke-Worker($Parameters) {
    Check ($script:verified -and ($Parameters -join ' ') -ceq "restore --snapshot $sid") 'restore selected image'
    Check ($env:EDGEBOX_SPARE -eq 'replacement' -and $env:EDGEBOX_WRITE_CONFIRM -ceq ($sid+':spare')) 'confirmed serial'
    Check ($script:reads -eq 3 -and $script:hostReads -eq 2) 'fresh checks before write'
    Check (![IO.File]::Exists($receiptFile) -and [IO.File]::Exists($planFile)) 'new record before writing, no stale receipt'
    $script:actions+='write'
    if ($script:fault -eq 'write') { throw 'interrupted write' }
    if ($script:fault -ne 'missing-receipt') { Save-Fixture $receiptFile $script:receipt }
}
function Start-SpareBootTest($Source,$DiskNumber,$SerialNumber,$UniqueId,[switch]$NewHost) {
    Check ([bool]$NewHost -eq (!$script:original) -and $script:verified -and $Source -eq $script:src -and $script:hostReads -eq 2) 'boot verified source on new host'
    Check ($DiskNumber -eq 0 -and $SerialNumber -ceq 'spare' -and $UniqueId -ceq 'replacement') 'boot restored disk'
    $script:actions+='boot'
    if ($script:fault -eq 'boot') { throw 'unsafe boot' }
    $script:bootVM
}
function Start-Process($FilePath,$ArgumentList) {
    Check ((Split-Path $FilePath -Leaf) -eq 'vmconnect.exe' -and ($ArgumentList -join ',') -ceq ('localhost,'+$bootVM.VMName)) 'only VMConnect for new VM'
    $script:actions+='viewer'
    if ($script:fault -eq 'viewer') { throw 'launch failed' }
}
function Get-VMHardDiskDrive($VM) {
    Check ($VM -eq $script:original) 'only check original VM'
    if ($script:fault -eq 'attached') { 'drive' }
}
function Get-VM($Id) {
    if (!$Id) {
        if ($script:original) { $script:original }
        return
    }
    Check ($Id -ceq $script:bootVM.VMId) 'only isolated VM heartbeat'
    $script:beats++
    $status=if ($script:fault -eq 'timeout' -or $script:beats -eq 1) { 'NoContact' } else { 'OkApplicationsUnknown' }
    $state=if ($script:fault -eq 'stopped') { 'Off' } else { 'Running' }
    [pscustomobject]@{Id=$Id;Name=$bootVM.VMName;State=$state;Heartbeat=$status}
}
function Start-Sleep($Seconds) { Check ($Seconds -eq 3) 'short heartbeat polling'; $script:waits++ }
function Run-Step($Action,[string[]]$Keys=@(),$Expected='',$Reject='',[string]$Snapshot=$sid,[int]$DiskNumber=0,[switch]$NoDisk) {
    $diskSelected=!$NoDisk
    $script:verified=$false
    $script:reads=$script:hostReads=$script:beats=$script:waits=0
    $script:actions=@()
    $script:answers=[Collections.Generic.Queue[string]]::new()
    foreach ($key in $Keys) { $script:answers.Enqueue($key) }
    $err=''
    try { Invoke-PortableRecovery } catch { $err=$_.Exception.Message }
    if ($Reject) { Check ($err -match $Reject -and $err -notmatch 'test failed|not recognized') "expected $Reject but saw [$err]" }
    else { Check (!$err) "$Action failed: $err" }
    Check ($script:answers.Count -eq 0) 'all requested confirmations'
    Check (($script:actions -join ',') -ceq $Expected) "$Action actions $script:actions, expected $Expected"
    Check ($env:EDGEBOX_SPARE -ceq 'prior-value' -and $env:EDGEBOX_WRITE_CONFIRM -ceq 'prior-confirmation') 'no leaked write confirmation'
}
if ([IO.Directory]::Exists($store)) { throw 'Unexpected fixture path' }
$null=[IO.Directory]::CreateDirectory($store)
try {
    $allow=@('NEWHOST','ERASE spare')
    $boot=@('SOURCEOFF','BOOT')
    Reset-Fixture
    $busy=[Threading.Mutex]::new($true,$lockName)
    try { Run-Step PortableCandidates -Reject '実行中' } finally { $busy.ReleaseMutex();$busy.Dispose() }
    Run-Step PortableCandidates
    $script:original=[pscustomobject]@{Id=$src.VMId;Name=$src.VMName;State='Running';Generation=2;AutomaticStartAction='Nothing'}
    Run-Step PortableCandidates -Reject '元 VM'
    $script:original.State='Off'
    $script:fault='attached'
    Run-Step PortableCandidates -Reject '元 VM'
    $script:fault=''
    $script:original.AutomaticStartAction='Start'
    Run-Step PortableCandidates -Reject '元 VM'
    $script:original.AutomaticStartAction='Nothing'
    Run-Step PortableCandidates
    Run-Step PortableRestore 'NEWHOST' -Reject '入力'
    Run-Step PortableRestore @('SAMEHOST','ERASE spare') 'write'
    Run-Step PortableBoot $boot 'boot,viewer'
    $script:original=$null
    Run-Step PortableBoot -Reject 'PC'
    Reset-Fixture
    Run-Step PortableCandidates -Snapshot 'x' -Reject '64'
    Run-Step PortableBoot -Reject '復元記録'
    Run-Step PortableRestore -DiskNumber 1 -Reject '番号'
    Run-Step PortableRestore -NoDisk -Reject '番号'
    Run-Step PortableRestore 'no' -Reject '入力'
    Run-Step PortableRestore @('NEWHOST','ERASE source-serial') -Reject '入力'
    Save-Fixture $exchangeFile @{}
    Run-Step PortableRestore -Reject '交換準備'
    foreach ($case in 'hypervisor','no-host','no-viewer','vmms','cpu','ram','unsafe','verify') {
        Reset-Fixture
        $script:fault=$case
        Run-Step PortableRestore -Reject 'Hyper-V|不足|unsafe candidate|bad image'
    }
    Reset-Fixture
    $script:src.State='Running'
    Run-Step PortableCandidates -Reject '停止'
    Reset-Fixture
    $script:disk.IsOffline=$script:disk.Ready=$false
    Run-Step PortableRestore @('NEWHOST','no') -Reject '入力'
    Run-Step PortableRestore @('NEWHOST','PREPARE','ERASE spare') 'offline,write'
    Run-Step PortableBoot 'no' -Reject '入力'
    Run-Step PortableBoot @('SOURCEOFF','no') -Reject '入力'
    Run-Step PortableBoot $boot 'boot,viewer' -Snapshot ''
    Check ($script:beats -eq 2 -and $script:waits -eq 1) 'wait for guest response'
    Run-Step PortableBoot -Snapshot ('ff'*32) -Reject '保存 ID'
    Reset-Fixture
    $script:fault='change2'
    Run-Step PortableRestore 'NEWHOST' -Reject '予備 SSD'
    $script:fault='change3'
    Run-Step PortableRestore $allow -Reject '予備 SSD'
    $script:fault='late-ram'
    Run-Step PortableRestore $allow -Reject '不足'
    Reset-Fixture -Restored
    $script:fault='write'
    Run-Step PortableRestore $allow write 'interrupted'
    Run-Step PortableBoot -Reject '完了記録'
    $script:fault='missing-receipt'
    Run-Step PortableRestore $allow write '完了記録'
    Reset-Fixture -Restored
    $script:intent.Computer='Another'
    Save-Fixture $planFile $intent
    Run-Step PortableBoot -Reject 'PC'
    foreach ($case in 'digest','snapshot','source','spare','offline') {
        Reset-Fixture -Restored
        switch ($case) {
            'source' { $script:receipt.source.VMId='other' }
            'spare' { $script:receipt.spare.UniqueId='other' }
            'offline' { $script:receipt.spare.IsOffline=$false }
            default { $script:receipt.$case='wrong' }
        }
        Save-Fixture $receiptFile $receipt
        Run-Step PortableBoot -Reject '一致|オフライン'
    }
    Reset-Fixture -Restored
    $script:fault='boot'
    Run-Step PortableBoot $boot boot 'unsafe boot'
    $script:fault='viewer'
    Run-Step PortableBoot $boot 'boot,viewer' 'VMConnect'
    $script:fault='stopped'
    Run-Step PortableBoot $boot 'boot,viewer' '稼働状態'
    $script:fault='timeout'
    Run-Step PortableBoot $boot 'boot,viewer' '180'
    Check ($script:waits -eq 60) 'bounded timeout'
    "PASS portable checks=$checks (mock host, command, VM and disk operations)"
} finally {
    $env:EDGEBOX_SPARE=$oldSpare
    $env:EDGEBOX_WRITE_CONFIRM=$oldConfirm
    Clear-Fixture
    [IO.Directory]::Delete($store)
}
