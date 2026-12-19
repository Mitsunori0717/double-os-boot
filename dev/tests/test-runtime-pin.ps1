#requires -Version 5.1
# No Hyper-V, affinity, scheduled task or filesystem changes. Only the extracted functions run.
$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$path = Join-Path $root 'console/windows-cpu-partition/cpu-partition.ps1'
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors)
if ($errors.Count) { throw ($errors.Message -join ' / ') }
$names = @('Get-VmProcesses','Open-RuntimeProcess','Get-LpMask','Get-RuntimeMasks','ConvertTo-LpRangeText',
           'Set-RuntimePin','Write-RuntimeResult','Invoke-HostContainment')
foreach ($f in $ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in $names}, $false)) {
    # Four synthetic LPs, even on a CI host with only one CPU.
    . ([scriptblock]::Create($f.Extent.Text.Replace('[Environment]::ProcessorCount','4')))
}
function Check($Test, $Reason) { if (-not $Test) { throw $Reason } }

$VMName = 'Edge Box'
$expected = [guid]::NewGuid()
$start = [datetime]::UtcNow
function New-FakeProcess([int]$Id,[string]$Name,[datetime]$Time) {
    $obj = [pscustomobject]@{
        Id=$Id; ProcessName=$Name; StartTime=$Time; Handle=[IntPtr]1; HasExited=$false
        ProcessorAffinity=[IntPtr]15; PriorityClass='Normal'; Disposed=$false; Drift=$false; Reads=0
    }
    $obj | Add-Member ScriptMethod Refresh {
        $this.Reads++
        if ($this.Drift) { $this.ProcessorAffinity=[IntPtr]15 }
    }
    $obj | Add-Member ScriptMethod Dispose { $this.Disposed=$true }
    return $obj
}
function Reset-Fixture {
    $script:vms = @([pscustomobject]@{Name=$VMName; Id=$expected; State='Running'})
    $script:workers = @([pscustomobject]@{CommandLine="vmwp.exe {$expected}"; ProcessId=111; CreationDate=$start})
    $script:children = @([pscustomobject]@{Name='vmmem'; ProcessId=222; ParentProcessId=111; CreationDate=$start.AddSeconds(1)})
    $script:processes = @{
        111 = New-FakeProcess 111 'vmwp' $start
        222 = New-FakeProcess 222 'vmmem' $start.AddSeconds(1)
    }
}
function Get-VM { [CmdletBinding()] param() $script:vms }
function Get-CimInstance {
    [CmdletBinding()] param($ClassName,$Filter)
    if ($Filter -eq "Name='vmwp.exe'") { return $script:workers }
    if ($Filter -eq "Name LIKE 'vmmem%'") { return $script:children }
    throw "Unexpected process query $Filter"
}
function Get-Process {
    [CmdletBinding()] param([int]$Id)
    if ($PSBoundParameters.ContainsKey('Id')) { return $script:processes[$Id] }
    return $script:processes.Values
}
function Write-PinLog([string]$Text) { $script:lastLog=$Text }
function Write-CpuAudit($Mode,$Entry) { $script:auditMode=$Mode; $script:audit=$Entry }
function Pin { Set-RuntimePin @(0,1) @(2,3) $true $expected }
function Check-Rejected($Reason) {
    Check ((Pin) -like 'fail:*') $Reason
    Check ([int64]$processes[111].ProcessorAffinity -eq 15 -and [int64]$processes[222].ProcessorAffinity -eq 15) "$Reason mutated a process"
}
Reset-Fixture
$children += [pscustomobject]@{Name='VmmemWSL'; ProcessId=333; ParentProcessId=999; CreationDate=$start}
$ok = Pin
Check ($ok -like 'ok:*') "valid pair rejected ($ok)"
Check ([int64]$processes[111].ProcessorAffinity -eq 3 -and [int64]$processes[222].ProcessorAffinity -eq 12) 'both masks required'
Check ($processes[111].Reads -and $processes[222].Reads -and $processes[222].PriorityClass -eq 'High') 'read both masks after assignment'
Check ($processes[111].Disposed -and $processes[222].Disposed) 'release both handles'
Reset-Fixture; $vms=@(); Check ((Pin) -like 'skip:*') 'absent VM must skip'
Reset-Fixture; $vms[0].State='Off'; Check ((Pin) -like 'skip:*') 'stopped VM must skip'
Reset-Fixture; $vms += $vms[0]; Check-Rejected 'duplicate VM name'
Reset-Fixture; $vms[0].Id=[guid]::NewGuid(); $workers[0].CommandLine="vmwp.exe $($vms[0].Id)"; Check-Rejected 'replaced VM'
Reset-Fixture; $workers[0].CommandLine="vmwp.exe $($expected)0"; Check-Rejected 'partial GUID'
Reset-Fixture; $workers += $workers[0]; Check-Rejected 'ambiguous worker'
Reset-Fixture; $workers=@(); Check-Rejected 'only one unrelated vmmem'
Reset-Fixture; $children[0].Name='VmmemWSL'; Check-Rejected 'WSL must be excluded'
Reset-Fixture; $children[0].ParentProcessId=999; Check-Rejected 'wrong parent'
Reset-Fixture; $children += $children[0]; Check-Rejected 'ambiguous children'
Reset-Fixture; $children[0].CreationDate=$start.AddSeconds(-1); Check-Rejected 'child older than parent'
Reset-Fixture; $processes[222].StartTime=$start.AddSeconds(2); Check-Rejected 'reused child PID'
Reset-Fixture; $processes[111].StartTime=$start.AddSeconds(2); Check-Rejected 'reused worker PID'
Reset-Fixture; $processes[222].HasExited=$true; Check-Rejected 'exited child'
Reset-Fixture; $processes[111].Drift=$true; Check ((Pin) -like 'fail:*') 'worker readback mismatch'
Reset-Fixture; $processes[222].Drift=$true; Check ((Pin) -like 'fail:*') 'child readback mismatch'
Reset-Fixture
Check ((Set-RuntimePin @(0,1) @(1,2) $false $expected) -like 'fail:*') 'overlap'
Check ((Set-RuntimePin @(0,1) @(-1) $false $expected) -like 'fail:*') 'negative LP'
Check ((Set-RuntimePin @(0,1) @(4) $false $expected) -like 'fail:*') 'out-of-range LP'
$processes[333]=New-FakeProcess 333 'VmmemWSL' $start
$processes[444]=New-FakeProcess 444 'unreadable' $start
$processes[444].Drift=$true
$processes[555]=New-FakeProcess 555 'workload' $start
$skip=@{}
$r=Invoke-HostContainment 3 12 $skip @{}
Check ($r.Pinned -eq 1 -and $r.Contained -eq 1 -and [int64]$processes[555].ProcessorAffinity -eq 3) 'watch host readback'
Check ($r.Unpinnable -contains 'unreadable') 'watch must not count failed readback'
Check ([int64]$processes[111].ProcessorAffinity -eq 15 -and [int64]$processes[222].ProcessorAffinity -eq 15 -and
       [int64]$processes[333].ProcessorAffinity -eq 15) 'other VM processes excluded from general sweep'
$plan=@{VMName=$VMName;VMId=$expected;HostLps=@(0,1);GuestLps=@(2,3)}
foreach ($result in 'ok','skip','fail') {
    Write-RuntimeResult 'Watch' $plan ($result+': fixture') $r.Unpinnable
    if ($result -eq 'ok') { Check ($audit.HostSweep -eq 'partial') 'process pin success does not mean all host processes pinned' }
    else { Check ($audit.HostSweep -eq 'not_checked') 'no sweep when VM unverified' }
    Check ($auditMode -eq 'runtime' -and $audit.Result -eq $result -and $audit.VMId -eq [string]$expected -and
           $audit.HostLps -eq '0-1' -and $audit.GuestLps -eq '2-3' -and
           $audit.Unpinnable -contains 'unreadable' -and $lastLog -like "Watch: $result*") 'audit result'
}
Write-Host 'Runtime process identity, readback, watch and audit checks passed.'
