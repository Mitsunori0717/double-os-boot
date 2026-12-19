#requires -Version 5.1
# Extract the actual sampling functions without starting Forms or contacting the running system.
$ErrorActionPreference = 'Stop'
$dir = Join-Path $PSScriptRoot '../../console/windows-cpu-partition'
$file = Join-Path $dir 'cpu-monitor.ps1'
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($file,[ref]$null,[ref]$errors)
if ($errors.Count) { throw ($errors.Message -join ' / ') }
$names = @('Get-Avg','Get-DeltaPct','Get-VpTotal','Measure-LpLoad','Measure-CpuLoad','Get-MonitorStatus',
    'Test-FullBound','Get-VpCounterMap','Reset-CpuSample','Get-CounterMap')
foreach ($node in $ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in $names},$false)) {
    . ([scriptblock]::Create($node.Extent.Text))
}
function Check($Ok,[string]$Message) { if (-not $Ok) { throw $Message } }
function Counter([long]$Time,[long]$Busy,[long]$Hypervisor=0) {
    @{ Timestamp_Sys100NS = [uint64]$Time; PercentGuestRunTime = [uint64]$Busy
        PercentTotalRunTime = [uint64]($Busy + $Hypervisor) }
}
function Snapshot([int]$Scale) {
    $item = @{Lp=@{};Rv=@{};Vp=@{};Other=0}
    $time = 1000 + 1000 * $Scale
    foreach ($i in 0..19) {
        $item.Lp[$i] = Counter $time (160*$Scale) (20*$Scale)
        $item.Rv[$i] = Counter $time (160*$Scale)
    }
    foreach ($i in 20..27) {
        $item.Lp[$i] = Counter $time (240*$Scale) (30*$Scale)
        $item.Vp["EdgeBox:Hv VP $($i-20)"] = Counter $time (240*$Scale)
    }
    return $item
}
$plan = @{ Host=@(0..19); Guest=@(20..27); Mode='full' }
$a = Snapshot 0
$b = Snapshot 1
$load = Measure-CpuLoad $a $b $plan 20
Check ($load.Complete -and $load.RootsMatch -and -not $load.Mixed) 'full sample'
Check ($load.RootTotal -eq 320 -and $load.VmTotal -eq 192) '20 x 16% and 8 x 24%'
foreach ($i in 0..19) { Check ($load.Stat[$i].Win -eq 16 -and $load.Stat[$i].Vm -eq 0) "host CPU $i" }
foreach ($i in 20..27) { Check ($load.Stat[$i].Win -eq 0 -and $load.Stat[$i].Vm -eq 24) "no blue internal time on CPU $i" }
$script:Stat = $load.Stat
Check ((Get-Avg $plan.Host 'Win') -eq 16 -and (Get-Avg $plan.Guest 'Vm') -eq 27) 'headings use the bars in the assigned group'
Check ($load.Stat[0].Hv -eq 2 -and $load.Stat[20].Hv -eq 3) 'keep internal time separate on both sides'
$a.Lp[19].PercentHypervisorRunTime = [uint64]500
$b.Lp[19].PercentHypervisorRunTime = [uint64]550
$load = Measure-CpuLoad $a $b $plan 20
Check ($load.Stat[19].Hv -eq 5 -and $load.Stat[19].Vm -eq 0 -and -not $load.Mixed) 'prefer direct counter and do not double-count'
$b.Lp[19].Remove('PercentGuestRunTime')
$load = Measure-CpuLoad $a $b $plan 20
$script:Stat = $load.Stat
Check ($load.Stat[19].Hv -eq 5 -and $load.Stat[19].Partial -and -not $load.Complete -and
    $null -eq (Get-Avg $plan.Host 'Win')) 'retain known internal time without reporting unknown Windows time as zero'
$b.Lp[19] = Counter 2000 160 20
$b.Lp[26] = Counter 2000 0 50
$b.Lp[27] = Counter 2000 900 70
$load = Measure-CpuLoad $a $b $plan 20
Check ($load.Stat[26].Win -eq 0 -and $load.Stat[26].Vm -eq 0 -and $load.Stat[26].Hv -eq 5) 'internal time alone'
Check ($load.Stat[27].Win -eq 0 -and $load.Stat[27].Vm -eq 90) 'keep load local to its LP'
$b = Snapshot 1
$b.Lp[0] = Counter 2000 260
$b.Vp['EdgeBox:Hv VP 0'] = Counter 2000 340
$load = Measure-CpuLoad $a $b $plan 20
Check ($load.Mixed -and $load.Stat[0].Vm -eq 10 -and $load.Stat[1].Vm -eq 0) 'off-plan guest must remain visible'
# Same total on both sides, simultaneous 10% in each direction.
foreach ($i in 20..27) { $a.Rv[$i] = Counter 1000 0; $b.Rv[$i] = Counter 2000 0 }
$b.Rv[20] = Counter 2000 100
$b.Vp['EdgeBox:Hv VP 0'] = Counter 2000 240
$load = Measure-CpuLoad $a $b $plan 28
Check ($load.RootCount -eq 28 -and $load.Mixed -and -not $load.RootsMatch -and $load.Stat[0].Vm -eq 10 -and
    $load.Stat[20].Win -eq 10 -and $load.Stat[20].Vm -eq 14) 'do not cancel opposite directions'
Check ((Get-MonitorStatus) -like '*推定*') 'crossing takes priority over cached status'
# A shifted sampling window can explain this 2% discrepancy, but not a 10% difference.
$x = Measure-LpLoad (Counter 1000 0) (Counter 2000 180) (Counter 1020 0) (Counter 2020 160) $false $true
Check ($x.Vm -eq 0) 'counter skew must not manufacture guest work'
$x = Measure-LpLoad (Counter 1000 0) (Counter 2000 260) (Counter 1020 0) (Counter 2020 160) $false $true
Check ($x.Vm -gt 1) 'larger than skew'
$a = Snapshot 0
$b = Snapshot 1
$b.Rv.Remove(1)
$load = Measure-CpuLoad $a $b $plan 20
Check (-not $load.Complete -and -not $load.RootsMatch -and $load.Stat[1].Partial -and
    $load.Stat[20].Partial -and $load.Stat[20].Vm -eq 0 -and $load.Stat[20].Hv -eq 3 -and $null -eq $load.RootTotal) 'missing root counter'
$b = Snapshot 1
$b.Other = 1
$load = Measure-CpuLoad $a $b $plan 20
Check (-not $load.Complete -and $load.Stat[20].Partial -and $load.Stat[20].Vm -eq 0 -and $load.Stat[20].Hv -eq 3) 'no attribution to a specific VM if there are others'
$b = Snapshot 1
$b.Lp.Remove(20)
Check (-not (Measure-CpuLoad $a $b $plan 20).Complete) 'missing LP'
$b = Snapshot 1
$b.Vp.Clear()
Check (-not (Measure-CpuLoad $a $b $plan 20).Complete) 'no target VP'
$b = Snapshot 1
$a.Vp['EdgeBox:Hv VP 2'] = Counter 1000 500
$load = Measure-CpuLoad $a $b $plan 20
Check (-not $load.Complete -and $null -eq $load.VmTotal -and $load.Stat[20].Partial -and $load.Stat[20].Vm -eq 0 -and $load.Stat[20].Hv -eq 3) 'VP reset'
Check ($null -eq (Get-DeltaPct (Counter 2000 0) (Counter 2000 10) 'PercentGuestRunTime')) 'invalid interval'
function Get-CimInstance($ClassName,$ErrorAction) {
    @{ Name = 'Edge[1]:Hv VP 0' }
    @{ Name = 'Edge1:Hv VP 0' }
    @{ Name = '_Total' }
}
$map = Get-VpCounterMap 'test' 'Edge[1]'
Check ($map.Count -eq 1 -and $map.ContainsKey('Edge[1]:Hv VP 0') -and $OtherVpCount -eq 1) 'literal VM name'
Check ((Get-CounterMap 'test').Count -eq 0) 'reject duplicate LP indexes'
Reset-CpuSample
Check ($null -eq $Load -and $null -eq $Previous -and $Stat.Count -eq 0) 'no stale values'
Write-Host 'PASS: LP and VP attribution, skew, missing counters, resets and two-way crossing'

# An old monitor-only installation must never reuse Bound=true as fresh evidence.
$load = Measure-CpuLoad (Snapshot 0) (Snapshot 1) $plan 20
$OtherVpCount = 0
$HasFullAudit = $false
Check ((Get-MonitorStatus) -match '旧版') 'no current audit support'
& {
    $script:HasFullAudit = $true
    $script:CpuBootId = 'boot'
    $script:Mem = @{VmState='Running'; VmId='fixture'; VcpuCount=8}
    $ConfigFile = 'config'
    $FullFile = 'status'
    $VMName = 'EdgeBox'
    $cfg = @{Mode='full'; VMName=$VMName; VMId='fixture'; HostLps=$plan.Host; GuestLps=$plan.Guest; Scheduler='core'}
    $status = @{AtUtc=[datetime]::UtcNow.AddMinutes(-1).ToString('o'); BootId='boot'; VMState='Running'; VMId='fixture'
        VisibleLps=20; Scheduler='core'; ObservedLps=$plan.Guest; VcpuCount=8
        VMName=$VMName; HostIndexes=$plan.Host; GuestIndexes=$plan.Guest; RequestedScheduler='core'; Bound=$true; MinrootOk=$true}
    Import-Module (Join-Path $dir 'cpu-tool.psm1') -Function Test-EdgeBoxFullStatus
    function Test-Path([Alias('LiteralPath')]$Path) { return ($Path -eq $FullFile) }
    function Get-Content([Alias('LiteralPath')]$Path,[switch]$Raw,$Encoding) {
        if ($Path -eq $FullFile) { return ($status | ConvertTo-Json) }
        return ($cfg | ConvertTo-Json)
    }
    Check ((Get-MonitorStatus) -match 'OK') 'current matching audit'
    $status.AuditError = 'incomplete'
    Check ((Get-MonitorStatus) -notmatch 'OK') 'audit error'
    $status.Remove('AuditError')
    $status.ObservedLps = @(16..23)
    Check ((Get-MonitorStatus) -notmatch 'OK') 'different guest CPUs'
    $status.ObservedLps = $plan.Guest
    $status.VMState = 'Off'
    Check ((Get-MonitorStatus) -notmatch 'OK') 'pre-start check is insufficient'
    $status.VMState = 'Running'
    $script:Mem.VmId = 'replacement'
    Check ((Get-MonitorStatus) -notmatch 'OK') 'replaced VM'
    $script:Mem.VmId = 'fixture'
    $status.AtUtc = [datetime]::UtcNow.AddMinutes(-8).ToString('o')
    Check ((Get-MonitorStatus) -notmatch 'OK') 'expired audit'
}

if ($env:OS -eq 'Windows_NT') {
    # Paint a single guest bar off-screen, with exactly 100 pixels for 100%.
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    . (Join-Path $dir 'cpu-ui-theme.ps1')
    $text = [IO.File]::ReadAllText((Resolve-Path $file).Path)
    $drawing = ($text -split '# =+ 描画',2)[1] -split '# =+ ウィンドウ',2
    . ([scriptblock]::Create($drawing[0]))
    $script:Cores = @(@{Lps=@(20);Kind='E';Label='E4'})
    $script:Stat = @{20=@{Win=0.0; Vm=24.0; Hv=3.0}}
    $image = New-Object System.Drawing.Bitmap 54,153
    $graphics = [System.Drawing.Graphics]::FromImage($image)
    try {
        Draw-LpGrid $graphics 0 0 54 153 '' @(20) 'guest' 1
        Check ($image.GetPixel(25,109).ToArgb() -eq $BrVmBar.Color.ToArgb()) 'green guest bar'
        Check ($image.GetPixel(25,106).ToArgb() -eq $BrVmBar.Color.ToArgb()) 'internal time adds three green pixels'
        Check ($image.GetPixel(25,105).ToArgb() -eq $BrFree.Color.ToArgb()) 'no double counting'
        $script:Stat[20].Win = 3.0
        Draw-LpGrid $graphics 0 0 54 153 '' @(20) 'guest' 1
        Check ($image.GetPixel(25,105).ToArgb() -eq $BrWinBar.Color.ToArgb()) 'real Windows load stays blue'
        Check ($image.GetPixel(25,150).ToArgb() -eq $BrBadMark.Color.ToArgb()) 'keep red underline'
        $graphics.Clear([CoreUi.Theme]::Bg)
        $script:Cores = @(@{Lps=@(1);Kind='P';Label='P0'})
        $script:Stat = @{1=@{Win=16.0; Vm=0.0; Hv=2.0}}
        Draw-LpGrid $graphics 0 0 54 153 '' @(1) 'host' 1
        Check ($image.GetPixel(25,132).ToArgb() -eq $BrVmBar.Color.ToArgb()) 'internal time is green on a Windows CPU'
        Check ($image.GetPixel(25,130).ToArgb() -eq $BrWinBar.Color.ToArgb()) 'host time is blue'
        Check ($image.GetPixel(25,150).ToArgb() -ne $BrBadMark.Color.ToArgb()) 'no warning for internal time alone'
    } finally { $graphics.Dispose(); $image.Dispose() }
    Write-Host 'PASS: original two-color monitor and warning underline'
    $preview = Join-Path $PSScriptRoot '../ui-preview/cpu/preview-cpu.ps1'
    if (Test-Path -LiteralPath $preview) {
        & powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File $preview -Screen Monitor -SmokeTest
        Check ($LASTEXITCODE -eq 0) 'monitor window with preview fixtures'
    }
}
