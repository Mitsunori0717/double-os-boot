#requires -Version 5.1
# Use only in-memory tasks and ACLs. No live preflight, permission changes or VM calls.
$ErrorActionPreference='Stop'
$source=Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'console\backup\schedule.ps1'
$script:checks=0
function Check($ok,$label) {
    if (-not $ok) { throw "Schedule test failed: $label" }
    $script:checks++
}
function Refuses([scriptblock]$op,$label) {
    $failed=$false
    try { & $op | Out-Null } catch { $failed=$true }
    Check $failed $label
}

# Exercise the real registration guard against a synthetic ACL. No ACL changes.
& {
    $null=. $source -Action Preview
    function Get-Acl($LiteralPath) {
        $acl=[Security.AccessControl.FileSecurity]::new()
        $who=[Security.Principal.SecurityIdentifier]::new('S-1-5-11')
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($who, 'Modify', 'Allow'))
        $acl
    }
    $reason=''
    try { Assert-ProtectedBackupFile ([IO.Path]::GetFullPath($source)) } catch { $reason=$_.Exception.Message }
    Check ($reason.Contains('未登録') -and $reason.Contains('schedule.ps1') -and $reason.Contains('再登録')) 'actionable protection error'
}

# Remove only the environment probes. All argument handling and task logic stay in the script.
$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($source,[ref]$null,[ref]$errors)
if ($errors.Count) { throw ($errors|Out-String) }
$code=$ast.Extent.Text.Replace('$PSScriptRoot','$fixturePath')
$fixturePath='C:\App Data\Edge Box'
$probes=@('Get-BackupOperator','Assert-ProtectedBackupFile','Invoke-BackupPreflight','Save-ProjectAccess')
$functions=@($ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst]},$true))
foreach ($name in $probes) {
    $def=@($functions | Where-Object Name -eq $name)
    if ($def.Count -ne 1) { throw "Missing test seam $name" }
    $code=$code.Replace($def[0].Extent.Text,'')
}
$code=$code.Replace('Set-Acl -LiteralPath','Set-FixtureAcl -LiteralPath')
if ($code -match 'function Invoke-BackupPreflight|Set-Acl|function Save-ProjectAccess') { throw 'Unexpected live operations' }
$schedule=[scriptblock]::Create($code)
$script:operator=$true
$script:protected=$true
$script:preflightOK=$true
$script:preflights=0
$script:checkedAction=$null
$script:registered=0
$script:removed=0
$script:existing=$null
$script:unexpectedMode=$false
function Get-BackupOperator { if (-not $script:operator) { throw 'Not admin' }; 'local\operator' }
function Assert-ProtectedBackupFile($path) { if (-not $script:protected) { throw 'Unprotected' } }
function Invoke-BackupPreflight($PreflightAction) {
    $script:preflights++
    $script:checkedAction=$PreflightAction
    if (-not $script:preflightOK) { throw 'Preflight failed' }
}
function Get-ScheduledTask { param($TaskPath) $script:existing | Where-Object { $null -ne $_ } }
function Get-ScheduledTaskInfo { param($TaskPath,$TaskName) [pscustomobject]@{LastTaskResult=0} }
function New-ScheduledTaskTrigger {
    param([switch]$Daily,[switch]$Weekly,[DayOfWeek]$DaysOfWeek,[datetime]$At)
    [pscustomobject]$PSBoundParameters
}
function New-ScheduledTaskPrincipal { param($UserId,$LogonType,$RunLevel) [pscustomobject]$PSBoundParameters }
function New-ScheduledTaskSettingsSet {
    param([switch]$DisallowDemandStart,[switch]$DisallowHardTerminate,[switch]$DontStopIfGoingOnBatteries,
        [switch]$StartWhenAvailable,[switch]$WakeToRun,$MultipleInstances,$ExecutionTimeLimit)
    [pscustomobject]$PSBoundParameters
}
function New-ScheduledTaskAction { param($Execute,$Argument,$WorkingDirectory) [pscustomobject]@{Execute=$Execute;Arguments=$Argument} }
function New-ScheduledTask {
    param($Action,$Settings,$Principal,$Description)
    [pscustomobject]$PSBoundParameters
}
function Export-ScheduledTask {
    param($InputObject)
    $script:template=$InputObject
    [xml]$fixture='<Task xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task"><RegistrationInfo/><Triggers/><Settings><UseUnifiedSchedulingEngine>true</UseUnifiedSchedulingEngine></Settings><Actions><Exec/></Actions></Task>'
    $fixture.Task.RegistrationInfo=$InputObject.Description
    $fixture.Task.Actions.Exec=$InputObject.Action.Arguments
    $fixture.OuterXml
}
function Register-ScheduledTask {
    param($TaskPath,$TaskName,$Action,$Trigger,$Settings,$Principal,$Description,[switch]$Force,[xml]$Xml)
    if ($Force -or $TaskPath -ne '\') { throw 'Must not overwrite other tasks' }
    if ($Xml) {
        Check ($Xml.Task.Settings.UseUnifiedSchedulingEngine -ceq 'false') 'engine supports monthly triggers'
        $Trigger=$Xml.Task.Triggers.CalendarTrigger
        $Settings=$script:template.Settings
        $Principal=$script:template.Principal
        $Description=$Xml.Task.RegistrationInfo
        $Action=[pscustomobject]@{Execute=$script:template.Action.Execute;Arguments=$Xml.Task.Actions.Exec}
    }
    $script:registered++
    if ($script:unexpectedMode) { $Action.Arguments=$Action.Arguments.Replace('DbBackup','Backup') }
    $script:existing=[pscustomobject]@{TaskName=$TaskName;Actions=@($Action);State='Ready';Description=$Description;
        Trigger=$Trigger;Settings=$Settings;Principal=$Principal}
}
function Unregister-ScheduledTask {
    param($TaskPath,$TaskName,[switch]$Confirm)
    if ($TaskPath -ne '\' -or $TaskName -ne 'EdgeBox-PhysicalBackup') { throw 'Unexpected task' }
    $script:removed++;$script:existing=$null
}

$configFile='C:\Backup data\Edge Box\settings.json'
$preview=& $schedule
Check ($preview.Preview -and -not $preview.AllowStop -and $preview.Day -eq 'Sunday' -and $script:registered -eq 0) 'default preview'
$monthlyPreview=& $schedule -Day Monthly -At 02:00 -Config $configFile
Check ($monthlyPreview.Preview -and $monthlyPreview.Trigger.Contains('毎月1日 02:00') -and
    $monthlyPreview.Arguments.EndsWith('-ScheduledAt 02:00 -Monthly') -and !$script:preflights -and !$script:registered) 'monthly preview has no side effects'
Check (!$preview.DatabaseOnly -and $preview.BackupAction -ceq 'Backup' -and $preview.PreflightAction -ceq 'Preflight') 'physical by default'
$dbPreview=& $schedule -DatabaseOnly -Config $configFile -At 02:37
Check ($dbPreview.Preview -and $dbPreview.DatabaseOnly -and !$dbPreview.AllowStop -and $dbPreview.BackupAction -ceq 'DbBackup' -and
    $dbPreview.PreflightAction -ceq 'DbPreflight' -and $dbPreview.TaskName -eq $preview.TaskName -and
    $dbPreview.Arguments.EndsWith('-Action DbBackup -Config "'+$configFile+'" -ScheduledAt 02:37') -and
    !$script:preflights -and !$script:registered) 'database preview does not preflight, register or imply a stop'
foreach ($path in @('settings.json','\\share\backup\settings.json','C:\a.exe','C:\x" -AllowStop -Config "y.json',
    'C:\%TEMP%\x.json','C:\a\..\x.json','C:\x:stream.json',"C:\x$([char]10)y.json")) {
    Refuses { & $schedule -Config $path } "invalid config $path"
}
foreach ($bad in @('24:00','03:60','1:30','01:00 -AllowStop')) { Refuses { & $schedule -At $bad } 'invalid time' }
Refuses { & $schedule -Action Register -At 01:00 } 'missing config'
Refuses { & $schedule -Action Register -Config $configFile } 'missing time'
$configured=@{Action='Register';Config=$configFile;At='04:37';Day='Tuesday'}
$script:operator=$false
Refuses { & $schedule @configured } 'operator required'
$script:operator=$true
$script:protected=$false
Refuses { & $schedule @configured } 'protected files required'
$script:protected=$true
$script:preflightOK=$false
Refuses { & $schedule @configured } 'preflight required'
Check ($script:registered -eq 0 -and $script:preflights -eq 1) 'blocked registrations do not mutate'
$script:preflightOK=$true
$result=& $schedule @configured
$t=$script:existing
Check ($result.Registered -and $script:preflights -eq 2) 'preflight and registration'
Check (!$result.DatabaseOnly -and $result.BackupAction -ceq 'Backup' -and !$result.AllowStop -and
    $script:checkedAction -ceq 'Preflight') 'physical status and preflight'
Check ($t.Trigger.Weekly -and $t.Trigger.DaysOfWeek -eq 'Tuesday' -and $t.Trigger.At.DayOfWeek -eq 'Tuesday' -and $t.Trigger.At.ToString('HH:mm') -eq '04:37') 'weekly trigger'
Check ($t.Actions[0].Arguments.EndsWith('-Action Backup -Config "'+$configFile+'" -ScheduledAt 04:37')) 'quoted config and no implicit stop'
Check ($t.Principal.LogonType -eq 'Interactive' -and $t.Principal.UserId -eq 'local\operator' -and $t.Principal.RunLevel -eq 'Highest') 'interactive admin only'
Check ($t.Settings.MultipleInstances -eq 'IgnoreNew' -and $t.Settings.ExecutionTimeLimit -eq [TimeSpan]::Zero) 'non-overlap and no timeout'
Check ($t.Settings.DisallowHardTerminate -and $t.Settings.DontStopIfGoingOnBatteries -and $t.Settings.DisallowDemandStart -and -not $t.Settings.StartWhenAvailable -and -not $t.Settings.WakeToRun) 'no forced termination or catch-up'
Refuses { & $schedule @configured } 'no overwrite'
Refuses { & $schedule @configured -DatabaseOnly } 'database cannot replace physical'
Refuses { & $schedule -Action Remove -DatabaseOnly } 'database removal cannot remove physical'
$t.State='Running'
Refuses { & $schedule -Action Remove } 'running task kept'
$t.State='Ready'
$original=$t.Description
$t.Description='another task'
Refuses { & $schedule -Action Remove } 'foreign task kept'
$t.Description=$original
Check ((& $schedule -Action Status).Registered -and $script:removed -eq 0) 'status only'
Check (-not (& $schedule -Action Remove).Registered -and $script:removed -eq 1) 'idle removal'
$null=& $schedule -Action Register -At 00:00 -Day Daily -Config $configFile -AllowStop
Check ($script:existing.Trigger.Daily -and $script:existing.Actions[0].Arguments.EndsWith('-ScheduledAt 00:00 -AllowStop')) 'daily with explicit stop'

& {
    $fixturePath='C:\double-os-boot\console\backup'
    $root='C:\double-os-boot'
    $request=@{Action='Protect';Config='C:\Private\EdgeBoxBackup\config.json'}
    $dirRules='D:AI(A;OICIID;FA;;;BA)(A;OICIID;FA;;;SY)(A;OICIID;0x1200a9;;;BU)(A;ID;0x1301bf;;;AU)(A;OICIIOID;SDGXGWGR;;;AU)'
    $fileRules='D:AI(A;ID;FA;;;BA)(A;ID;FA;;;SY)(A;ID;0x1200a9;;;BU)(A;ID;0x1301bf;;;AU)'
    $operatorSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $fx=@{RootRules=$dirRules;FileRules=$fileRules;CpuGrant='(A;;FA;;;BA)';Owner='BA';Link=$false;Reply='PROTECT';Prompts=0;
        Saves=0;Writes=0;Saved=$null;Applied=$null;BackupError=$false;Change=$false;Inherit=$true;Messages=@()}
    function Write-Host($Object) { $fx.Messages+=$Object }
    function Read-Host($Prompt) { $fx.Prompts++; $fx.Reply }
    function Get-Item($LiteralPath,[switch]$Force) {
        if ($LiteralPath -ne $root) { throw 'Unexpected ACL path' }
        [pscustomobject]@{FullName=$root;PSIsContainer=$true;LinkType=$null;Attributes='Directory'}
    }
    function Get-ChildItem($LiteralPath,[switch]$Force) {
        if ($LiteralPath -ne $root) { throw 'Unexpected traversal' }
        [pscustomobject]@{FullName="$fixturePath\edge-backup.ps1";PSIsContainer=$false;LinkType=$null;
            Attributes=if ($fx.Link) {[IO.FileAttributes]::ReparsePoint} else {[IO.FileAttributes]::Archive}}
        [pscustomobject]@{FullName="$root\windows-cpu-partition\cpu-partition.json";PSIsContainer=$false;
            LinkType=$null;Attributes=[IO.FileAttributes]::Archive}
    }
    function Get-Acl($LiteralPath) {
        $acl=[Security.AccessControl.DirectorySecurity]::new()
        if ($LiteralPath -eq $root) {
            $rules=if ($fx.Applied) { $fx.Applied } else { $fx.RootRules }
        } else {
            $rules=$fx.FileRules
            if ($fx.Applied -and $fx.Inherit) {
                $rules=$fileRules.Replace(';;;AU)',";;;$operatorSid)")
            }
            if ($LiteralPath.EndsWith('cpu-partition.json')) {
                $rules=$rules.Replace('D:AI','D:AI'+$fx.CpuGrant)
            }
        }
        $acl.SetSecurityDescriptorSddlForm('O:'+$fx.Owner+$rules)
        $acl
    }
    function Save-ProjectAccess($Destination,$Original) {
        if ($fx.BackupError) { throw 'Write failed' }
        $fx.Saves++; $fx.Saved=$Original; $fx.Destination=$Destination
        if ($fx.Change) { $fx.Owner='SY' }
    }
    function Set-FixtureAcl($LiteralPath,$AclObject) {
        if ($LiteralPath -ne $root -or -not $fx.Saved) { throw 'Unexpected write' }
        $fx.Writes++
        $fx.Applied=$AclObject.GetSecurityDescriptorSddlForm('Access')
    }
    $script:operator=$false
    Refuses { & $schedule @request } 'protection requires administrator'
    $script:operator=$true
    $fixturePath='C:\Other\console\backup'
    Refuses { & $schedule @request } 'no other installs'
    $fixturePath="$root\console\backup"
    Refuses { & $schedule -Action Protect -Config "$root\EdgeBoxBackup\config.json" } 'external config required'
    $script:protected=$false
    Refuses { & $schedule @request } 'secure backup destination required'
    $script:protected=$true
    $fx.RootRules=$dirRules.Replace('D:AI','D:AI(A;;FA;;;BA)')
    Refuses { & $schedule @request } 'explicit root grant refused'
    $fx.RootRules=$dirRules
    $fx.Owner='BU'
    Refuses { & $schedule @request } 'unexpected owner refused'
    $fx.Owner='BA'
    $fx.FileRules=$fileRules.Replace('D:AI','D:AI(A;;FA;;;AU)')
    Refuses { & $schedule @request } 'custom child grant refused'
    $fx.FileRules=$fileRules
    $fx.CpuGrant='(A;;FA;;;AU)(A;;FA;;;BA)'
    Refuses { & $schedule @request } 'CPU configuration cannot allow untrusted writes'
    $fx.CpuGrant='(A;;FA;;;BA)'
    $fx.Link=$true
    Refuses { & $schedule @request } 'reparse point refused'
    $fx.Link=$false
    Check ($fx.Prompts -eq 0) 'guards before prompt'
    $fx.Reply='protect'
    $cancel=& $schedule @request
    Check (-not $cancel.Protected -and -not $cancel.Backup -and $fx.Prompts -eq 1 -and !$fx.Saves -and !$fx.Writes) 'exact consent required'
    Check (($fx.Messages -join ' ').Contains($root) -and ($fx.Messages -join ' ').Contains('Authenticated Users')) 'target and effect shown'
    $fx.CpuGrant='(A;;FA;;;SY)(A;;FA;;;BA)'
    $fx.Reply='PROTECT'
    $fx.BackupError=$true
    Refuses { & $schedule @request } 'no mutation on backup failure'
    $fx.BackupError=$false
    $fx.Change=$true
    Refuses { & $schedule @request } 'ownership changed during prompt'
    Check (!$fx.Writes) 'no ACL changes on failed guards'
    $fx.Owner='BA'
    $fx.Change=$false
    $done=& $schedule @request
    Check ($done.Protected -and $done.Path -eq $root -and $fx.Writes -eq 1 -and $done.Backup -eq $fx.Destination) 'one root ACL change'
    Check ($fx.Saved.Dacl -ceq $dirRules -and $fx.Saved.Path -eq $root -and
        $done.Backup -like 'C:\Private\EdgeBoxBackup\project-dacl-*.json') 'DACL saved outside root'
    # Windows may render a built-in operator SID with a short SDDL alias.
    $dacl = [Security.AccessControl.RawSecurityDescriptor]::new([string]$fx.Applied).DiscretionaryAcl
    $userGrant = @($dacl | Where-Object { $_.SecurityIdentifier.Value -eq $operatorSid -and
        $_.AceType -eq 'AccessAllowed' -and [int]$_.AceFlags -eq 3 -and $_.AccessMask -eq 0x1301bf })
    Check ($fx.Applied.StartsWith('D:P') -and -not $fx.Applied.Contains(';;;AU)') -and
        $dacl.Count -eq 4 -and $userGrant.Count -eq 1 -and $fx.Applied.Contains('(A;OICI;0x1200a9;;;BU)') -and
        $fx.Applied.Contains('(A;OICI;FA;;;BA)') -and $fx.Applied.Contains('(A;OICI;FA;;;SY)')) 'only requested access'
    Refuses { & $schedule @request } 'protected root is never rewritten'
    $fx.Applied=$null
    $fx.Inherit=$false
    Refuses { & $schedule @request } 'incomplete propagation reported'
    Check ($fx.Writes -eq 2 -and $script:registered -eq 2 -and $script:removed -eq 1) 'no recursive ACL edits or task side effects'
}

# An already existing physical task can be queried and removed without selecting a mode.
$legacy=$script:existing
$legacy.Description='EdgeBox-PhysicalBackup/v1 Edge Box 物理バックアップ  Daily 00:00  AllowStop=True'
$legacy.Actions[0].Arguments='-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "'+
    $fixturePath+'\edge-backup.ps1" -Action Backup -Config "'+$configFile+'" -ScheduledAt 00:00 -AllowStop'
$status=& $schedule -Action Status -DatabaseOnly
Check ($status.Registered -and !$status.DatabaseOnly -and $status.AllowStop -and $status.BackupAction -ceq 'Backup') 'old physical task remains visible'
Check (!(& $schedule -Action Remove).Registered) 'remove old task'
$script:preflightOK=$false
Refuses { & $schedule @configured -DatabaseOnly } 'database requires its own preflight'
Check ($script:checkedAction -ceq 'DbPreflight' -and !$script:existing -and $script:registered -eq 2) 'no physical fallback'
$script:preflightOK=$true
$db=& $schedule @configured -DatabaseOnly -AllowStop
Check ($db.Registered -and $db.DatabaseOnly -and $db.AllowStop -and $db.BackupAction -ceq 'DbBackup' -and
    $db.Description.Contains('DB') -and $db.TaskName -eq 'EdgeBox-PhysicalBackup' -and
    $script:checkedAction -ceq 'DbPreflight' -and
    $script:existing.Actions[0].Arguments.EndsWith('-Action DbBackup -Config "'+$configFile+'" -ScheduledAt 04:37 -AllowStop')) 'database registration with explicit stop'
Refuses { & $schedule @configured } 'physical cannot replace database'
Refuses { & $schedule @configured -DatabaseOnly } 'no duplicate database task'
$dbTask=$script:existing
$dbTask.Description=$legacy.Description
$status=& $schedule -Action Status
Check ($status.DatabaseOnly -and $status.BackupAction -ceq 'DbBackup') 'actual action determines status'
$dbArgs=$dbTask.Actions[0].Arguments
$dbTask.Actions[0].Arguments=$dbArgs.Replace('DbBackup','DbPreflight')
Refuses { & $schedule -Action Remove } 'non-backup action kept'
$dbTask.Actions[0].Arguments=$dbArgs+' -ExtraCommand'
Refuses { & $schedule -Action Remove } 'unexpected arguments kept'
$dbTask.Actions[0].Arguments=$dbArgs
Check (!(& $schedule -Action Remove).Registered) 'remove database task without switch'
$db=& $schedule @configured -DatabaseOnly
Check ($db.DatabaseOnly -and !$db.AllowStop -and $script:existing.Actions[0].Arguments.EndsWith('-ScheduledAt 04:37')) 'database registration without stop'
Check (!(& $schedule -Action Remove -DatabaseOnly).Registered) 'remove database task with switch'
& {
    $null=. $source -Action Preview
    Check ((Get-NextMonthlyStart ([datetime]'2026-12-01T01:59:59') '02:00') -eq [datetime]'2026-12-01T02:00:00') 'before first run'
    Check ((Get-NextMonthlyStart ([datetime]'2026-12-01T02:00:00') '02:00') -eq [datetime]'2027-01-01T02:00:00') 'no immediate catch up'
    Check ((Get-NextMonthlyStart ([datetime]'2028-02-29T23:00:00') '00:00') -eq [datetime]'2028-03-01T00:00:00') 'leap day'
}
& {
    $entry=Join-Path (Split-Path $source -Parent) 'edge-backup.ps1'
    $worker=[Management.Automation.Language.Parser]::ParseFile($entry,[ref]$null,[ref]$null)
    $guard=$worker.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-BackupTime'},$true)
    . ([scriptblock]::Create($guard.Extent.Text))
    $Monthly=$true
    $ScheduledAt='02:00'
    Test-BackupTime ([datetime]'2027-01-01T02:04:59')
    Refuses { Test-BackupTime ([datetime]'2027-01-01T01:59:59') } 'early monthly start'
    Refuses { Test-BackupTime ([datetime]'2027-01-01T02:05:00') } 'late monthly start'
    Refuses { Test-BackupTime ([datetime]'2027-01-02T02:00:00') } 'monthly on wrong day'
    $Monthly=$false
    Test-BackupTime ([datetime]'2027-01-02T02:00:00')
}
$monthlyRequest=@{Action='Register';Config=$configFile;At='02:00';Day='Monthly'}
$script:preflightOK=$false
Refuses { & $schedule @monthlyRequest -AllowStop } 'monthly preflight required'
Check (!$script:existing) 'monthly preflight failure did not register'
$script:preflightOK=$true
foreach ($onlyDb in @($false,$true)) {
    $res=& $schedule @monthlyRequest -DatabaseOnly:$onlyDb -AllowStop:(!$onlyDb)
    $task=$script:existing
    $cal=$task.Trigger
    Check ($res.Registered -and $res.Monthly -and $res.DatabaseOnly -eq $onlyDb -and $res.AllowStop -ne $onlyDb) 'monthly mode and explicit stop'
    Check ($cal.StartBoundary -match '^\d{4}-\d{2}-01T02:00:00$' -and $cal.Enabled -eq 'true' -and
        $cal.ScheduleByMonth.DaysOfMonth.Day -eq '1' -and !$cal.ScheduleByDay -and !$cal.ScheduleByWeek) 'local monthly trigger'
    $months=$cal.ScheduleByMonth.Months.ChildNodes | ForEach-Object {$_.LocalName}
    Check (($months -join ',') -eq 'January,February,March,April,May,June,July,August,September,October,November,December') 'every month'
    Check ($task.Settings.DisallowDemandStart -and $task.Settings.DisallowHardTerminate -and
        $task.Principal.LogonType -eq 'Interactive' -and $task.Principal.RunLevel -eq 'Highest') 'monthly safety settings'
    Refuses { & $schedule @configured } 'cannot overwrite monthly task'
    Check (!(& $schedule -Action Remove).Registered) 'remove monthly task'
}
$script:unexpectedMode=$true
Refuses { & $schedule @configured -DatabaseOnly } 'readback must match requested backup mode'
Check (!(& $schedule -Action Status).DatabaseOnly -and $script:existing) 'mismatch is visible and not silently deleted'
Write-Output "PASS schedule checks=$script:checks (mock tasks and permissions only)"
