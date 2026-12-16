#requires -Version 5.1
# Drive the real R menu, replacing all subprocesses and dialogs.
$ErrorActionPreference='Stop'
$base=Join-Path $PSScriptRoot '..\..\console\backup'
$checks=0
function Assert-Menu($condition,[string]$label) {
    if (!$condition) { throw "Recovery folder test failed ($label)" }
    $script:checks++
}
foreach ($name in 'console.ps1','folder.ps1','edge-backup.ps1','prepared.ps1') {
    $parseErrors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $base $name),[ref]$null,[ref]$parseErrors)
    Assert-Menu (!$parseErrors) "parse $name"
    if ($name -in 'console.ps1','folder.ps1') {
        foreach ($node in $ast.EndBlock.Statements) {
            if ($node -is [Management.Automation.Language.FunctionDefinitionAst]) {
                . ([scriptblock]::Create($node.Extent.Text.Replace('$PSScriptRoot',"'C:\Fixture'")))
            }
        }
    }
}
$config=Join-Path $base 'console.ps1'
$sid='a'*64
$private='C:\復旧 100% & SSD\read-only.json'
$folder='C:\外付け 100% & SSD'
$program='Invoke-MenuStub'
function Read-Host($Prompt) {
    if (!$script:inputQueue.Count) { throw "Missing response $Prompt" }
    $script:inputQueue.Dequeue()
}
function Write-Host { }
function Write-Warning { }
function Invoke-MenuStub {
    $script:actions+=@(($args[6..($args.Count-1)] -join '|'))
    $script:LASTEXITCODE=0
}
function Invoke-FolderTool($Name,$Options) {
    $script:calls+=@(($Options -join '|'))
    switch ($Options[0]) {
        'preview' { return [pscustomobject]@{folder=$folder;snapshot=$sid;repositoryId='b'*64;digest='c'*64;mode='Used';size=4096} }
        'stage' {
            if ($script:block) { throw 'invalid key' }
            return [pscustomobject]@{config=$private;snapshot=$sid}
        }
        'list' { return [pscustomobject]@{utc='2026-12-01T12:00:00+00:00';size=4096;snapshot=$sid;mode='Used'} }
        'create' { return [pscustomobject]@{sourceSnapshot=$sid;verified=$true} }
        default { throw 'unsupported' }
    }
}
function Select-RecoveryDirectory { $folder }
function Invoke-MenuCase($Inputs, [switch]$Blocked) {
    $script:actions=@()
    $script:calls=@()
    $script:block=$Blocked
    $script:inputQueue=[Collections.Generic.Queue[string]]::new()
    foreach ($key in $Inputs) { $script:inputQueue.Enqueue($key) }
    Start-RecoveryFolderMenu
    Assert-Menu ($script:inputQueue.Count -eq 0) 'input count'
}
Invoke-MenuCase @('2','Q','Q')
Assert-Menu ($actions.Count -eq 0 -and $calls.Count -eq 1 -and $calls[0] -ceq "preview|--folder|$folder") 'no action on open'
Invoke-MenuCase @('2','3','','3','-1','3','0 -other','Q','Q')
Assert-Menu (!$actions.Count -and $calls.Count -eq 1) 'no implicit disk or options injection'
Invoke-MenuCase @('2','3','0','Q','Q') -Blocked
Assert-Menu (!$actions.Count -and $calls.Count -eq 2) 'failed stage'
Invoke-MenuCase @('2','1','2','3','0','4','5','Q','Q')
$expected='Verify','PreparedCandidates','PreparedRestore','PreparedBoot','PreparedReconnect'
Assert-Menu ($actions.Count -eq 5) 'explicit actions'
for ($i=0;$i -lt 5;$i++) {
    $tail=if ($i -eq 2) { '|-DiskNumber|0' } else { '' }
    Assert-Menu ($actions[$i] -ceq "$($expected[$i])|-Config|$private|-Snapshot|$sid$tail") "route $i"
    Assert-Menu ($calls[$i+1] -ceq "stage|--folder|$folder|--repository-id|$('b'*64)|--snapshot|$sid|--digest|$('c'*64)") "bind $i"
}
Invoke-MenuCase @('1','','1','1','N','Q')
Assert-Menu ($calls.Count -eq 2 -and !$actions.Count) 'export cancellation'
Invoke-MenuCase @('1','1','CREATE','Q')
Assert-Menu ($calls.Count -eq 2 -and $calls[1].StartsWith("create|--config|$config|--snapshot|$sid|--folder|$folder\EdgeBox-Recovery-")) 'select by number'
$launcher=Get-Content -LiteralPath (Join-Path $base 'restore-folder.cmd') -Raw
Assert-Menu ($launcher.Contains('%~dp0.') -and $launcher.Contains('-RecoveryFolder') -and
    $launcher.Contains('%SystemDrive%\double-os-boot\console\backup\console.ps1') -and
    $launcher -notmatch 'PreparedRestore|RecoveryCode|EncodedCommand|DiskNumber') 'launcher preview only'
Write-Output "Recovery menu passed ($checks checks)"
