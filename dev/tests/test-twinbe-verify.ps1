#requires -Version 5.1
# Exercise only read-only functions with synthetic VM, topology and counter data.
$ErrorActionPreference = 'Stop'
& {
    $cpu = Join-Path $PSScriptRoot '..\..\console\windows-cpu-partition'
    $path = Join-Path $cpu 'cpu-partition.ps1'
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
    function Check-Verification($Ok, [string]$Reason) {
        if (-not $Ok) { throw "$Reason ($($lines -join ' / '))" }
    }

    # Run the parameter guard alone. Never invoke the actual Apply/Undo branches.
    $guard = @($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.IfStatementAst] })[0]
    $validate = [scriptblock]::Create($ast.ParamBlock.Extent.Text + [char]10 + $guard.Extent.Text)
    & $validate -Verify -Seconds 1 -VerifyDirectory $cpu
    foreach ($params in @(@{Verify=$true;Apply=$true},@{Verify=$true;Undo=$true},@{Verify=$true;RefreshFull=$true},
            @{Verify=$true;BootApply=$true},@{Verify=$true;MemoryGB=12},@{Verify=$true;Seconds=0},@{VerifyDirectory=$cpu})) {
        $rejected = $false
        try { & $validate @params } catch { $rejected = $true }
        Check-Verification $rejected "reject mixed arguments $($params.Keys)"
    }

    Import-Module (Join-Path $cpu 'cpu-tool.psm1') -Force -ErrorAction Stop
    $names = @('Get-LiveFullPlacement','Show-CpuVerificationTask','Show-RuntimeAffinity','Show-CpuMeasurement','Invoke-CpuVerification',
        'Assert-LiteralVMName','ConvertTo-LpRangeText','Get-FullPlanVM','Assert-OnlyEdgeBoxActive','Assert-FullLayout',
        'Invoke-FullBind','Get-VmGroupId','Get-FullGroupState','Assert-FullMembers')
    foreach ($node in $ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in $names},$true)) {
        . ([scriptblock]::Create($node.Extent.Text.Replace('[Environment]::ProcessorCount','$fixture.Visible')))
    }
    $VMName = 'Test VM'
    $vmId = [guid]::NewGuid()
    $other = [guid]::NewGuid()
    $BootTaskName = 'CpuPartition-Boot'
    $PinTaskName = 'CpuPartition-Pin'
    $GroupId = 'b0edb0ed-c01e-4a11-8000-0000000000e1'
    $NullGroupId = [guid]::Empty.ToString()
    $Seconds = 1
    $ToolsDir = Join-Path $cpu 'fixture-tools'
    $lines = [Collections.Generic.List[string]]::new()
    $calls = [Collections.Generic.List[string]]::new()
    $topology = "LpIndex NodeNumber PackageId CoreId RootVpIndex`n------- ---------- --------- ------ -----------"
    foreach ($i in 0..27) {
        $core = if ($i -lt 16) { [math]::Floor($i/2) } else { $i-8 }
        $root = if ($i -lt 20) { $i } else { -1 }
        $topology += "`n$i 0 0 $core $root"
    }
    function Write-Host($Object,$ForegroundColor) { $lines.Add([string]$Object) }
    function Start-Sleep($Seconds) {}
    function Get-SavedConfig {
        $fixture.Reads++
        $guest = if ($scenario -eq 'change' -and $fixture.Reads -gt 1) { 21..27 } else { 20..27 }
        [pscustomobject]@{Mode=$fixture.Mode; VMName=$VMName; VMId=$vmId; HostLps=0..19; GuestLps=$guest
            PendingReboot=($scenario -eq 'pending'); Scheduler='core'}
    }
    function Get-ScheduledTask($TaskName,$TaskPath) {
        $fixture.Task=$TaskName
        [pscustomobject]@{State='Ready';Settings=@{Enabled=$true}}
    }
    function Get-ScheduledTaskInfo($TaskName,$TaskPath) { [pscustomobject]@{LastTaskResult=0} }
    function Test-EdgeBoxBootRepeat($Task) { $true }
    function Get-HvSchedulerType { $fixture.Scheduler }
    function Get-BcdHvSettings { @{SchedulerType='core';RootProc=$fixture.RootProc} }
    function Get-VM($Name) {
        [pscustomobject]@{ Name=$VMName; Id=$fixture.Id; State=$fixture.State }
        if ($scenario -eq 'other' -and -not $Name) { [pscustomobject]@{Name='Other';Id=$other;State='Running'} }
    }
    function Get-VMProcessor($VM) { [pscustomobject]@{Count=$fixture.Vcpus} }
    function Get-VmProcesses($Name) { @{Vm=@{Id=$vmId};Vmwp=@{ProcessId=22};Vmmem=@{ProcessId=23}} }
    function Open-RuntimeProcess($Record,$ExpectedName) {
        $p = [pscustomobject]@{ProcessorAffinity=267386880}
        $p | Add-Member ScriptMethod Dispose {}
        return $p
    }
    function Test-Path($LiteralPath,$PathType) {
        return ($LiteralPath -eq (Join-Path $ToolsDir 'CpuGroups.exe') -and $scenario -ne 'missing')
    }
    function Assert-EdgeBoxCpuTool($Path) {
        if ($scenario -eq 'unsigned') { throw 'signature' }
        $fixture.Verified=$Path
    }
    function Invoke-CpuGroups($Exe,$CgArgs) {
        $calls.Add($CgArgs[0])
        if ($Exe -ne $fixture.Verified) { throw 'unverified binary' }
        $out = switch ($CgArgs[0]) {
            'GetCpuTopology' { $fixture.Table }
            'GetVmGroup' { "VmName VmId CpuGroupId`n$VMName $vmId $GroupId" }
            'GetGroups' { "CpuGroupId CpuCap LpIndexes`n$GroupId 65536 $($fixture.Lps -join ',')" }
            'GetGroupVms' { "CpuGroupId VmName VmId`n$GroupId $VMName $vmId" }
            default { throw "unexpected command $($CgArgs[0])" }
        }
        [pscustomobject]@{Ok=$true;Output=$out}
    }
    function Get-EdgeBoxCounterClasses { @{} }
    function Get-EdgeBoxCpuSample($Classes,$Name) { @{} }
    function Measure-EdgeBoxCpuSample($A,$B,$Hosts,$Guests) {
        $stat=@{}
        foreach ($i in $Hosts) { $stat[$i]=@{Win=10.0;Vm=0.0;Hv=1.0;Unknown=0.0;Total=11.0} }
        foreach ($i in $Guests) { $stat[$i]=@{Win=0.0;Vm=38.0;Hv=4.0;Unknown=0.0;Total=42.0} }
        if ($scenario -eq 'unknown') { $stat[20].Unknown=38; $stat[20].Vm=0 }
        if ($scenario -eq 'missing-lp') { $stat.Remove(20) }
        if ($scenario -eq 'runtime') {
            Check-Verification ($lines -match 'vmmem .*20-27') 'runtime process mask'
            foreach ($i in $Hosts) { $stat[$i].Vm=2; $stat[$i].Total=13 }
            foreach ($i in $Guests) { $stat[$i].Win=5; $stat[$i].Total=47 }
        }
        [pscustomobject]@{Stat=$stat;Complete=($scenario -ne 'incomplete');RootExclusive=($scenario -notin 'runtime','root-vp')}
    }
    foreach ($scenario in @('ok','classic','pending','root','visible','bcd','other','id','stopped','unsigned','missing',
            'share','remap','mismatch','vcpus','change','root-vp','unknown','incomplete','missing-lp','runtime')) {
        $lines.Clear()
        $calls.Clear()
        $fixture = @{ Mode='full'; Id=$vmId; State='Running'; Scheduler='core'; Visible=20; RootProc=20
            Lps=20..27; Table=$topology; Vcpus=8; Reads=0 }
        switch ($scenario) {
            'runtime' { $fixture.Mode='runtime' }
            'classic' { $fixture.Scheduler='classic' }
            'root' { $fixture.Scheduler='root' }
            'visible' { $fixture.Visible=28 }
            'bcd' { $fixture.RootProc=16 }
            'id' { $fixture.Id=$other }
            'stopped' { $fixture.State='Off' }
            'share' { $fixture.Table=$topology.Replace('20 0 0 12 -1','20 0 0 11 -1') }
            'remap' { $fixture.Table=$topology.Replace('20 0 0 12 -1','20 0 0 12 20') }
            'mismatch' { $fixture.Lps=19..26 }
            'vcpus' { $fixture.Vcpus=4 }
        }
        $result = Invoke-CpuVerification
        Check-Verification ($result -is [bool] -and $result -eq ($scenario -in 'ok','classic','runtime')) "unexpected result $scenario"
        Check-Verification (-not @($calls | Where-Object { $_ -notin 'GetCpuTopology','GetVmGroup','GetGroups','GetGroupVms' }).Count) 'no mutation'
        if ($scenario -eq 'runtime') {
            Check-Verification ($fixture.Task -eq $PinTaskName -and -not $calls.Count) 'runtime task only'
            Check-Verification (($lines -match '平均.*Windows 5[.,]00%') -and ($lines -match '平均.*Edge Box 2[.,]00%')) 'both directions'
        } else {
            Check-Verification ($fixture.Task -eq $BootTaskName) 'full task'
        }
        if ($scenario -in 'ok','classic','root-vp','incomplete','unknown','missing-lp') {
            Check-Verification (($calls -join ',') -eq 'GetCpuTopology,GetVmGroup,GetGroups,GetGroupVms') 'live checks independent of counters'
        }
        if ($scenario -eq 'ok') {
            Check-Verification ($lines -match '平均.*Windows 0[.,]00% / Hyper-V 4[.,]00%') 'hypervisor cost is separate'
        }
    }
}
Write-Host 'PASS: read-only CPU verification, live full placement, task selection and load summaries'
