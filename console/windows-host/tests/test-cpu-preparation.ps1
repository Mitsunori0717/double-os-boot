#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('EdgeBoxCpuBoot_' + [guid]::NewGuid().ToString('N'))
$cpu = Join-Path $fixture 'windows-cpu-partition'
$hostDir = Join-Path $fixture 'windows-host'
$config = Join-Path $cpu 'cpu-partition.json'
function Check($Condition,$Message) { if (-not $Condition) { throw $Message } }
try {
    [void][IO.Directory]::CreateDirectory($cpu)
    [void][IO.Directory]::CreateDirectory($hostDir)
    Copy-Item (Join-Path $root 'windows-host/cpu-boot.psm1') $hostDir
    Import-Module (Join-Path $hostDir 'cpu-boot.psm1') -Force
    # Use a private name even for Enter-EdgeBoxCpuPlanLock. A live backup holds the production lock.
    $moduleText = [IO.File]::ReadAllText((Join-Path $root 'windows-cpu-partition/cpu-tool.psm1'))
    $production = 'Global\EdgeBoxCpuPartitionFull'
    Check ($moduleText.Contains($production)) 'review the CPU mutex fixture when the production name changes'
    $privateName = 'Local\EdgeBoxCpuPlanFixture_' + [guid]::NewGuid().ToString('N')
    [IO.File]::WriteAllText((Join-Path $cpu 'cpu-tool.psm1'), $moduleText.Replace($production, $privateName), [Text.Encoding]::UTF8)
    $cpuModule = Import-Module (Join-Path $cpu 'cpu-tool.psm1') -PassThru -Force
    # The plan lock is shared by the SYSTEM boot task and elevated sign-in processes. A lock made
    # with the default SYSTEM permissions cannot be opened by administrators, so both get full control.
    $testLock = & $cpuModule { New-EdgeBoxCpuPlanMutex ('Local\EdgeBoxCpuPlanLockTest_' + [guid]::NewGuid().ToString('N')) }
    try {
        Check $testLock.WaitOne(0) 'plan lock must be acquirable when free'
        $testLock.ReleaseMutex()
        if ($PSVersionTable.PSEdition -eq 'Desktop') {
            $full = [Security.AccessControl.MutexRights]::FullControl
            $rules = @($testLock.GetAccessControl().GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]) |
                Where-Object { $_.AccessControlType -eq 'Allow' -and ($_.MutexRights -band $full) -eq $full })
            foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
                Check (@($rules | Where-Object { $_.IdentityReference.Value -eq $sid }).Count -ge 1) "plan lock must grant $sid full control"
            }
        }
    } finally { $testLock.Dispose() }
    $denial = & $cpuModule {
        $direct = try { throw [UnauthorizedAccessException]::new('denied') } catch { Test-EdgeBoxAccessDenied $_ }
        $wrapped = try { throw [Management.Automation.MethodInvocationException]::new('wrapped', [UnauthorizedAccessException]::new('denied')) } catch { Test-EdgeBoxAccessDenied $_ }
        $other = try { throw 'other failure' } catch { Test-EdgeBoxAccessDenied $_ }
        @($direct, $wrapped, $other)
    }
    Check ($denial[0] -and $denial[1] -and -not $denial[2]) 'a lock held by an older SYSTEM process must be reported as busy, not as another failure'
    $planLock = & $cpuModule { Enter-EdgeBoxCpuPlanLock }
    try { Check ($planLock -is [Threading.Mutex]) 'plan lock must be entered' } finally { $planLock.ReleaseMutex(); $planLock.Dispose() }
    $name = "Edge Box O'Brien"
    Check (-not (Invoke-EdgeBoxCpuPreparation $name)) 'absent CPU plan should skip'
    $scriptPath = Join-Path $cpu 'cpu-partition.ps1'
    @'
param($VMName,[switch]$BootApply,[switch]$PrepareOnly,[switch]$Quiet)
if (-not ($PrepareOnly -and $BootApply -and $Quiet -and $VMName -ceq "Edge Box O'Brien")) { exit 22 }
exit 0
'@ | Set-Content $scriptPath -Encoding UTF8
    @{VMName=$name;Mode='full'} | ConvertTo-Json | Set-Content $config -Encoding UTF8
    Check (-not (Invoke-EdgeBoxCpuPreparation 'different VM')) 'plan for another VM should skip'
    Check (Invoke-EdgeBoxCpuPreparation $name) 'same VM should run successfully in prepare-only mode'
    'exit 17' | Set-Content $scriptPath -Encoding UTF8
    $errorSeen = $false
    try { Invoke-EdgeBoxCpuPreparation $name } catch { $errorSeen = $_.Exception.Message -like '*exit 17*' }
    Check $errorSeen 'start must stop after a failed child process'

    # Use real table parsing and binding functions with synthetic Hyper-V responses.
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'windows-cpu-partition/cpu-partition.ps1'),[ref]$null,[ref]$null)
    foreach ($f in $ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and
                $n.Name -in @('Get-VmGroupId','Assert-RefreshTarget','Assert-OnlyEdgeBoxActive','Assert-FullMembers','Get-FullGroupState','Get-FullPlanVM','Invoke-FullBind','Invoke-FullStage2','Assert-FullLayout','Write-CpuAudit','Write-FullStatus',
                    'ConvertTo-LpArray','Resolve-Plan','Assert-FullPlanTarget','Save-FullPlan','Start-AfterMemoryChange')},$false)) {
        # Extracted functions have no source path; keep optional I/O work inside the empty fixture.
        $definition=$f.Extent.Text.Replace('$PSScriptRoot','$cpu')
        . ([scriptblock]::Create($definition))
    }
    $candidates=@('192.0.2.1','192.0.2.2')
    Assert-RefreshTarget 'fixture' $candidates 'FIXTURE' @('192.0.2.2','192.0.2.3')
    foreach ($scenario in @('wrong-name','wrong-ip','two-matches')) {
        $blocked=$false
        try {
            switch ($scenario) {
                'wrong-name' { Assert-RefreshTarget 'fixture' $candidates 'other' @('192.0.2.1') }
                'wrong-ip' { Assert-RefreshTarget 'fixture' $candidates 'fixture' @('192.0.2.3') }
                'two-matches' { Assert-RefreshTarget 'fixture' $candidates 'fixture' $candidates }
            }
        } catch { $blocked=$true }
        Check $blocked "reject $scenario"
    }
    $GroupId = 'b0edb0ed-c01e-4a11-8000-0000000000e1'
    $NullGroupId = [guid]::Empty.ToString()
    $id = [guid]::NewGuid()
    $other = [guid]::NewGuid()
    $VMName = $name
    $vm = [pscustomobject]@{Name=$VMName;Id=$id;State='Running'}
    function Get-VM { $script:vm }
    function ConvertTo-LpRangeText { '1' }
    function Invoke-CpuGroups { [pscustomobject]@{ Ok=$true;Output=$script:table } }
    $table = "$name $id $GroupId" + [Environment]::NewLine + "Other $other $NullGroupId"
    Check ((Get-VmGroupId 'fixture' $name) -eq $GroupId) 'match table row to VM ID'
    $table = "Other $other $GroupId"
    Check (-not (Invoke-FullBind 'fixture' @(1) $vm).Bound) 'existing group alone cannot confirm VM binding'

    # Stateful executable mock uses Microsoft's documented comma-separated table.
    function Reset-GroupFixture {
        $script:vm = [pscustomobject]@{Name=$name;Id=$id;State='Off'}
        $script:cg = @{ Exists=$true;Lps=@(1,2);Current=$GroupId;OtherMember=$false;Malformed=$false;
            QueryFails=$false;FilteredFails=$false;WrongCreated=$false;FailCommand='';Mutations=@();ReplaceAfterBind=$false }
    }
    function Invoke-CpuGroups([string]$Exe,[string[]]$CgArgs) {
        $cmd = $CgArgs[0]
        $result = [pscustomobject]@{Ok=$true;Output=''}
        switch ($cmd) {
            'GetVmGroup' { $result.Output = "VmName VmId CpuGroupId`n$name $id $($cg.Current)" }
            'GetGroups' {
                if ($cg.QueryFails -or ($cg.FilteredFails -and $CgArgs.Count -gt 1)) { $result.Ok=$false;break }
                $result.Output = "CpuGroupId CpuCap LpIndexes`n------------------------------------ ------ ---------"
                if ($cg.Exists) { $result.Output += "`n$GroupId 65536 " + ($cg.Lps -join ',') }
                if ($cg.Foreign) { $result.Output += "`n$other 65536 " + $cg.Foreign }
                if ($cg.Malformed) { $result.Output = "CpuGroupId CpuCap LpIndexes`n$GroupId 65536 unknown" }
            }
            'GetGroupVms' {
                $result.Output = "CpuGroupId VmName VmId`n------------------------------------ ------ ------------------------------------"
                if ($cg.MemberFail) { $result.Ok = $false; break }
                if ($cg.NoMember) { break }
                if ($cg.Current -eq $GroupId) { $result.Output += "`n$GroupId $name $id" }
                if ($cg.OtherMember) { $result.Output += "`n$GroupId Other $other" }
            }
            default {
                $cg.Mutations += $cmd
                if ($cmd -eq $cg.FailCommand) { $result.Ok=$false;$result.Output='fixture failure';break }
                switch ($cmd) {
                    'SetVmGroup' {
                        $cg.Current = ($CgArgs | Where-Object { $_ -like '/GroupId:*' }) -replace '^/GroupId:',''
                        if ($cg.ShareAfterBind) { $cg.OtherMember=$true }
                        if ($cg.ReplaceAfterBind) { $script:vm = [pscustomobject]@{Name=$name;Id=$other;State='Off'} }
                    }
                    'DeleteGroup' { $cg.Exists=$false }
                    'CreateGroup' {
                        $cg.Exists=$true
                        $cg.Lps=@((($CgArgs | Where-Object { $_ -like '/GroupAffinity:*' }) -replace '^/GroupAffinity:','') -split ',' | ForEach-Object { [int]$_ })
                        if ($cg.WrongCreated) { $cg.Lps=@(9) }
                    }
                    default { throw "Unexpected CpuGroups command $cmd" }
                }
            }
        }
        return $result
    }
    Reset-GroupFixture
    $vm.State='Running'
    $tables=@{}
    Check (Invoke-FullBind 'fixture' @(2,1) $vm -Evidence $tables).Bound 'official table accepts the same LP set in any order'
    Check ($tables.MemberTable -like "*$id*" -and $tables.GroupTable -like '*65536*' -and $tables.VmGroupTable -like "*$GroupId*") 'capture live group tables'
    Check ($cg.Mutations.Count -eq 0) 'matching running group must stay untouched'
    Check (-not (Invoke-FullBind 'fixture' @(1,3) $vm).Bound) 'same ID with different running affinity must fail'
    Check ($cg.Mutations.Count -eq 0) 'running affinity mismatch must not mutate any group'
    Reset-GroupFixture
    Check (Invoke-FullBind 'fixture' @(1,2) $vm).Bound 'matching stopped group remains valid'
    Check ($cg.Mutations.Count -eq 0) 'matching stopped group must not be recreated'
    Reset-GroupFixture
    Check (Invoke-FullBind 'fixture' @(1,3) $vm).Bound 'stopped exclusively owned group can be repaired'
    Check (($cg.Mutations -join ',') -eq 'SetVmGroup,DeleteGroup,CreateGroup,SetVmGroup') 'repair must detach, recreate, then bind'
    Check (($cg.Lps -join ',') -eq '1,3') 'repair must use planned LP indexes'
    Reset-GroupFixture
    $cg.OtherMember=$true
    Check (-not (Invoke-FullBind 'fixture' @(1,3) $vm).Bound) 'shared group affinity must not be changed'
    Check ($cg.Mutations.Count -eq 0) 'shared group rejection must precede any mutation'
    foreach ($flag in @('OtherMember','MemberFail','NoMember')) {
        Reset-GroupFixture
        $cg[$flag]=$true
        Check (-not (Invoke-FullBind 'fixture' @(1,2) $vm -VerifyOnly).Bound) "same LPs require exclusive membership: $flag"
        Check (-not (Invoke-FullBind 'fixture' @(1,2) $vm).Bound) "repair must not touch uncertain group: $flag"
        Check (-not $cg.Mutations.Count) 'no mutation with ambiguous members'
    }
    Reset-GroupFixture
    $cg.Current=$NullGroupId; $cg.OtherMember=$true
    Check (-not (Invoke-FullBind 'fixture' @(1,2) $vm).Bound -and !$cg.Mutations.Count) 'do not join a shared group'
    Reset-GroupFixture
    $cg.Current=$NullGroupId; $cg.ShareAfterBind=$true
    Check (-not (Invoke-FullBind 'fixture' @(1,2) $vm).Bound) 'verify reverse membership after binding'
    Reset-GroupFixture
    $cg.Foreign='3,4'
    Check ((Invoke-FullBind 'fixture' @(1,2) $vm).CpuCap -eq 65536) 'disjoint groups and cap accepted'
    $cg.Foreign='2,4'
    Check (-not (Invoke-FullBind 'fixture' @(1,2) $vm).Bound -and !$cg.Mutations.Count) 'overlapping foreign group'
    $cg.Foreign='bad'
    Check (-not (Invoke-FullBind 'fixture' @(1,2) $vm).Bound) 'unparseable foreign group'
    Reset-GroupFixture
    $cg.Current=$other
    Check (-not (Invoke-FullBind 'fixture' @(1,2) $vm).Bound -and !$cg.Mutations.Count) 'do not detach an unrelated group'
    foreach ($flag in @('Malformed','QueryFails')) {
        Reset-GroupFixture
        $cg[$flag]=$true
        Check (-not (Invoke-FullBind 'fixture' @(1,2) $vm).Bound) "unverified LP query must fail: $flag"
        Check ($cg.Mutations.Count -eq 0) "unverified query must not mutate: $flag"
    }
    Reset-GroupFixture
    $cg.Exists=$false;$cg.Current=$NullGroupId;$cg.FilteredFails=$true
    Check (Invoke-FullBind 'fixture' @(1,3) $vm).Bound 'confirmed absence via all-groups table permits boot creation'
    foreach ($command in @('SetVmGroup','DeleteGroup','CreateGroup')) {
        Reset-GroupFixture
        $cg.FailCommand=$command
        Check (-not (Invoke-FullBind 'fixture' @(1,3) $vm).Bound) "failed repair command must not report bound: $command"
        Check ($cg.Mutations[-1] -eq $command) "failed repair must not continue: $command"
    }
    Reset-GroupFixture
    $cg.WrongCreated=$true
    Check (-not (Invoke-FullBind 'fixture' @(1,3) $vm).Bound) 'creation readback must match planned affinity'
    Check ($cg.Current -eq $NullGroupId) 'unverified created group must not be attached'
    Reset-GroupFixture
    $cg.Current=$NullGroupId;$cg.ReplaceAfterBind=$true
    Check (-not (Invoke-FullBind 'fixture' @(1,2) $vm).Bound) 'same-name replacement cannot prove original VM binding'

    # Hyper-V Core requested, Classic observed. Only a verified, independent guest layout is valid.
    $validTable = "LpIndex NodeNumber PackageId CoreId RootVpIndex"+[char]10+"------- ---------- --------- ------ -----------"+[char]10+
        (@('0 0 0 0 0','1 0 0 0 1','2 0 0 1 -1','3 0 0 2 -1') -join [char]10)
    Check (Test-GuestCoresExclusive $validTable @(0,1) @(2,3)) 'hybrid topology with private guest cores'
    foreach ($item in @('2 0 0 2 -1','2 0 0 0 -1','2 0 0 1 2','2 0 0 1 0','3 0 0 1 -1','4 0 0 1 -1','bad','')) {
        Check (-not (Test-GuestCoresExclusive ($validTable.Replace('2 0 0 1 -1',$item)) @(0,1) @(2,3))) 'reject shared, duplicate, partial, or remapped LPs'
    }
    Check (-not (Test-GuestCoresExclusive ($validTable.Replace('1 0 0 0 1','1 0 0 0 0')) @(0,1) @(2,3))) 'root mapping mismatch'
    Check (-not (Test-GuestCoresExclusive $validTable @(0,2) @(2,3))) 'overlap'
    Check (-not (Test-GuestCoresExclusive ($validTable + [char]10 + '4 0 0 4 -1') @(0,1) @(2,3))) 'extra LP'
    # Exercise serialization before replacing the status writer with the fixture.
    $FullStatusFile=Join-Path $cpu 'cpu-full-status.json'
    $Scheduler='core'
    $auditPlan=@{Mode='full';VMName=$VMName;VMId=[string]$id;HostLps=@(0,1);GuestLps=@(2,3);Scheduler='core'}
    foreach ($verdict in @($false,$true)) {
        Write-FullStatus @{Bound=$verdict;MinrootOk=$true;BootId='fixture';VMId=[string]$id;HostIndexes=@(0,1);GuestIndexes=@(2,3);Topology=$validTable}
    }
    $history=@(Get-ChildItem $cpu -Filter 'cpu-audit-*.jsonl' | Sort-Object Name | Get-Content -Encoding UTF8 | ForEach-Object { $_ | ConvertFrom-Json })
    Check ($history.Count -eq 2 -and !$history[0].Bound -and $history[1].Bound -and $history[1].Topology -eq $validTable) 'failure and success must both remain in local history'
    $latest=Get-Content $FullStatusFile -Raw -Encoding UTF8 | ConvertFrom-Json
    Check (Test-EdgeBoxFullStatus $latest $auditPlan 'fixture') 'fresh status'
    Check (-not (Test-EdgeBoxFullStatus $latest $auditPlan 'other')) 'previous boot'
    $latest.GuestIndexes=@(3,4)
    Check (-not (Test-EdgeBoxFullStatus $latest $auditPlan 'fixture')) 'changed LP plan'
    $latest.GuestIndexes=@(2,3);$latest.AtUtc=[datetime]::UtcNow.AddMinutes(-8).ToString('o')
    Check (-not (Test-EdgeBoxFullStatus $latest $auditPlan 'fixture')) 'expired status'
    $bootTrigger=@{Enabled=$true;CimClass=@{CimClassName='MSFT_TaskBootTrigger'}}
    $timerTrigger=@{Enabled=$true;CimClass=@{CimClassName='MSFT_TaskTimeTrigger'};Repetition=@{Interval='PT5M'};StartBoundary=[datetime]::Now.AddMinutes(5).ToString('o')}
    Check (Test-EdgeBoxBootRepeat @{Triggers=@($bootTrigger,$timerTrigger)}) '5 minute timer even before next reboot'
    Check (-not (Test-EdgeBoxBootRepeat @{Triggers=@($bootTrigger)})) 'boot alone is insufficient'
    $timerTrigger.Repetition.Duration='PT1H'
    Check (-not (Test-EdgeBoxBootRepeat @{Triggers=@($bootTrigger,$timerTrigger)})) 'timer must not expire'
    # Only construct the real Windows objects in memory. No task registration.
    $bootTrigger=New-ScheduledTaskTrigger -AtStartup
    $timerTrigger=New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Minutes 5)
    Check (Test-EdgeBoxBootRepeat @{Triggers=@($bootTrigger,$timerTrigger)}) 'Windows trigger representation'
    # Execute the actual stage-two orchestration; all host mutation boundaries are mocked.
    function Get-HvSchedulerType { $script:actualScheduler }
    function Get-BcdHvSettings { [pscustomobject]@{SchedulerType=$script:bcdScheduler;RootProc=$script:rootCount} }
    function Invoke-CpuGroups([string]$Exe,[string[]]$CgArgs) {
        if ($CgArgs[0] -ne 'GetCpuTopology') { throw 'unexpected command' }
        [pscustomobject]@{Ok=$script:topologyOk;Output=$script:liveTable}
    }
    function Get-EdgeBoxCpuHostBootId { $script:bootId }
    function Write-PinLog { }
    function Say { }
    function Write-FullStatus($H) { $script:fullStatus=$H }
    function Get-SavedConfig { $script:savedConfig }
    function Save-Config($Obj) { $script:savedConfig=$Obj }
    function Unregister-ScheduledTask { }
    function Stop-WatchTask { }
    function Find-CpuGroupsExe { 'fixture' }
    function Get-VMProcessor { [pscustomobject]@{Count=$script:processorCount} }
    function Set-VMProcessor { throw 'Unexpected processor mutation' }
    function Start-VM($VM) {
        if ($script:startFails) { throw 'simulated start failure' }
        $script:started += [string]$VM.Id
        $script:vm.State='Running'
    }
    function Invoke-FullBind {
        $script:bindCalls++
        [pscustomobject]@{Bound=($script:bindOk -and ($script:bindCalls -lt $script:failAt));Message='fixture binding result'}
    }
    $Scheduler='core';$NoReserve=$true;$PrepareOnly=$false;$AllowMissingVM=$false
    $hostLps=@(0..([Environment]::ProcessorCount-1))
    $guestLps=@($hostLps.Count,($hostLps.Count+1))
    function Reset-StageFixture {
        Reset-GroupFixture
        $script:vm | Add-Member NoteProperty AutomaticStartAction 'Nothing'
        $script:actualScheduler='core'; $script:bcdScheduler='core'; $script:Scheduler='core'
        $script:rootCount=$hostLps.Count
        $script:liveTable = "LpIndex NodeNumber PackageId CoreId RootVpIndex`n------- ---------- --------- ------ -----------"
        foreach ($lp in $hostLps) { $script:liveTable += "`n$lp 0 0 $lp $lp" }
        foreach ($lp in $guestLps) { $script:liveTable += "`n$lp 0 0 $lp -1" }
        $script:topologyOk=$true
        $script:processorCount=2
        $script:bootId='fixture-boot';$script:startFails=$false
        $script:savedConfig=[pscustomobject]@{Mode='full';VMName=$name;VMId=[string]$id;ManageVmStart=$true}
        $script:started=@();$script:bindCalls=0;$script:bindOk=$true;$script:failAt=[int]::MaxValue
    }
    Reset-StageFixture
    foreach ($requested in 'core','classic') {
        foreach ($actual in 'core','classic') {
            Reset-StageFixture
            $Scheduler=$requested; $bcdScheduler=$requested; $actualScheduler=$actual
            $topologyOk=$false
            Check (-not (Invoke-FullStage2 $hostLps $guestLps $false)) 'all scheduler paths must require topology'
            $topologyOk=$true; $valid=$liveTable
            $liveTable=$valid.Replace("$($guestLps[0]) 0 0 $($guestLps[0]) -1","$($guestLps[0]) 0 0 0 -1")
            Check (-not (Invoke-FullStage2 $hostLps $guestLps $false)) 'shared physical core must fail even for a matching scheduler'
            $liveTable=$valid; $rootCount++
            Check (-not (Invoke-FullStage2 $hostLps $guestLps $false)) 'BCD mismatch'
            Check (-not $started.Count -and -not $bindCalls) 'no bind before physical proof'
            $rootCount--
            $expected=($requested -eq 'core' -or $actual -eq 'classic')
            Check ((Invoke-FullStage2 $hostLps $guestLps $false) -eq $expected) 'only core to classic fallback allowed'
        }
    }
    Reset-StageFixture
    $RefreshFull=$true
    Check (-not (Invoke-FullStage2 $hostLps $guestLps $false) -and !$started.Count -and !$bindCalls) 'refresh cannot start or reconfigure an offline VM'
    $vm.State='Running'
    Check ((Invoke-FullStage2 $hostLps $guestLps $false) -and !$started.Count -and $fullStatus.Source -eq 'refresh') 'refresh verifies running VM without startup'
    $RefreshFull=$false
    Reset-StageFixture
    $conflict = {
        function Get-VM([string]$Name) {
            $script:vm
            if (-not $Name -and $script:bindCalls -ge 1) { [pscustomobject]@{Name='Concurrent';Id=$other;State='Running'} }
        }
        foreach ($PrepareOnly in @($true,$false)) {
            Reset-StageFixture
            $accepted=$false
            try { $accepted=Invoke-FullStage2 $hostLps $guestLps $false } catch { }
            Check (!$accepted -and !$started.Count -and !$fullStatus.Bound -and $fullStatus.OtherActiveVMs.Count -eq 1) "other VM started during I/O preparation (prepare=$PrepareOnly reason=$($fullStatus.Message))"
        }
    }
    & $conflict
    Reset-StageFixture
    $failAt=3
    Check (-not (Invoke-FullStage2 $hostLps $guestLps $false)) 'post-start drift is not success'
    Check ($started.Count -eq 1 -and $vm.State -eq 'Running' -and -not $fullStatus.Bound) 'do not power off on drift'
    Reset-StageFixture
    $overlapRejected=$false
    try { Invoke-FullStage2 $hostLps @(0,1) $false | Out-Null } catch { $overlapRejected=$true }
    Check ($overlapRejected -and -not $bindCalls -and -not $started.Count) 'overlapping saved plan must never be applied'
    $bindOk=$false
    Check (-not (Invoke-FullStage2 $hostLps $guestLps $false)) 'unverified binding must fail preparation'
    Check ($started.Count -eq 0) 'managed VM must not start after unverified binding'
    Check (-not $fullStatus.Bound) 'failure must be visible in full status'
    Reset-StageFixture
    $processorCount=3
    Check (-not (Invoke-FullStage2 $hostLps $guestLps $false)) 'an unsuccessful vCPU repair must fail'
    Check (-not $started.Count -and -not $bindCalls -and -not $fullStatus.Bound) 'a mismatched vCPU count must not start or bind'
    Reset-StageFixture
    $failAt=2
    Check (-not (Invoke-FullStage2 $hostLps $guestLps $false)) 'binding lost just before start must fail'
    Check ($started.Count -eq 0 -and -not $savedConfig.GroupBound) 'lost binding must block start and clear success status'
    Reset-StageFixture
    Check (Invoke-FullStage2 $hostLps $guestLps $false) 'verified binding permits managed start'
    Check ($started.Count -eq 1 -and $started[0] -eq [string]$id) 'managed start must use verified original VM exactly once'
    $beforeCalls=$bindCalls
    Check (Invoke-FullStage2 $hostLps $guestLps $false) 'duplicate boot command verifies running VM'
    Check ($started.Count -eq 1 -and $bindCalls -eq ($beforeCalls+1)) 'no repeated VM start for duplicate request'
    Check ($fullStatus.Source -eq 'recheck' -and $fullStatus.Bound) 'heartbeat even on fast path'
    $bindOk=$false
    Check (-not (Invoke-FullStage2 $hostLps $guestLps $false) -and -not $fullStatus.Bound -and $started.Count -eq 1) 'recheck drift invalidates status without restart'
    $bindOk=$true
    $vm.State='Off'
    Check (Invoke-FullStage2 $hostLps $guestLps $false) 'periodic validation must still work after manual shutdown'
    Check ($started.Count -eq 1 -and $vm.State -eq 'Off') 'periodic validation must respect an intentional shutdown during the same boot'
    $bootId='next-boot'
    Check (Invoke-FullStage2 $hostLps $guestLps $false) 'next host boot may start the VM again'
    Check ($started.Count -eq 2 -and $vm.State -eq 'Running') 'next host boot must start the verified VM'
    Reset-StageFixture
    $startFails=$true
    $failed=$false
    try { Invoke-FullStage2 $hostLps $guestLps $false | Out-Null } catch { $failed=$true }
    Check ($failed -and -not $savedConfig.LastVmStartBootId) 'failed startup must remain eligible for retry'
    $startFails=$false
    Check (Invoke-FullStage2 $hostLps $guestLps $false) 'successful retry may start the VM'
    Check ($started.Count -eq 1 -and $savedConfig.LastVmStartBootId -eq $bootId) 'success must record only the current boot'
    Reset-StageFixture
    $vm.State='Running'
    Check (Invoke-FullStage2 $hostLps $guestLps $false) 'an already-running VM must be recognized'
    $vm.State='Off'
    Check (Invoke-FullStage2 $hostLps $guestLps $false) 'an externally started VM may remain off after manual shutdown'
    Check ($started.Count -eq 0) 'observed Running state must also suppress repeated starts'
    Reset-StageFixture
    $savedConfig | Add-Member NoteProperty ManualStopBootId $bootId
    Check (Invoke-FullStage2 $hostLps $guestLps $false) 'an explicit stop before the first timer must still allow validation'
    Check ($started.Count -eq 0) 'explicit stop before the first timer must suppress the first start'
    $bootId='next-boot'
    Check (Invoke-FullStage2 $hostLps $guestLps $false) 'explicit stop must expire on next host boot'
    Check ($started.Count -eq 1) 'the first start of the next boot must still run'
    Reset-StageFixture
    $PrepareOnly=$true
    Check (Invoke-FullStage2 $hostLps $guestLps $false) 'prepare-only verifies the plan'
    Check ($started.Count -eq 0 -and -not $savedConfig.LastVmStartBootId) 'prepare-only must leave starting to the caller and keep first start eligible'
    $PrepareOnly=$false
    Reset-StageFixture
    $savedConfig | Add-Member NoteProperty HostLps $hostLps
    $savedConfig | Add-Member NoteProperty GuestLps $guestLps
    $bindOk=$false
    $rejected=$false
    try { Start-AfterMemoryChange $vm } catch { $rejected=$true }
    Check ($rejected -and -not $started.Count) 'memory restart must also stop on failed CPU preparation'
    $bindOk=$true
    Start-AfterMemoryChange $vm
    Check ($started.Count -eq 1 -and $started[0] -eq [string]$id) 'successful memory restart must start the verified VM exactly once'
    Reset-StageFixture
    $vm=$null;$AllowMissingVM=$true;$savedConfig=$null
    Check (-not (Invoke-FullStage2 $hostLps $guestLps $true)) 'allow-missing preconfiguration must return pending, not throw'
    Check ($fullStatus.PendingVM -and $started.Count -eq 0 -and $bindCalls -eq 0) 'missing VM must not bind or start'
    $plan=[pscustomobject]@{HostLps=$hostLps;GuestLps=@(1,2)}
    Save-FullPlan $plan $null $null $false
    Check ($savedConfig.PendingVM -and -not $savedConfig.VMId -and $savedConfig.Mode -eq 'full') 'preconfiguration must persist a pending plan without inventing a VM ID'
    $AllowMissingVM=$false
    $missingRejected=$false
    try { Invoke-FullStage2 $hostLps $guestLps $false | Out-Null } catch { $missingRejected=$true }
    Check $missingRejected 'missing VM without explicit allowance must still fail'
    Reset-StageFixture
    $savedConfig.VMId=[string]$other
    $identityRejected=$false
    try { Invoke-FullStage2 $hostLps $guestLps $false | Out-Null } catch { $identityRejected=$true }
    Check ($identityRejected -and $started.Count -eq 0 -and $bindCalls -eq 0) 'saved VM ID mismatch must fail before binding or starting'

    # Windows sees only LPs 0-19 under minroot; Hyper-V still owns all 28 LPs.
    & $cpuModule {
        $script:lpNames=@('_Total') + @(0..27 | ForEach-Object { "Hv LP $_" })
        function script:Get-CimInstance($ClassName) {
            if ($ClassName -eq 'Win32_OperatingSystem') { return [pscustomobject]@{LastBootUpTime=[datetime]'2026-01-02T03:04:05Z'} }
            $script:lpNames | ForEach-Object { [pscustomobject]@{Name=$_} }
        }
    }
    $HostLps='0-19';$GuestLps='20-27';$HostCores=0;$GuestCores=0
    $bcd=[pscustomobject]@{RootProc=20}
    $topo=[pscustomobject]@{Lps=20;Cores=12;HybridSuspected=$true;SmtPerCore=1}
    $plan=Resolve-Plan $topo 'full'
    Check (($plan.GuestLps -join ',') -eq ((20..27) -join ',')) 'full reapply must allow guest LPs hidden from the root partition'
    & $cpuModule { $script:lpNames=$script:lpNames -ne 'Hv LP 24' }
    $rejected=$false
    try { Resolve-Plan $topo 'full' | Out-Null } catch { $rejected=$true }
    Check $rejected 'gapped live hypervisor evidence must fail closed'
    Reset-StageFixture
    $vm.AutomaticStartAction='Start'
    $vm | Add-Member NoteProperty AutomaticStartDelay 10
    function Set-VM($VM,$AutomaticStartAction) { $VM.AutomaticStartAction=$AutomaticStartAction }
    Save-FullPlan $plan $vm $savedConfig $false
    $savedConfig.LastVmStartBootId='prior-boot'
    $plan.GuestLps=@(22..27)
    Save-FullPlan $plan $vm $savedConfig $false
    Check ($savedConfig.GuestLps[0] -eq 22 -and $savedConfig.ManageVmStart) 'updated plan must persist for the next boot task'
    Check ($vm.AutomaticStartAction -eq 'Nothing' -and $savedConfig.VmAutoStart.Action -eq 'Start' -and $savedConfig.VmAutoStart.Delay -eq 10) 'reapply must preserve original automatic start action and delay for undo'
    Check ($savedConfig.LastVmStartBootId -eq 'prior-boot') 'reapply for the same VM must preserve startup history'
    & $cpuModule {
        param($VM)
        $script:observed = $VM
        function script:Get-VM { $script:observed }
        function script:Enter-EdgeBoxCpuPlanLock { return [Threading.Mutex]::new($true) }
    } $vm
    # CPU file and module both live in the temporary fixture. Never touch the installed plan.
    Write-EdgeBoxCpuJson $config ([pscustomobject]@{Mode='full';VMName=$vm.Name;GuestLps=@(22..27)})
    Set-EdgeBoxManualCpuStop -VM $vm
    $marked=Get-Content $config -Raw -Encoding UTF8 | ConvertFrom-Json
    Check ($marked.VMId -eq [string]$id -and $marked.ManualStopBootId -and $marked.GuestLps[0] -eq 22) 'an explicit stop must bind the legacy plan to the confirmed identity and preserve its LPs'
    Write-EdgeBoxCpuJson $config ([pscustomobject]@{Mode='full';VMName=$vm.Name;VMId=[string]$other})
    $rejected=$false
    try { Set-EdgeBoxManualCpuStop -VM $vm } catch { $rejected=$true }
    Check $rejected 'same-name replacement must not inherit a deliberate stop mark'
    $invalid = $false
    try { Assert-EdgeBoxCpuTool $scriptPath } catch { $invalid=$true }
    Check $invalid 'unsigned fixture must not pass tool validation'
    Write-Host 'PASS: CPU preparation, LP and vCPU verification, minroot reapply, plan persistence, startup retry, deliberate stop across timer runs, missing VM preconfiguration, signature rejection'
} finally {
    Remove-Module cpu-boot -ErrorAction SilentlyContinue
    Remove-Module cpu-tool -ErrorAction SilentlyContinue
    $prefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if ([IO.Path]::GetFullPath($fixture).StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path $fixture -Leaf) -match '^EdgeBoxCpuBoot_[a-f0-9]{32}$') { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
