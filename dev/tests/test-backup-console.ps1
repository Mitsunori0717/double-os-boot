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
    Start-BackupMenu
    $commands = $script:record -join ','
    Check ($script:keys.Count -eq 0) 'menu returns on Q'
    Check ($commands -ceq $Expected) "expected [$Expected] got [$commands] / $(($script:text | Where-Object {$_ -match 'failed|Error|Cannot|失敗|指定'}) -join ' ')"
    Check (-not (($script:text -join '') -match 'do-not-display')) 'settings redaction'
}
try {
    $id = 'ab'*32
    Run-Menu @('1','C:\Backup data','1','Y') 'Init -Repository C:\Backup data -Mode Used'
    Run-Menu @('1','','2','Y') ("Init -Repository " + (Join-Path $HOME 'EdgeBox-Backups') + ' -Mode Full')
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
    Run-Menu @('T','1','8','24:00') 'Status'
    Run-Menu @('T','2','REMOVE') 'Status,Remove'
    Run-Menu @('T','3') 'Status,Protect'

    $initial = '{"Mode":"Used","Compression":"auto","Threads":2,"ReserveGiB":15,"MaxMinutes":60,"Other":"do-not-display"}'
    [IO.File]::WriteAllText($config,$initial)
    Run-Menu @('1')
    Run-Menu @('C','')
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
    "PASS backup console checks=$script:checks (mock child runner)"
} finally {
    if ([IO.File]::Exists($config)) { [IO.File]::Delete($config) }
}
