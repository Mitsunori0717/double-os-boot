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
    if ($name -in 'console.ps1','folder.ps1','edge-backup.ps1') {
        foreach ($node in $ast.EndBlock.Statements) {
            if ($node -is [Management.Automation.Language.FunctionDefinitionAst]) {
                if ($name -eq 'edge-backup.ps1' -and $node.Name -notin 'Test-PreparedBoundary','ConvertTo-Argument') { continue }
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
Test-RecoveryFolderTarget $folder
Assert-Menu ($actions.Count -eq 1 -and $actions[0] -ceq "PreparedCandidates|-Config|$private|-Snapshot|$sid") 'check only runs menu 2'
$script:block=$true
$failed=$false
try { Test-RecoveryFolderTarget $folder } catch { $failed=$_.Exception.Message -eq 'invalid key' }
Assert-Menu ($failed -and $actions.Count -eq 1) 'check only stops before candidate scan on stage failure'
function Get-ChildItem { @([pscustomobject]@{FullName='C:\Recovery1'},[pscustomobject]@{FullName='C:\Recovery2'}) }
function Test-Path { $true }
function Select-RecoveryDirectory { return }
$failed=$false
try { Test-RecoveryFolderTarget } catch { $failed=$_.Exception.Message -match '中止' }
Assert-Menu ($failed -and $actions.Count -eq 1) 'ambiguous folder and cancelled selection do not run an action'
function Get-ChildItem { [pscustomobject]@{FullName=$script:folder} }
$script:block=$false
Test-RecoveryFolderTarget
Assert-Menu ($actions.Count -eq 2 -and $actions[1] -ceq $actions[0] -and $calls[-2] -ceq "preview|--folder|$folder") 'single desktop folder runs check only'
Remove-Item Function:\Get-ChildItem,Function:\Test-Path
function Select-RecoveryDirectory { $folder }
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
$checkLauncher=Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\tools\check-recovery-folder.cmd') -Raw
Assert-Menu ($checkLauncher.Contains('-CheckOnly') -and $checkLauncher -notmatch 'PreparedRestore|RecoveryCode|DiskNumber|%[*1]') 'inspection launcher cannot supply a write action'
function Invoke-Worker($Parameters) {
    Assert-Menu (($Parameters -join ' ') -ceq "$probe --snapshot $sid") 'fixed read-only command and snapshot'
    $sent=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:EDGEBOX_SPARE)) | ConvertFrom-Json
    Assert-Menu ($sent.Number -eq 0 -and $sent.Ready -and $sent.MbrSignature -eq $disk.MbrSignature) 'same selected SSD'
    return $reply
}
$localConfig=@{FolderImage=@{snapshot=$sid}}
$disk=[pscustomobject]@{Number=0;Ready=$true;IsOffline=$true}
$Action='PreparedCandidates'
$saved=$env:EDGEBOX_SPARE
try {
    $env:EDGEBOX_SPARE='fixture'
    $probe='check-raw'
    $reply='{"number":0,"emptyRaw":true}'
    Test-PreparedBoundary $disk
    foreach ($reply in '{"number":1,"emptyRaw":true}','{"emptyRaw":true}','{"number":0,"emptyRaw":"true"}') {
        $failed=$false
        try { Test-PreparedBoundary $disk } catch { $failed=$_.Exception.Message -match '確認結果' }
        Assert-Menu ($failed -and $env:EDGEBOX_SPARE -eq 'fixture') 'invalid boundary receipt refused'
    }
    $disk | Add-Member -NotePropertyName MbrSignature -NotePropertyValue ([uint32]4045620583)
    $probe='check-mbr'
    $reply='{"number":0,"emptyMbr":true,"signature":4045620583,"code":"windows"}'
    Test-PreparedBoundary $disk
    Assert-Menu ($disk.MbrCode -ceq 'windows') 'remember verified Windows boot code'
    $reply='{"number":0,"emptyMbr":true,"signature":4045620583,"code":"zero"}'
    $failed=$false
    try { Test-PreparedBoundary $disk } catch { $failed=$_.Exception.Message -match '確認結果' }
    Assert-Menu $failed 'changing boot code invalidates selection'
    Assert-Menu ($env:EDGEBOX_SPARE -eq 'fixture') 'worker context restored'
} finally { $env:EDGEBOX_SPARE=$saved }
Write-Output "Recovery menu passed ($checks checks)"
