#requires -Version 5.1
# Extract production functions; no entry point, physical device or live VM runs.
$ErrorActionPreference='Stop'
$hostDirectory=Split-Path $PSScriptRoot -Parent
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $hostDirectory '02-start-field-vm.ps1'),[ref]$tokens,[ref]$errors)
if($errors.Count){throw ($errors|Out-String)}
$definitions=@($ast.FindAll({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst]},$true)|Where-Object Name -in @('Get-PassthroughDisks','Test-DiskReady'))
$module=Import-Module (Join-Path $hostDirectory 'vm-create-safety.psm1') -Force -PassThru
try{
    & $module {
        param($Definitions)
        foreach($definition in $Definitions){Invoke-Expression $definition.Extent.Text}
        $script:Assertions=0
        function Check($condition,$message){if(-not $condition){throw ('START TEST FAILED: '+$message)};$script:Assertions++}
        function Refuses([scriptblock]$action,$message){$failed=$false;try{&$action|Out-Null}catch{$failed=$true};Check $failed $message}
        function Reset-Fixture {
            $script:vm=[pscustomobject]@{Name='EdgeBox';Id='selected';State='Off'}
            $script:other=[pscustomobject]@{Name='Other';Id='other';State='Off'}
            $script:Vms=@($script:vm)
            $script:Disk=[pscustomobject]@{Number=7;UniqueId='original';Size=[uint64]8192;SerialNumber='serial';IsBoot=$false;IsSystem=$false;IsOffline=$false}
            $script:Drives=@{selected=@([pscustomobject]@{Id='main';VMId='selected';DiskNumber=7});other=@()}
            $script:Partitions=@();$script:SystemNumber=0;$script:QueryFailure=''
            $script:DetachOthers=$false;$script:OfflineCalls=0;$script:Removed=@();$script:DiskQueries=0
            $script:ChangeDisk=$false;$script:NoOfflineEffect=$false;$script:OwnerStarts=$false
        }
        function Get-Disk {
            if($script:QueryFailure -eq 'disk'){throw 'disk query denied'}
            $script:DiskQueries++
            if($script:ChangeDisk -and $script:DiskQueries -gt 1){$script:Disk.UniqueId='replacement'}
            $script:Disk
        }
        function Get-Partition {
            param($DriveLetter,$DiskNumber)
            if($script:QueryFailure -eq 'partition'){throw 'partition query denied'}
            if($DriveLetter){[pscustomobject]@{DiskNumber=$script:SystemNumber}}else{$script:Partitions}
        }
        function Get-VM {
            param($Id)
            if($script:QueryFailure -eq 'vm'){throw 'VM query denied'}
            if($Id){
                if($Id -eq 'other' -and $script:OwnerStarts){$script:other.State='Running'}
                @($script:Vms|Where-Object Id -eq $Id)
            }else{$script:Vms}
        }
        function Get-VMHardDiskDrive {
            param($VM,$VMName)
            if($script:QueryFailure -eq 'attachment'){throw 'attachment query denied'}
            $owner=if($VM){$VM}else{@($script:Vms|Where-Object Name -eq $VMName)[0]}
            $script:Drives[[string]$owner.Id]
        }
        function Remove-VMHardDiskDrive {
            [CmdletBinding()]param($VMHardDiskDrive)
            $script:Removed+=([string]$VMHardDiskDrive.Id)
            $script:Drives[[string]$VMHardDiskDrive.VMId]=@($script:Drives[[string]$VMHardDiskDrive.VMId]|Where-Object Id -ne $VMHardDiskDrive.Id)
        }
        function Set-Disk {
            param($Number,$IsOffline)
            Check ($Number -eq 7 -and $IsOffline -eq $true) 'only selected disk may be offlined'
            $script:OfflineCalls++
            if(-not $script:NoOfflineEffect){$script:Disk.IsOffline=$true}
        }
        function Start-VM {throw 'LIVE_START_FORBIDDEN'}
        function Stop-VM {throw 'LIVE_STOP_FORBIDDEN'}
        function Remove-VM {throw 'LIVE_VM_REMOVE_FORBIDDEN'}

        foreach($failure in @('disk','partition','vm','attachment')){
            Reset-Fixture;$script:QueryFailure=$failure
            Refuses {Test-DiskReady -Fix} ('query failure closes repair: '+$failure)
            Check ($script:OfflineCalls -eq 0 -and $script:Removed.Count -eq 0) 'unreadable state causes no repair mutation'
        }
        foreach($system in @('boot','system','current')){
            Reset-Fixture
            if($system -eq 'boot'){$script:Disk.IsBoot=$true}
            if($system -eq 'system'){$script:Disk.IsSystem=$true}
            if($system -eq 'current'){$script:SystemNumber=7}
            Refuses {Test-DiskReady -Fix} ('host disk rejected: '+$system)
            Check ($script:OfflineCalls -eq 0 -and $script:Removed.Count -eq 0) 'host disk never changed'
        }
        foreach($partition in @(@{DriveLetter='D';AccessPaths=@()},@{DriveLetter='';AccessPaths=@('D:\Mounted\')})){
            Reset-Fixture;$script:Partitions=@([pscustomobject]$partition)
            Refuses {Test-DiskReady -Fix} 'mounted data disk rejected'
            Check ($script:OfflineCalls -eq 0) 'mounted data disk never offlined'
        }
        Reset-Fixture;$script:vm.State='Running'
        Refuses {Test-DiskReady -Fix} 'running selected VM cannot be repaired'
        Reset-Fixture;$script:Vms+=$script:other;$script:Drives.other=@([pscustomobject]@{Id='foreign';VMId='other';DiskNumber=7})
        Check (@(Test-DiskReady -Fix).Count -gt 0) 'other owner without DetachOthers remains blocked'
        Check ($script:OfflineCalls -eq 0 -and $script:Removed.Count -eq 0) 'blocked ownership prevents even offline mutation'
        $script:DetachOthers=$true;$script:other.State='Running'
        Check (@(Test-DiskReady -Fix).Count -gt 0) 'running other owner remains blocked even with DetachOthers'
        Check ($script:OfflineCalls -eq 0 -and $script:Removed.Count -eq 0) 'running other VM remains untouched'
        $script:other.State='Off';$script:OwnerStarts=$true
        Refuses {Test-DiskReady -Fix} 'owner starting after plan blocks detach'
        Check ($script:Removed.Count -eq 0 -and $script:OfflineCalls -eq 0) 'owner state rechecked before mutation'
        Reset-Fixture;$script:ChangeDisk=$true
        Refuses {Test-DiskReady -Fix} 'replaced disk at same number blocked'
        Check ($script:OfflineCalls -eq 0) 'disk identity rechecked before offline'
        Reset-Fixture;$script:NoOfflineEffect=$true
        Refuses {Test-DiskReady -Fix} 'offline operation must be confirmed by readback'
        Reset-Fixture
        $null=Test-DiskReady -Fix
        Check ($script:OfflineCalls -eq 1 -and @(Test-DiskReady).Count -eq 0) 'valid idle disk still repaired'
        Reset-Fixture;$script:DetachOthers=$true;$script:Vms+=$script:other
        $script:Drives.selected+=([pscustomobject]@{Id='duplicate';VMId='selected';DiskNumber=7})
        $script:Drives.other=@([pscustomobject]@{Id='foreign';VMId='other';DiskNumber=7})
        Check (@(Test-DiskReady).Count -ge 3) 'read-only diagnosis reports duplicate/other owner/online state'
        Check ($script:OfflineCalls -eq 0 -and $script:Removed.Count -eq 0) 'diagnosis never repairs'
        $null=Test-DiskReady -Fix
        Check (($script:Removed -join ',') -eq 'duplicate,foreign' -and $script:OfflineCalls -eq 1) 'explicit repair retains one selected attachment and detaches only planned stopped owners'
        Check (@(Test-DiskReady).Count -eq 0) 'successful repair passes independent diagnostic readback'
        Write-Output ('PASS start/repair safety assertions='+$script:Assertions+'; mocked devices and VMs only')
    } $definitions
}finally{Remove-Module $module -Force}

$shutdown=Import-Module (Join-Path $hostDirectory 'vm-shutdown.psm1') -Force -PassThru
try{
    & $shutdown {
        $script:Scenario='renamed';$script:StopCalls=0;$script:Queries=@()
        function Get-VM {
            param($Id)
            $script:Queries+=([string]$Id)
            if(-not $Id){return [pscustomobject]@{Name='EdgeBox';Id='original';State='Running'}}
            if($script:Scenario -eq 'replacement'){return [pscustomobject]@{Name='EdgeBox';Id='replacement';State='Off'}}
            return [pscustomobject]@{Name='Renamed';Id='original';State='Off'}
        }
        function Stop-VM {
            [CmdletBinding()]param($VM,[switch]$AsJob,[switch]$Confirm)
            if($VM.Id -ne 'original' -or -not $AsJob){throw 'shutdown must bind the selected VM object and remain asynchronous'}
            $script:StopCalls++;[pscustomobject]@{State='Completed'}
        }
        function Remove-Job {}
        function Stop-Job {}
        Wait-EdgeBoxShutdown -VMName EdgeBox -ExpectedVmId original -Log {}
        if($script:StopCalls -ne 1 -or $script:Queries[-1] -ne 'original'){throw 'rename must not change shutdown target'}
        $script:Scenario='replacement';$failed=$false
        try{Wait-EdgeBoxShutdown -VMName EdgeBox -Log {}}catch{$failed=$true}
        if(-not $failed){throw 'replacement VM Off must not confirm original shutdown'}
        $script:StopCalls=0;$failed=$false
        try{Wait-EdgeBoxShutdown -VMName EdgeBox -ExpectedVmId another -Log {}}catch{$failed=$true}
        if(-not $failed -or $script:StopCalls -ne 0){throw 'changed initial VM identity must stop before shutdown request'}
        Write-Output 'PASS shutdown identity retention across rename/replacement; mocked VMs only'
    }
}finally{Remove-Module $shutdown -Force}

# Run the production start branch with CPU preparation substituted. Its failure
# must stop before Start-VM; successful preparation must start the selected ID once.
$startBranch=@($ast.EndBlock.Statements|Where-Object {
    $_ -is [Management.Automation.Language.IfStatementAst] -and
    $_.Clauses[0].Item1.Extent.Text.Contains('$vm.State -ne "Running"')
})
if($startBranch.Count -ne 1){throw 'start workflow could not be identified'}
$body=$startBranch[0].Clauses[0].Item2.Extent.Text
$body=$body.Substring(1,$body.Length-2).Replace('$PSScriptRoot',"'C:\fixture'")
& {
    param($StartBody)
    $vm=[pscustomobject]@{Name='EdgeBox';Id='selected';State='Off'};$VMName='EdgeBox'
    $script:StartCalls=0;$script:CpuFails=$true
    function Test-DiskReady {return @()}
    function Test-Path {return $false}
    function Invoke-CpuPartitionBoot {if($script:CpuFails){throw 'fixture CPU preparation failed'};return $true}
    function Start-VM {param($VM) if($VM.Id -ne 'selected'){throw 'wrong start target'};$script:StartCalls++}
    $run=[scriptblock]::Create($StartBody)
    $failed=$false;try{. $run}catch{$failed=$true}
    if(-not $failed -or $script:StartCalls -ne 0){throw 'CPU preparation failure must block Start-VM'}
    $script:CpuFails=$false
    . $run
    if($script:StartCalls -ne 1){throw 'successful CPU preparation must lead to exactly one start'}
    Write-Output 'PASS production start waits for CPU preparation and starts selected VM exactly once; mocks only'
} $body

# Exercise sign-in and the resolution dialog without Windows UI or a VM.
$kioskAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $hostDirectory '03-field-display-kiosk.ps1'),[ref]$null,[ref]$null)
& {
    $definition=$kioskAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-BackgroundStart'},$false)
    . ([scriptblock]::Create($definition.Extent.Text))
    $VMName='Fixture'
    $guest=[pscustomobject]@{Name=$VMName;Id=[guid]::NewGuid();State='Running';AutomaticStopAction='ShutDown';AutomaticStartAction='Nothing'}
    $cfg=@{ConsoleStartMinimized=$false}
    function Test-Path { $false }
    function Remove-Item {}
    function Log {}
    function Get-VM { $guest }
    function Open-TaskbarConsole { throw 'simulated viewer failure' }
    function Start-EdgeBoxShutdownListener($VMId,$VMName) {
        if ($VMId -ne $guest.Id -or $VMName -ne 'Fixture') { throw 'wrong listener identity' }
        $script:listenerStarts++
    }
    $script:listenerStarts=0
    Invoke-BackgroundStart
    $cfg.ConsoleStartMinimized=$true
    $guest.AutomaticStartAction='Start'
    Invoke-BackgroundStart
    if ($script:listenerStarts -ne 2) { throw 'both start modes must arm the listener even if the viewer fails' }
    $guest.AutomaticStartAction='StartIfRunning'
    Invoke-BackgroundStart
    $guest.AutomaticStartAction='Start'
    $guest.AutomaticStopAction='Save'
    Invoke-BackgroundStart
    if ($script:listenerStarts -ne 2) { throw 'preserve the configured automatic stop and start behavior' }
    Write-Output 'PASS sign-in arms the listener only for compatible automatic actions'
}

& {
    # Compile the real listener with tests for its internal predicates. No host message is sent.
    $source=[IO.File]::ReadAllText((Join-Path $hostDirectory 'session-shutdown.cs'))
    $checks=@'
public static class ShutdownChecks {
    public static void Run() {
        var yes = new IntPtr(1);
        var no = IntPtr.Zero;
        if (!EdgeBox.SessionShutdown.IsHostShutdown(yes, no, true) ||
            EdgeBox.SessionShutdown.IsHostShutdown(no, no, true) ||
            EdgeBox.SessionShutdown.IsHostShutdown(yes, no, false))
            throw new Exception("Shutdown must be confirmed by Windows");
        foreach (int flag in new int[] { 1, Int32.MinValue, 0x40000000, Int32.MinValue + 1 })
            if (EdgeBox.SessionShutdown.IsHostShutdown(yes, new IntPtr(flag), true))
                throw new Exception("Logoff and app maintenance must not stop a guest");
        Guid id = Guid.NewGuid();
        string key = id.ToString();
        if (!EdgeBox.SessionShutdown.MatchesPlan(id, "Box", key, "Box", 2, 4, 2) ||
            !EdgeBox.SessionShutdown.MatchesPlan(id, "Box", key, "Box", 2, 4, 4) ||
            EdgeBox.SessionShutdown.MatchesPlan(Guid.NewGuid(), "Box", key, "Box", 2, 4, 2) ||
            EdgeBox.SessionShutdown.MatchesPlan(id, "Box", key, "Other", 2, 4, 2) ||
            EdgeBox.SessionShutdown.MatchesPlan(id, "Box", key, "Box", 3, 4, 2) ||
            EdgeBox.SessionShutdown.MatchesPlan(id, "Box", key, "Box", 32774, 4, 2) ||
            EdgeBox.SessionShutdown.MatchesPlan(id, "Box", key, "Box", 2, 3, 2) ||
            EdgeBox.SessionShutdown.MatchesPlan(id, "Box", key, "Box", 2, 4, 3))
            throw new Exception("Only the original running guest with the expected policy is eligible");
    }
}
'@
    Add-Type -TypeDefinition ($source+[Environment]::NewLine+$checks) -ReferencedAssemblies System.Windows.Forms,System.Management
    [ShutdownChecks]::Run()
    Write-Output 'PASS Windows shutdown confirmation, guest identity and stop policy'
}

& {
    foreach ($name in @('Restart-KioskVMForResolution','Start-PreparedKioskVM')) {
        $definition=$kioskAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$false)
        . ([scriptblock]::Create($definition.Extent.Text))
    }
    $VMName='Custom VM'
    $selected=[pscustomobject]@{Name=$VMName;Id='selected';State='Running'}
    $calls=[Collections.Generic.List[string]]::new()
    function Wait-EdgeBoxShutdown($VMName,$ExpectedVmId) {
        if ($VMName -ne $selected.Name -or $ExpectedVmId -ne $selected.Id) { throw 'wrong shutdown target' }
        $calls.Add('stop')
        if ($scenario -eq 'timeout') { throw 'timeout' }
    }
    function Get-VM($Id) {
        if ($Id -ne $selected.Id) { throw 'wrong query target' }
        $idAfter = if ($scenario -eq 'replacement') { 'replacement' } else { $Id }
        [pscustomobject]@{Name=$VMName;Id=$idAfter;State='Off'}
    }
    function Set-VMVideo($VM) { if ($VM.Id -ne $selected.Id) { throw 'wrong video target' }; $calls.Add('video') }
    function Invoke-EdgeBoxCpuPreparation { $calls.Add('cpu'); if ($scenario -eq 'unbound') { throw 'unbound' }; return $true }
    function Log {}
    function Start-VM($VM) { if ($VM.Id -ne $selected.Id) { throw 'wrong start target' }; $calls.Add('start') }
    foreach ($scenario in @('timeout','replacement','unbound','normal')) {
        $calls.Clear(); $failure=$false
        try { Restart-KioskVMForResolution $selected 1920 1080 } catch { $failure=$true }
        $expected = switch ($scenario) { 'normal' {'stop,video,cpu,start'} 'unbound' {'stop,video,cpu'} default {'stop'} }
        if (($calls -join ',') -ne $expected -or $failure -ne ($scenario -ne 'normal')) { throw "Unexpected kiosk restart sequence ($scenario): $calls" }
    }
    Write-Output 'PASS resolution changes wait for the same VM to stop and confirm CPU preparation before restart'
}

# Sign-in start: when the CPU boot task owns the start, wait for it instead of running CPU
# preparation at the same time, and keep the display going when this fallback cannot start.
& {
    foreach ($name in @('Start-PreparedKioskVM','Test-CpuTaskManagesVmStart','Wait-CpuTaskVmStart','Start-KioskVMAtLogon')) {
        $definition=$kioskAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$false)
        if (-not $definition) { throw "kiosk function missing: $name" }
        . ([scriptblock]::Create($definition.Extent.Text.Replace('$PSScriptRoot',"'/fixture/windows-host'")))
    }
    function Test-EdgeBoxSystemInstalled($VM) { $true }   # FsBP インストール済みの扱い (空ストレージの保留は別に確認)
    $VMName='Custom VM'
    $selected=[pscustomobject]@{Name=$VMName;Id='selected';State='Off'}
    $calls=[Collections.Generic.List[string]]::new()
    $logs=[Collections.Generic.List[string]]::new()
    function Log([string]$m) { $logs.Add($m) }
    function Test-Path { $true }
    function Get-Content { $script:PlanJson }
    function Get-ScheduledTask($TaskName) {
        if ($TaskName -ne 'CpuPartition-Boot') { throw 'wrong task query' }
        if ($script:TaskState) { [pscustomobject]@{TaskName=$TaskName;State=$script:TaskState} }
    }
    function Get-VM($Id) {
        if ($Id -ne $selected.Id) { throw 'wrong query target' }
        $script:VmQueries++
        $state = if ($script:RunningAfter -gt 0 -and $script:VmQueries -ge $script:RunningAfter) { 'Running' } else { 'Off' }
        [pscustomobject]@{Name=$VMName;Id=$Id;State=$state}
    }
    function Start-Sleep { $script:Sleeps++ }
    function Invoke-EdgeBoxCpuPreparation { $calls.Add('cpu'); if ($script:CpuFails) { throw 'CPU preparation failed (exit 1).' }; return $true }
    function Start-VM($VM) { if ($VM.Id -ne $selected.Id) { throw 'wrong start target' }; $calls.Add('start') }
    function Reset([string]$Plan,[string]$Task,[int]$RunningAfter,[bool]$CpuFails) {
        $script:PlanJson=$Plan;$script:TaskState=$Task;$script:RunningAfter=$RunningAfter;$script:CpuFails=$CpuFails
        $script:VmQueries=0;$script:Sleeps=0;$calls.Clear();$logs.Clear()
    }
    $managed='{"Mode":"full","VMName":"Custom VM","ManageVmStart":true}'

    Reset $managed 'Running' 0 $false
    if (-not (Test-CpuTaskManagesVmStart)) { throw 'full plan with boot task must hand the start to the task' }
    foreach ($plan in @('{"Mode":"full","VMName":"Custom VM","ManageVmStart":false}','{"Mode":"full","VMName":"Other","ManageVmStart":true}','{"Mode":"runtime","VMName":"Custom VM","ManageVmStart":true}','not json')) {
        Reset $plan 'Running' 0 $false
        if (Test-CpuTaskManagesVmStart) { throw "plan must not hand the start to the task: $plan" }
    }
    Reset $managed '' 0 $false
    if (Test-CpuTaskManagesVmStart) { throw 'missing boot task must not be waited for' }

    Reset $managed 'Running' 3 $false
    $vm=Wait-CpuTaskVmStart $selected 240 30
    if ($vm.State -ne 'Running' -or $script:Sleeps -ne 2) { throw 'wait must end as soon as the task starts the VM' }
    Reset $managed 'Ready' 0 $false
    $vm=Wait-CpuTaskVmStart $selected 240 0
    if ($vm.State -ne 'Off' -or $script:Sleeps -ne 0) { throw 'wait must not continue when the boot task is idle' }
    Reset $managed 'Running' 0 $false
    $vm=Wait-CpuTaskVmStart $selected 0 0
    if ($vm.State -ne 'Off') { throw 'wait must stop at its limit' }

    # The boot task starts the VM while the display waits: no concurrent CPU preparation or start.
    Reset $managed 'Running' 2 $false
    Start-KioskVMAtLogon $selected
    if ($calls.Count -ne 0) { throw "display must leave the start to the boot task: $calls" }
    # The boot task finished without starting the VM: fall back to the prepared start.
    Reset $managed 'Ready' 0 $false
    function Wait-CpuTaskVmStart { [pscustomobject]@{Name=$VMName;Id='selected';State='Off'} }
    Start-KioskVMAtLogon $selected
    if (($calls -join ',') -ne 'cpu,start') { throw "fallback must prepare CPU before start: $calls" }
    # A failed preparation must not start the VM and must not stop the display.
    foreach ($plan in @($managed,'{"Mode":"runtime","VMName":"Custom VM"}')) {
        Reset $plan 'Ready' 0 $true
        Start-KioskVMAtLogon $selected
        if (($calls -join ',') -ne 'cpu') { throw "failed preparation must block Start-VM: $calls" }
        if (-not @($logs | Where-Object { $_ -like '*CPU preparation failed*' }).Count) { throw 'failed preparation must be logged' }
    }
    Write-Output 'PASS sign-in display waits for the CPU boot task and survives a failed fallback start without starting unpinned'
}

# Taskbar mode uses a fake window and process list. Never load user32 or run VMConnect.
class TaskbarWindowFixture {
    static [bool] $Minimized
    static [bool] $Maximized
    static [int] $ForegroundCalls
    static [bool] IsIconic([IntPtr]$h) { return [TaskbarWindowFixture]::Minimized }
    static [bool] IsZoomed([IntPtr]$h) { return [TaskbarWindowFixture]::Maximized }
    static [bool] ShowWindowAsync([IntPtr]$h, [int]$cmd) {
        if ($cmd -notin @(7,9)) { throw "unexpected window command $cmd" }
        [TaskbarWindowFixture]::Minimized = $cmd -eq 7
        [TaskbarWindowFixture]::Maximized = $false
        return $true
    }
    static [bool] SetForegroundWindow([IntPtr]$h) { [TaskbarWindowFixture]::ForegroundCalls++; return $true }
}
& {
    foreach ($name in @('Get-TaskbarConsole','Open-TaskbarConsole')) {
        $definition=$kioskAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$false)
        if (-not $definition) { throw "kiosk function missing: $name" }
        . ([scriptblock]::Create($definition.Extent.Text.Replace('BarFinder','TaskbarWindowFixture')))
    }
    $localSession=[Diagnostics.Process]::GetCurrentProcess().SessionId
    $vmconnect=Join-Path $env:SystemRoot 'System32\vmconnect.exe'
    $viewers=[Collections.Generic.List[object]]::new()
    function Add-Viewer([string]$CommandLine, [int]$SessionId=$localSession) {
        $item=[pscustomobject]@{ProcessId=$viewers.Count+1;ProcessName='vmconnect';SessionId=$SessionId;ExecutablePath=$vmconnect;
            CommandLine=$CommandLine;MainWindowHandle=[IntPtr]1;HasExited=$false}
        $item | Add-Member -MemberType ScriptMethod -Name Refresh -Value {}
        $viewers.Add($item)
    }
    function Get-CimInstance($ClassName,$Filter) {
        if ($ClassName -ne 'Win32_Process' -or $Filter -notmatch "SessionId=$localSession\b") { throw 'missing session filter' }
        $viewers
    }
    function Get-Process($Id) { $viewers[$Id-1] }
    function Start-Process($FilePath,$ArgumentList,$WindowStyle,[switch]$PassThru) {
        if ($FilePath -ne $vmconnect -or $ArgumentList -ne 'localhost "Edge Box"' -or -not $PassThru) { throw 'wrong viewer arguments' }
        $launches.Add($WindowStyle)
        Add-Viewer ('"'+$FilePath+'" '+$ArgumentList)
        $viewers[-1]
    }
    function Add-Type { throw 'native windows forbidden' }
    function Stop-Process { throw 'viewer termination forbidden' }
    function Start-Sleep {}
    function Log {}
    function Start-VM { throw 'viewer must not start a VM' }
    function Stop-VM { throw 'viewer must not stop a VM' }
    function Get-VM($Id) {
        if ($Id -ne $selected.Id) { throw 'wrong VM query' }
        [pscustomobject]@{Name=$VMName;Id=$nextId;State='Running'}
    }
    Add-Viewer 'vmconnect.exe localhost EdgeBox-Isolated-sample'
    Add-Viewer 'vmconnect.exe other-host EdgeBox'
    Add-Viewer 'vmconnect.exe localhost EdgeBox' ($localSession+1)
    if (Get-TaskbarConsole 'EdgeBox') { throw 'must ignore similar names, remote hosts and other sessions' }
    Add-Viewer 'vmconnect.exe localhost EdgeBox'
    if ((Get-TaskbarConsole 'EdgeBox').ProcessId -ne 4) { throw 'missing unquoted local viewer' }
    Add-Viewer ('"'+$vmconnect+'" "localhost" "Edge Box"')
    if ((Get-TaskbarConsole 'Edge Box').ProcessId -ne 5) { throw 'missing quoted local viewer' }

    $viewers.Clear()
    $launches=[Collections.Generic.List[string]]::new()
    [TaskbarWindowFixture]::Minimized=$false
    [TaskbarWindowFixture]::ForegroundCalls=0
    $VMName='Edge Box'
    $selected=[pscustomobject]@{Name=$VMName;Id=[guid]::NewGuid();State='Off'}
    Open-TaskbarConsole $selected -Minimized
    $selected.State='Starting'
    $nextId=[guid]::NewGuid()
    Open-TaskbarConsole $selected -Minimized
    if ($launches.Count) { throw 'a stopped or replaced VM must not open a viewer' }
    $nextId=$selected.Id
    Open-TaskbarConsole $selected -Minimized
    if (($launches -join ',') -ne 'Minimized' -or -not [TaskbarWindowFixture]::Minimized -or [TaskbarWindowFixture]::ForegroundCalls) {
        throw 'sign-in must wait for Running, minimize and leave focus alone'
    }
    $selected.State='Running'
    Open-TaskbarConsole $selected
    if ($launches.Count -ne 1 -or [TaskbarWindowFixture]::Minimized -or [TaskbarWindowFixture]::ForegroundCalls -ne 1) {
        throw 'shortcut must restore the existing connection without launching another'
    }
    [TaskbarWindowFixture]::Maximized=$true
    Open-TaskbarConsole $selected
    if ([TaskbarWindowFixture]::Maximized) { throw 'restore must return a maximized viewer to normal size' }
    $viewers.Clear()
    Open-TaskbarConsole $selected
    if (($launches -join ',') -ne 'Minimized,Normal') { throw 'shortcut must reopen a closed viewer normally' }
    Write-Output 'PASS taskbar console targets the local VM, minimizes at sign-in and restores or opens on demand; mocks only'
}
