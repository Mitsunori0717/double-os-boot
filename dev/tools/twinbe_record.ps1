#requires -Version 5.1
<#
.SYNOPSIS
    Record Windows load on a local Edge Box test host. Never starts a VM or generates load.
.DESCRIPTION
    Use a new directory on a local drive. The JSON files contain machine and VM identities.
    Exit 0 indicates a complete recording, not verified separation or a timing guarantee.
    This measures host counters only. The acquisition loop must supply its own timestamps.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ExpectedComputerName,
    [Parameter(Mandatory)][ValidateSet('full','runtime')][string]$Mode,
    [Parameter(Mandatory)][ValidateRange(1,604800)][int]$Seconds,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [string]$CpuDirectory = (Join-Path $PSScriptRoot '..\..\console\windows-cpu-partition')
)
$ErrorActionPreference = 'Stop'

function Get-LocalPath([string]$Path) {
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if ($path -notmatch '^[a-z]:\\' -or [IO.DriveInfo]::new($path.Substring(0,3)).DriveType -ne 'Fixed') {
        throw 'Use a local fixed drive.'
    }
    for ($d = [IO.DirectoryInfo]::new($path); $d; $d = $d.Parent) {
        if ($d.Exists -and ($d.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Use a direct path without links.' }
    }
    return $path
}

function Get-HostSnapshot {
    $plan = Get-Content -LiteralPath (Join-Path $CpuDirectory 'cpu-partition.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $file = if ($Mode -eq 'full') { 'cpu-full-status.json' } else { 'cpu-contain-status.json' }
    $status = $null
    $statusError = $null
    try {
        $status = Get-Content -LiteralPath (Join-Path $CpuDirectory $file) -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $status) { throw 'Empty CPU status.' }
    } catch { $statusError = $_.Exception.Message }
    $os = Get-CimInstance Win32_OperatingSystem
    $running = @(Get-VM | Where-Object { [string]$_.State -eq 'Running' } | ForEach-Object {
        [pscustomobject]@{Name=$_.Name;Id=[string]$_.Id;Vcpu=$_.ProcessorCount;UptimeSeconds=$_.Uptime.TotalSeconds}
    })
    $target = @($running | Where-Object { $_.Name -eq $plan.VMName })
    $lp = @($plan.HostLps) + @($plan.GuestLps)
    $valid = $plan.Mode -eq $Mode -and $target.Count -eq 1 -and $target[0].Id -and
        ($plan.VMId -eq $target[0].Id -or ($Mode -eq 'runtime' -and -not $plan.VMId)) -and
        $plan.HostLps.Count -gt 0 -and $plan.GuestLps.Count -gt 0 -and
        @($lp | Where-Object { [string]$_ -notmatch '^(0|[1-9][0-9]?)$' -or [int]$_ -ge 64 }).Count -eq 0 -and
        @($lp | Sort-Object -Unique).Count -eq $lp.Count
    [ordered]@{
        Utc=[datetime]::UtcNow.ToString('o');Computer=[Environment]::MachineName;BootUtc=$os.LastBootUpTime.ToUniversalTime().ToString('o')
        Windows=$os.Caption;Build=$os.BuildNumber;Mode=$Mode;Seconds=$Seconds;Plan=$plan;Status=$status;StatusError=$statusError
        RunningVMs=$running;TargetId=[string]$target[0].Id;TargetMatched=[bool]$valid
    }
}

# Use raw snapshots so that four providers do not each wait for a cooked sample.
function Get-HostCounters([int[]]$HostLps) {
    $cpu = @{}
    foreach ($p in (Get-CimInstance Win32_PerfRawData_PerfOS_Processor -Property Name,Timestamp_Sys100NS,PercentProcessorTime,PercentDPCTime,PercentInterruptTime)) {
        if ($p.Name -notmatch '^\d+$' -or [int]$p.Name -notin $HostLps) { continue }
        if ($cpu.ContainsKey($p.Name)) { throw 'Ambiguous logical processor number.' }
        $cpu[$p.Name] = $p
    }
    if ($cpu.Count -ne $HostLps.Count) { throw 'Missing Windows logical processor.' }
    $memory = Get-CimInstance Win32_PerfRawData_PerfOS_Memory -Property AvailableMBytes,CommittedBytes
    $disk = Get-CimInstance Win32_PerfRawData_PerfDisk_PhysicalDisk -Filter "Name='_Total'" -Property Timestamp_Sys100NS,DiskReadBytesPersec,DiskWriteBytesPersec
    $nic = @{}
    foreach ($n in (Get-CimInstance Win32_PerfRawData_Tcpip_NetworkInterface -Property Name,Timestamp_Sys100NS,BytesReceivedPersec,BytesSentPersec)) {
        if (-not $n.Name -or $nic.ContainsKey($n.Name)) { throw 'Ambiguous network interface.' }
        $nic[$n.Name] = $n
    }
    if (-not $disk -or -not $nic.Count -or $null -eq $memory.AvailableMBytes -or $null -eq $memory.CommittedBytes) {
        throw 'Missing disk, network or memory counter.'
    }
    @{Cpu=$cpu;Memory=$memory;Disk=$disk;Nic=$nic}
}

function Get-Rate($A,$B,[string]$Field) {
    if ($null -eq $A.$Field -or $null -eq $B.$Field -or $null -eq $A.Timestamp_Sys100NS -or $null -eq $B.Timestamp_Sys100NS) {
        throw "Missing counter: $Field"
    }
    $ticks = [int64]$B.Timestamp_Sys100NS - [int64]$A.Timestamp_Sys100NS
    $delta = [int64]$B.$Field - [int64]$A.$Field
    if ($ticks -le 0 -or $delta -lt 0) { throw "Stale or reset counter: $Field" }
    return $delta / $ticks
}

function Measure-HostCounters($Previous,$Current,[int[]]$HostLps) {
    $cores = @(foreach ($index in $HostLps) {
        $a = $Previous.Cpu[[string]$index]
        $b = $Current.Cpu[[string]$index]
        # PercentProcessorTime is PERF_100NSEC_TIMER_INV, the other timers count active time.
        [pscustomobject]@{
            LP=$index;BusyPct=100 * (1 - (Get-Rate $a $b 'PercentProcessorTime'))
            DpcPct=100 * (Get-Rate $a $b 'PercentDPCTime');InterruptPct=100 * (Get-Rate $a $b 'PercentInterruptTime')
            IntervalMs=([int64]$b.Timestamp_Sys100NS - [int64]$a.Timestamp_Sys100NS) / 10000
        }
    })
    if ($Current.Nic.Count -ne $Previous.Nic.Count) { throw 'Network interfaces changed.' }
    $network = @(foreach ($key in $Current.Nic.Keys) {
        $a = $Previous.Nic[$key]
        $b = $Current.Nic[$key]
        [pscustomobject]@{
            Name=$key;RxBytesSec=10000000 * (Get-Rate $a $b 'BytesReceivedPersec')
            TxBytesSec=10000000 * (Get-Rate $a $b 'BytesSentPersec')
        }
    })
    [ordered]@{
        HostBusyPct=($cores | Measure-Object BusyPct -Average).Average;HostLps=$cores
        AvailableMB=$Current.Memory.AvailableMBytes;CommittedBytes=$Current.Memory.CommittedBytes
        DiskReadBytesSec=10000000 * (Get-Rate $Previous.Disk $Current.Disk 'DiskReadBytesPersec')
        DiskWriteBytesSec=10000000 * (Get-Rate $Previous.Disk $Current.Disk 'DiskWriteBytesPersec')
        Interfaces=$network
    }
}

if ($ExpectedComputerName -ne [Environment]::MachineName) { throw 'Local computer name mismatch. No recording started.' }
$CpuDirectory = Get-LocalPath $CpuDirectory
$OutputDirectory = Get-LocalPath $OutputDirectory
if (Test-Path -LiteralPath $OutputDirectory) { throw 'Output directory already exists.' }
$before = Get-HostSnapshot
if (-not $before.TargetMatched) { throw 'Check the running EdgeBox, CPU plan, LP indices and mode.' }
$null = New-Item -ItemType Directory -Path $OutputDirectory
$before | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $OutputDirectory 'before.json') -Encoding UTF8
$stream = [IO.File]::Open((Join-Path $OutputDirectory 'host.jsonl'), 'CreateNew', 'Write', 'Read')
$writer = [IO.StreamWriter]::new($stream,[Text.UTF8Encoding]::new($false))
$writer.AutoFlush = $true
$missed = 0
$lines = 0
try {
    $hostLps = [int[]]$before.Plan.HostLps
    $prev = Get-HostCounters $hostLps
    $clock = [Diagnostics.Stopwatch]::StartNew()
    for ($slot=1; $slot -le $Seconds; $slot++) {
        $due = $slot * 1000
        while ($clock.ElapsedMilliseconds -lt $due) {
            Start-Sleep -Milliseconds ([Math]::Max(1, [int]($due - $clock.ElapsedMilliseconds)))
        }
        $now = $clock.ElapsedMilliseconds
        $row = [ordered]@{
            Slot=$slot;Utc=[datetime]::UtcNow.ToString('o');ElapsedMs=$now;LateMs=$now-$due
            Status='missing';Reason=$null;Data=$null
        }
        $current = $null
        try {
            if ($row.LateMs -ge 1000) { throw 'Slot expired.' }
            $current = Get-HostCounters $hostLps
            if (-not $prev) { throw 'Rebuilding counter baseline.' }
            $row.Data = Measure-HostCounters $prev $current $hostLps
            $row.Status = 'ok'
        } catch {
            $row.Reason = $_.Exception.Message
            $missed++
        }
        $prev = $current
        $row.ReadMs = $clock.ElapsedMilliseconds - $now
        $writer.WriteLine(($row | ConvertTo-Json -Depth 6 -Compress))
        $lines++
    }
} finally {
    $writer.Dispose()
    try { $after = Get-HostSnapshot }
    catch { $after = [ordered]@{Utc=[datetime]::UtcNow.ToString('o');TargetMatched=$false;Error=$_.Exception.Message} }
    $after.Lines = $lines
    $after.Missing = $missed
    $after.SameTarget = $after.TargetMatched -and $after.TargetId -eq $before.TargetId -and $after.BootUtc -eq $before.BootUtc -and
        ($after.Plan.HostLps -join ',') -eq ($before.Plan.HostLps -join ',') -and
        ($after.Plan.GuestLps -join ',') -eq ($before.Plan.GuestLps -join ',')
    $after | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $OutputDirectory 'after.json') -Encoding UTF8
}
if ($missed -or $lines -ne $Seconds -or -not $after.SameTarget) { throw 'Incomplete host recording. Inspect after.json and host.jsonl.' }
