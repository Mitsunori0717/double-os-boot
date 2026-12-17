#requires -Version 5.1
# Call the real menu with scripted keystrokes. No child process, VM or task runs.
$ErrorActionPreference = 'Stop'
$path = Join-Path $PSScriptRoot '..\..\console\backup\console.ps1'
$ast = [Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$null)
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($node.Extent.Text.Replace('$PSScriptRoot',"'C:\BackupFixture'")))
    }
}
$program = 'Invoke-BackupStub'
$config = Join-Path ([IO.Path]::GetTempPath()) ('EdgeBox-menu-' + [guid]::NewGuid().ToString('N') + '.json')
$script:checks = 0
function Check($ok, $label) {
    if (-not $ok) { throw "Backup console test failed: $label" }
    $script:checks++
}
function Invoke-BackupStub {
    Check (($args[0..3] -join ' ') -ceq '-NoProfile -ExecutionPolicy Bypass -File') 'PowerShell command'
    $action = $args[6]
    $entry = if ($action -in 'Preview','Register','Status','Remove','Protect') { 'schedule.ps1' } else { 'edge-backup.ps1' }
    Check ((Split-Path $args[4] -Leaf) -eq $entry) 'routed to correct CLI'
    Check ($args[5] -eq '-Action' -and $args[7] -eq '-Config' -and $args[8] -eq $config) 'config argument'
    $script:record.Add(($action + ' ' + (($args | Select-Object -Skip 9) -join ' ')).Trim())
    if ($action -eq 'List') {
        '2026-01-01T00:00:00Z '+('ab'*32)
        '  verified: True'
    } elseif ($action -eq 'DbList' -and !$script:emptyDb) {
        '2026-01-01T00:00:00Z '+('cd'*32)
        '  verified: True'
        '2026-01-02T00:00:00Z '+('ef'*32)+'  '
    }
    $script:LASTEXITCODE = if ($action -eq $script:fail) { 1 } else { 0 }
}
function Write-Host($Object, $ForegroundColor) {
    $script:text.Add([string]$Object)
}
function Read-Host($Prompt) {
    if ($script:keys.Count -eq 0) { throw "Missing response for $Prompt" }
    $script:keys.Dequeue()
}
function Run-Menu($Inputs, [string]$Expected='', [string]$Failure='') {
    $script:record = [Collections.Generic.List[string]]::new()
    $script:text = [Collections.Generic.List[string]]::new()
    $script:keys = [Collections.Generic.Queue[string]]::new()
    foreach ($key in $Inputs) { $script:keys.Enqueue($key) }
    $script:keys.Enqueue('')
    $script:keys.Enqueue('q')
    $script:fail = $Failure
    $null = Start-BackupMenu
    $commands = $script:record -join ','
    Check ($script:keys.Count -eq 0) 'menu returns on Q'
    Check ($commands -ceq $Expected) "expected [$Expected] got [$commands] / $(($script:text | Where-Object {$_ -match 'failed|Error|Cannot|失敗|指定'}) -join ' ')"
    Check (-not (($script:text -join '') -match 'do-not-display')) 'settings redaction'
}
function Run-DbMenu($Inputs, [string]$Expected='', [string]$Failure='') {
    Run-Menu (@('d') + $Inputs + @('')) $Expected $Failure
    Check (($script:text -join '') -match 'アプリの復元は保証されません') 'DB recovery limitation visible'
}
try {
    $id = 'ab'*32
    Run-Menu @('1','C:\Backup data','1','Y') 'Init -Repository C:\Backup data -Mode Used'
    Run-Menu @('1','','2','Y') ("Init -Repository " + (Join-Path $HOME 'EdgeBox-Customer-Backups') + ' -Mode Full')
    Run-Menu @('1','..\other')
    Run-Menu @('1','C:\bad"name')
    Run-Menu @('2','','3','','5') 'Inspect,Preflight,List'
    Run-Menu @('4','1','BACKUP') 'Backup'
    Run-Menu @('4','2','BACKUP') 'Backup -AllowStop'
    Run-Menu @('4','2','')
    Run-Menu @('6',$id) "List,Verify -Snapshot $id"
    Run-Menu @('6','1') "List,Verify -Snapshot $id"
    Run-Menu @('6','123') 'List'
    Run-Menu @('V','Y') 'Check'
    Run-Menu @('V','')
    Run-Menu @('7',$id,'SWAP') "List,PrepareSwap -Snapshot $id"
    Run-Menu @('7',$id,'') 'List'
    Run-Menu @('8',$id) "List,Candidates -Snapshot $id"
    Run-Menu @('9',$id,'0','RESTORE') "List,Candidates -Snapshot $id,Restore -Snapshot $id -DiskNumber 0"
    Run-Menu @('9',$id,'0','') "List,Candidates -Snapshot $id"
    Run-Menu @('9',$id,'-1') "List,Candidates -Snapshot $id"
    Run-Menu @('9',$id) "List,Candidates -Snapshot $id" 'Candidates'
    Run-Menu @('A','TEST','','B','CANCEL') 'BootTest,CancelSwap'
    Run-Menu @('A','','','B','')
    Run-Menu @('T','') 'Status'
    Run-Menu @('T','1','7','03:45','2','APPLY') 'Status,Preview -Day Sunday -At 03:45 -AllowStop,Register -Day Sunday -At 03:45 -AllowStop'
    Run-Menu @('T','1','8','01:00','1','') 'Status,Preview -Day Daily -At 01:00'
    Run-Menu @('T','1','9','02:00','2','APPLY') 'Status,Preview -Day Monthly -At 02:00 -AllowStop,Register -Day Monthly -At 02:00 -AllowStop'
    Run-Menu @('T','1','8','24:00') 'Status'
    Run-Menu @('T','2','REMOVE') 'Status,Remove'
    Run-Menu @('T','3') 'Status,Protect'

    $dbId = 'cd'*32
    $second = 'ef'*32
    Run-Menu @('P','','R')
    Check (($script:text -join '') -notmatch '移行用|復旧フォルダー|repository\.key') 'legacy routes unavailable'
    Run-Menu @('E','1','E:\Box copy','OPEN','') 'EmergencyRequest -Repository E:\Box copy'
    Run-Menu @('E','1','\\backup\share\Box copy','OPEN','') 'EmergencyRequest -Repository \\backup\share\Box copy'
    Run-Menu @('E','1','E:\Box copy','NO','')
    foreach ($bad in @('-other command','C:\path\..\repo','\\.\device\repo','\\?\"bad"\test','C:\file:stream')) {
        Run-Menu @('E','1',$bad,'')
        Check (($script:text -join '') -match '絶対パスを指定') 'invalid request path'
    }
    Run-Menu @('E','2','C:\復旧 応答.json','APPLY','') 'EmergencyApply -Response C:\復旧 応答.json'
    Run-Menu @('E','2','C:\response.json','NO','')
    Run-Menu @('E','2','response.json','')
    Run-Menu @('E','3','1','') "List,PortableCandidates -Snapshot $id"
    Run-Menu @('E','4','1','2','RESTORE','') "List,PortableRestore -Snapshot $id -DiskNumber 2"
    Run-Menu @('E','5','TEST','') 'PortableBoot'
    Run-Menu @('E','5','','')
    Run-Menu @('D','Q','2') 'Inspect'
    Run-DbMenu @('1','Y') 'DbSetup'
    Run-DbMenu @('1','')
    Run-DbMenu @('2','1','DBBACKUP') 'DbBackup'
    Run-DbMenu @('2','2','DBBACKUP') 'DbBackup -AllowStop'
    Run-DbMenu @('2','2','BACKUP')
    Run-DbMenu @('2','')
    Run-DbMenu @('3') 'DbList'
    Run-DbMenu @('4','1') "DbList,DbVerify -Snapshot $dbId"
    Run-DbMenu @('4','2') "DbList,DbVerify -Snapshot $second"
    Run-DbMenu @('4',$dbId.ToUpperInvariant()) "DbList,DbVerify -Snapshot $dbId"
    Run-DbMenu @('4','3') 'DbList'
    Run-DbMenu @('4','') 'DbList'
    Run-DbMenu @('4') 'DbList' 'DbList'
    $script:emptyDb=$true
    Run-DbMenu @('4') 'DbList'
    $script:emptyDb=$false
    Run-DbMenu @('5')
    Check (($script:text -join '') -notmatch '非暗号化 TAR') 'no cleartext archive option'
    Run-DbMenu @('6','') 'Status'
    Run-DbMenu @('6','1','1','01:00','1','') 'Status,Preview -Day Monday -At 01:00 -DatabaseOnly'
    Run-DbMenu @('6','1','8','22:45','2','APPLY') 'Status,Preview -Day Daily -At 22:45 -AllowStop -DatabaseOnly,Register -Day Daily -At 22:45 -AllowStop -DatabaseOnly'
    Run-DbMenu @('6','1','9','01:30','1','APPLY') 'Status,Preview -Day Monthly -At 01:30 -DatabaseOnly,Register -Day Monthly -At 01:30 -DatabaseOnly'
    Run-DbMenu @('6','1','8','02:17','1') 'Status,Preview -Day Daily -At 02:17 -DatabaseOnly' 'Preview'
    Run-DbMenu @('6','2','REMOVE') 'Status,Remove'

    $initial = '{"Repository":"C:\\BackupFixture","Mode":"Used","Compression":"auto","Threads":2,"ReserveGiB":15,"MaxMinutes":60,"Other":"do-not-display"}'
    [IO.File]::WriteAllText($config,$initial)
    Run-Menu @('1')
    & {
        Set-StrictMode -Version Latest
        Run-Menu @('C','')
        Check (($script:text -join ' ') -match '6\s+SpacePolicy\s+Strict') 'missing policy displayed as Strict'
        Check (($script:text -join ' ') -match '空き容量の確認方式\s+Strict') 'main menu displays legacy Strict'
        Check (($script:text -join ' ') -match 'どちらもバックアップ中の空き容量を監視') 'both policies monitor space'
    }
    Run-Menu @('C','6','')
    Run-Menu @('C','6','Adaptive','')
    Run-Menu @('C','6','Adaptive','Y')
    foreach ($badPolicy in @('adaptive','STRICT','Automatic','0','Strict -AllowStop')) {
        Run-Menu @('C','6',$badPolicy)
        Check (($script:text -join ' ') -match 'Adaptive または Strict を指定') 'invalid space policy rejected'
    }
    Run-Menu @('C','1','Full','')
    foreach ($pair in @(@('1','wrong'),@('2','wrong'),@('3','17'),@('4','9'),@('5','1441'))) {
        Run-Menu @('C',$pair[0],$pair[1])
    }
    Check ([IO.File]::ReadAllText($config) -ceq $initial) 'refused changes did not touch settings'
    foreach ($pair in @(@('1','Full'),@('2','better'),@('3','16'),@('4','4096'),@('5','5'))) {
        Run-Menu @('C',$pair[0],$pair[1],'SAVE')
    }
    $current = [IO.File]::ReadAllText($config) | ConvertFrom-Json
    Check ($current.Mode -eq 'Full' -and $current.Compression -eq 'better') 'mode/compression saved'
    Check ($current.Threads -eq 16 -and $current.ReserveGiB -eq 4096 -and $current.MaxMinutes -eq 5) 'numeric changes saved'
    Check ($current.Other -eq 'do-not-display') 'unrelated fields preserved'
    Check ($null -eq $current.PSObject.Properties['SpacePolicy']) 'unrelated edits preserve a missing policy'
    Run-Menu @('C','6','Adaptive','SAVE')
    $current = [IO.File]::ReadAllText($config) | ConvertFrom-Json
    Check ($current.SpacePolicy -ceq 'Adaptive') 'legacy settings gain Adaptive on confirmation'
    Check (($script:text -join ' ') -match '空き容量の確認方式\s+Adaptive') 'main menu shows saved Adaptive'
    Run-Menu @('C','2','max','SAVE')
    $current = [IO.File]::ReadAllText($config) | ConvertFrom-Json
    Check ($current.Compression -ceq 'max' -and $current.SpacePolicy -ceq 'Adaptive') 'max compression remains independent'
    Run-Menu @('C','6','Strict','SAVE')
    Check (($script:text -join ' ') -match '6\s+SpacePolicy\s+Adaptive') 'editor displays existing Adaptive'
    $current = [IO.File]::ReadAllText($config) | ConvertFrom-Json
    Check ($current.SpacePolicy -ceq 'Strict' -and $current.Compression -ceq 'max' -and
        $current.Other -ceq 'do-not-display') 'confirmed Strict keeps other settings'
    $invalid=$initial.Replace('"Mode"', '"SpacePolicy":"do-not-display","Mode"')
    [IO.File]::WriteAllText($config,$invalid)
    Run-Menu @('C','')
    Check (($script:text -join ' ') -match '設定値が無効' -and [IO.File]::ReadAllText($config) -ceq $invalid) 'do not echo or rewrite invalid policy'
    Run-Menu @('C','6','Strict','SAVE')
    Check (([IO.File]::ReadAllText($config) | ConvertFrom-Json).SpacePolicy -ceq 'Strict') 'invalid policy can be corrected'
    & {
        $workerFile=Join-Path $PSScriptRoot '..\..\console\backup\edge-backup.ps1'
        $errors=$null
        $workerAst=[Management.Automation.Language.Parser]::ParseFile($workerFile,[ref]$null,[ref]$errors)
        Check (!$errors) 'parse customer CLI'
        $actions=($workerAst.ParamBlock.Parameters | Where-Object {$_.Name.VariablePath.UserPath -eq 'Action'}).Extent.Text
        Check ($actions -notmatch 'Transfer|Prepared|DbExport' -and $actions -match 'EmergencyRequest' -and
            $actions -match 'EmergencyApply') 'no legacy action in CLI'
        $setup=$workerAst.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $n.Name -eq 'Invoke-KeySetup'},$true)
        $lock='Local\EdgeBoxCustomerSetupTest-'+[guid]::NewGuid().ToString('N')
        . ([scriptblock]::Create($setup.Extent.Text.Replace('Global\EdgeBoxPhysicalBackup',$lock)))
        function Initialize-Backup { }
        function Invoke-Worker($Parameters) {
            $script:actualParameters=$Parameters
            return ($mock | ConvertTo-Json -Compress)
        }
        $Action='EmergencyRequest'
        $Repository='C:\復旧 申請'
        $mock=@{repository_id='a'*64;target_id='b'*64;request='C:\申請.json'}
        Invoke-KeySetup
        Check (($script:actualParameters -join '|') -ceq "request|--repository|$Repository") 'request CLI options'
        Check (($script:text -join '') -match ($mock.target_id) -and ($script:text -join '') -match '別経路') 'fingerprint confirmation'
        $mock.target_id='bad'
        $rejected=$false
        try { Invoke-KeySetup } catch { $rejected=$_.Exception.Message -match '申請情報' }
        Check $rejected 'incomplete application rejected'
        $mock=@{repository_id='a'*64;reopened=$true}
        Invoke-KeySetup
        Check ($script:text[-1] -match 'TPM 鍵で保存先を開きました') 'same machine re-open'
        $Action='EmergencyApply'
        $Response='C:\復旧 応答.json'
        $mock=@{repository_id='a'*64}
        Invoke-KeySetup
        Check (($script:actualParameters -join '|') -ceq "apply|--response|$Response") 'apply CLI options'
        $mock.repository_id='bad'
        $rejected=$false
        try { Invoke-KeySetup } catch { $rejected=$_.Exception.Message -match '保存先 ID' }
        Check $rejected 'incomplete response rejected'
    }
    "PASS backup console checks=$script:checks (mock child runner)"
} finally {
    if ([IO.File]::Exists($config)) { [IO.File]::Delete($config) }
}
