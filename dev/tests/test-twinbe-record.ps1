#requires -Version 5.1
# Counters and VM data are synthetic. Write only inside a unique temporary fixture.
$ErrorActionPreference = 'Stop'
$path = Join-Path $PSScriptRoot '..\tools\twinbe_record.ps1'
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
foreach ($node in $ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
    . ([scriptblock]::Create($node.Extent.Text))
}
function Check($Ok,$Message) { if (-not $Ok) { throw $Message } }
function CounterFixture([int]$N) {
    $cpu = @{}
    foreach ($lp in @(0,2,3)) {
        $cpu[[string]$lp] = @{Timestamp_Sys100NS=10000000*$N;PercentProcessorTime=1000000*$lp*$N;PercentDPCTime=50000*$N;PercentInterruptTime=25000*$N}
    }
    @{
        Cpu=$cpu;Memory=@{AvailableMBytes=10;CommittedBytes=100}
        Disk=@{Timestamp_Sys100NS=10000000*$N;DiskReadBytesPersec=50*$N;DiskWriteBytesPersec=300*$N}
        Nic=@{Test=@{Timestamp_Sys100NS=10000000*$N;BytesReceivedPersec=400*$N;BytesSentPersec=150*$N}}
    }
}
$a = CounterFixture 1
$b = CounterFixture 3
$data = Measure-HostCounters $a $b @(0,2)
Check ($data.HostBusyPct -eq 90 -and $data.HostLps.Count -eq 2) 'average only planned Windows LPs'
Check ($data.HostLps[1].LP -eq 2 -and $data.HostLps[1].BusyPct -eq 80) 'inverse CPU timer'
Check ($data.HostLps[0].DpcPct -eq 0.5 -and $data.HostLps[0].InterruptPct -eq 0.25) 'DPC and interrupt fractions'
Check ($data.HostLps[0].IntervalMs -eq 2000 -and [Math]::Abs($data.DiskReadBytesSec - 50) -lt 1e-6 -and [Math]::Abs($data.DiskWriteBytesSec - 300) -lt 1e-6) 'actual interval for disk rates'
Check ([Math]::Abs($data.Interfaces[0].RxBytesSec - 400) -lt 1e-6 -and [Math]::Abs($data.Interfaces[0].TxBytesSec - 150) -lt 1e-6) 'per-interface network rates'
foreach ($condition in @('stale','reset','missing','network')) {
    $b = CounterFixture 2
    switch ($condition) {
        'stale'   { $b.Disk.Timestamp_Sys100NS = 10000000 }
        'reset'   { $b.Nic.Test.BytesReceivedPersec = 1 }
        'missing' { $b.Cpu.Remove('2') }
        'network' { $b.Nic.Clear() }
    }
    $failed = $false
    try { $null = Measure-HostCounters $a $b @(0,2) } catch { $failed = $true }
    Check $failed "reject $condition evidence"
}
$failed = $false
try { & $path -ExpectedComputerName 'invalid machine name' -Seconds 1 -Mode full -OutputDirectory '.' }
catch { $failed = $_.Exception.Message -like 'Local computer name mismatch*' }
Check $failed 'reject the wrong computer before collecting or writing'

# Run the whole recorder in a private location, with synthetic Hyper-V and WMI responses.
$folder = Join-Path ([IO.Path]::GetTempPath()) ('TwinbeRecord_' + [guid]::NewGuid().ToString('N'))
$fake = @{Tick=0;Boot=[datetime]::UtcNow.AddHours(-1);Id=[guid]::NewGuid().ToString()}
function Get-VM {
    [pscustomobject]@{Name='Fixture';Id=$fake.Id;State='Running';ProcessorCount=1;Uptime=[timespan]::FromMinutes(10)}
}
function Get-CimInstance($ClassName,$Property,$Filter) {
    switch ($ClassName) {
        'Win32_OperatingSystem' { [pscustomobject]@{LastBootUpTime=$fake.Boot;Caption='fixture';BuildNumber='1'} }
        'Win32_PerfRawData_PerfOS_Processor' {
            $fake.Tick++
            $fake.Counters = CounterFixture $fake.Tick
            foreach ($k in $fake.Counters.Cpu.Keys) {
                $item = $fake.Counters.Cpu[$k]
                $item.Name = $k
                [pscustomobject]$item
            }
        }
        'Win32_PerfRawData_PerfOS_Memory' { $fake.Counters.Memory }
        'Win32_PerfRawData_PerfDisk_PhysicalDisk' { $fake.Counters.Disk }
        'Win32_PerfRawData_Tcpip_NetworkInterface' { $fake.Counters.Nic.Test.Name='Test'; $fake.Counters.Nic.Test }
        default { throw "Unexpected class $ClassName" }
    }
}
$null = New-Item -ItemType Directory -Path $folder
try {
    @{Mode='full';VMName='Fixture';VMId=$fake.Id;HostLps=@(0,2);GuestLps=@(3)} | ConvertTo-Json |
        Set-Content -LiteralPath (Join-Path $folder 'cpu-partition.json') -Encoding UTF8
    '{"Bound":true}' | Set-Content -LiteralPath (Join-Path $folder 'cpu-full-status.json') -Encoding UTF8
    $out = Join-Path $folder 'run'
    $options = @{ExpectedComputerName=[Environment]::MachineName;Mode='full';Seconds=1;OutputDirectory=$out;CpuDirectory=$folder}
    & $path @options
    $summary = Get-Content -LiteralPath (Join-Path $out 'after.json') -Encoding UTF8 -Raw | ConvertFrom-Json
    $row = Get-Content -LiteralPath (Join-Path $out 'host.jsonl') -Encoding UTF8 -Raw | ConvertFrom-Json
    Check ($row.Data.HostBusyPct -eq 90 -and $row.Status -eq 'ok' -and $row.Slot -eq 1) 'complete host interval'
    Check ($summary.Lines -eq 1 -and $summary.Missing -eq 0 -and $summary.SameTarget -and $summary.Status.Bound) 'recorded target and state'
    $failed = $false
    try { & $path @options } catch { $failed = $_.Exception.Message -like 'Output directory already exists*' }
    Check $failed 'refuse to overwrite the first run'
} finally {
    Remove-Item -LiteralPath $folder -Recurse -Force
}
Write-Host 'PASS: host guard, LP timers, disk/network rates, missing evidence and synthetic capture'
