#requires -Version 5.1
# Synthetic Hyper-V counters only. Run the production readers with module-local CIM stubs.
$ErrorActionPreference = 'Stop'
$cpu = Import-Module (Join-Path $PSScriptRoot '..\..\console\windows-cpu-partition\cpu-tool.psm1') -Force -PassThru
$plan = @{ HostLps=0..19; GuestLps=20..27; Visible=20 }

function Check-Counter($Ok, [string]$Message) {
    if (-not $Ok) { throw $Message }
}

function New-CounterRow([string]$Name, [int]$Tick, [double]$Guest, [double]$Hv = 0) {
    [pscustomobject]@{
        Name=$Name
        Timestamp_Sys100NS=[uint64](100000000 + $Tick * 10000000)
        PercentGuestRunTime=[uint64](10000000 + $Tick * $Guest * 100000)
        PercentTotalRunTime=[uint64](20000000 + $Tick * ($Guest + $Hv) * 100000)
    }
}

function New-CounterRows([int]$Tick) {
    @{
        Lp=@(
            foreach ($i in 0..19) { New-CounterRow "Hv LP $i" $Tick 7 1 }
            foreach ($i in 20..27) { New-CounterRow "Hv LP $i" $Tick 38 4 }
        )
        Root=@(foreach ($i in 0..19) { New-CounterRow "Hv Root VP $i" $Tick 7 })
        Vp=@(foreach ($i in 0..7) { New-CounterRow "EdgeBox[2]:Hv VP $i" $Tick 38 })
    }
}

function Read-CounterRows($Rows) {
    & $cpu {
        param($Fixture)
        function Get-CimClass($ClassName, $ErrorAction) {
            $names = @{LogicalProcessor='Lp'; RootVirtualProcessor='Root'; VirtualProcessor='Vp'}
            $kind = $ClassName -replace '^Win32_PerfRawData_\*HyperVHypervisor',''
            if (-not $names.ContainsKey($kind)) { throw "Unexpected class $ClassName" }
            [pscustomobject]@{CimClassName=$names[$kind]}
        }
        function Get-CimInstance($ClassName, $ErrorAction) {
            if (-not $Fixture.ContainsKey($ClassName)) { throw "Unexpected counter $ClassName" }
            $Fixture[$ClassName]
            [pscustomobject]@{Name='_Total'}
        }
        Get-EdgeBoxCpuSample (Get-EdgeBoxCounterClasses) 'edgebox[2]'
    } $Rows
}

$a = Read-CounterRows (New-CounterRows 0)
$b = Read-CounterRows (New-CounterRows 1)
$result = Measure-EdgeBoxCpuSample $a $b @plan
Check-Counter ($result.Complete -and $result.RootExclusive -and $result.Stat.Count -eq 28) '20 Windows LPs and 8 exclusive guest LPs'
Check-Counter ($result.RootAverage -eq 7 -and $result.VmAverage -eq 38) 'VP averages exclude hypervisor time'
foreach ($i in 20..27) {
    $s = $result.Stat[$i]
    Check-Counter ($s.Total -eq 42 -and $s.Vm -eq 38 -and $s.Hv -eq 4 -and $s.Win -eq 0 -and $s.Unknown -eq 0) "guest LP $i"
}

$rows = New-CounterRows 1
$rows.Lp[20] = New-CounterRow 'Hv LP 20' 1 0 4.25
$rows.Vp[0] = New-CounterRow 'EdgeBox[2]:Hv VP 0' 1 0
$result = Measure-EdgeBoxCpuSample $a (Read-CounterRows $rows) @plan
$s = $result.Stat[20]
Check-Counter ($result.Complete -and $s.Total -eq 4.25 -and $s.Hv -eq 4.25 -and $s.Win -eq 0 -and $s.Vm -eq 0) 'HV-only time on an idle guest LP'

# Do not report a VM crossing for a difference smaller than the sampling skew.
$early = New-CounterRows 0
$late = New-CounterRows 1
$early.Root[0].Timestamp_Sys100NS += 200000
$late.Root[0].Timestamp_Sys100NS += 200000
$late.Lp[0] = New-CounterRow 'Hv LP 0' 1 9 1
$result = Measure-EdgeBoxCpuSample (Read-CounterRows $early) (Read-CounterRows $late) @plan
Check-Counter ($result.Complete -and $result.Stat[0].Skew -eq 2 -and $result.Stat[0].Vm -eq 0) 'skew within the root window bound'

# With all LPs visible, 5% crossing each way cancels in an aggregate comparison.
$before = New-CounterRows 0
$after = New-CounterRows 1
foreach ($i in 20..27) {
    $before.Root += New-CounterRow "Hv Root VP $i" 0 0
    $after.Root += New-CounterRow "Hv Root VP $i" 1 0
}
$after.Lp[0] = New-CounterRow 'Hv LP 0' 1 12 1
$after.Root[20] = New-CounterRow 'Hv Root VP 20' 1 5
$result = Measure-EdgeBoxCpuSample (Read-CounterRows $before) (Read-CounterRows $after) (0..19) (20..27) -Visible 28
Check-Counter ($result.Complete -and -not $result.RootExclusive) 'valid counters do not imply minroot'
Check-Counter ($result.RootCount -eq 28 -and $result.RootAverage -eq (145.0/28)) 'divide by observed processors'
Check-Counter ($result.Stat[0].Vm -eq 5 -and $result.Stat[0].Win -eq 7) 'VM running on Windows LP'
Check-Counter ($result.Stat[20].Win -eq 5 -and $result.Stat[20].Vm -eq 33 -and $result.Stat[20].Hv -eq 4) 'Windows running on guest LP'

foreach ($kind in 'Lp','Root','Vp') {
    foreach ($fault in 'missing','duplicate','malformed','reset','stale','backward','noTime','noValue') {
        $rows = New-CounterRows 1
        $row = $rows[$kind][0]
        switch ($fault) {
            'missing'   { $rows[$kind] = @($rows[$kind] | Select-Object -Skip 1) }
            'duplicate' { $rows[$kind] += $row }
            'malformed' { $row.Name += ' invalid' }
            'reset'     { $row.PercentGuestRunTime = 0 }
            'stale'     { $row.Timestamp_Sys100NS = $a.$kind[0].Timestamp_Sys100NS }
            'backward'  { $row.Timestamp_Sys100NS = 1 }
            'noTime'    { $row.Timestamp_Sys100NS = $null }
            'noValue'   { $row.PercentGuestRunTime = $null }
        }
        $result = Measure-EdgeBoxCpuSample $a (Read-CounterRows $rows) @plan
        Check-Counter (-not $result.Complete -and -not $result.RootExclusive -and $result.Reason) "reject $kind $fault"
        if ($kind -ne 'Lp') {
            $s = $result.Stat[20]
            Check-Counter ($s.Unknown -eq 38 -and $s.Vm -eq 0 -and $s.Hv -eq 4) "preserve unattributed time for $kind $fault"
        }
    }
}

$rows = New-CounterRows 1
$rows.Lp[20] = New-CounterRow 'Hv LP 20' 1 38 -1
$result = Measure-EdgeBoxCpuSample $a (Read-CounterRows $rows) @plan
Check-Counter (-not $result.Complete -and -not $result.Stat.ContainsKey(20)) 'guest time cannot exceed total time'

# Brackets are literal characters in a VM name. EdgeBox2 is a different VM.
foreach ($tick in 0,1) {
    $rows = New-CounterRows $tick
    $rows.Vp += New-CounterRow 'EdgeBox2:Hv VP 0' $tick 2
    $sample = Read-CounterRows $rows
    Check-Counter ($sample.Vp.Count -eq 8 -and $sample.OtherVpCount -eq 1) 'match exact VM name without wildcard expansion'
    $pair = @($a,$b)
    $pair[$tick] = $sample
    $result = Measure-EdgeBoxCpuSample $pair[0] $pair[1] @plan
    Check-Counter (-not $result.Complete -and -not $result.RootExclusive -and $result.VpOk) "other VM at endpoint $tick"
    Check-Counter ($result.Stat[20].Vm -eq 0 -and $result.Stat[20].Unknown -eq 38) 'do not credit other VMs to the target'
}
Write-Host 'PASS: CPU counters, HV time, simultaneous crossings, missing evidence and exact VM identity'
