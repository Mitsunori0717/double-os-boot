<#
.SYNOPSIS
    Edge Box 監視 — 各コアの負荷「誰が使っているか」をリアルタイムで表示します。

.DESCRIPTION
    性能カウンターを毎秒読み、論理 CPU ごとに
        EdgeBox (緑、内部処理を含む) / Windows (青)
    を積み上げ棒で描きます。内部処理の時間は分離の警告に含めません。
    枠の色は CPU 割り当ての計画 (青 = Windows 用 / 緑 = Edge Box 用) です。

    最小化してしまっておけます (最小化中は測定を休みます)。

.EXAMPLE
    .\cpu-monitor.ps1                    # 監視ウィンドウを開く
    .\cpu-monitor.ps1 -IntervalMs 2000   # 2 秒ごとに更新
    .\cpu-monitor.ps1 -InspectDirectory "C:\double-os-boot\console\windows-cpu-partition"  # 運用環境を別の場所から確認
    .\cpu-monitor.ps1 -TopMost           # 常に手前に表示

.NOTES
    CPU の表示は管理者でなくてもできます。Edge Box の状態の取得には
    管理権限が要ります (無い場合はその部分だけ「取得不可」になります)。
#>
[CmdletBinding()]
param(
    [string]$VMName = "EdgeBox",
    [int]$IntervalMs = 1000,
    [string]$InspectDirectory = $PSScriptRoot,  # 運用フォルダーから計画と記録だけを読む
    [switch]$TopMost
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# 画面の見た目 (『CPU割り当て』と同じ配色・部品)。測定の処理は持たない
try {
    . (Join-Path $PSScriptRoot "cpu-ui-theme.ps1")
} catch {
    [System.Windows.Forms.MessageBox]::Show(("画面の部品 (cpu-ui-theme.ps1) を読み込めませんでした。配布 ZIP 全体を新しいフォルダーへ展開し直してください。`n`n" + $_.Exception.Message),
        "EdgeBox 監視", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    exit 1
}

$ConfigFile   = Join-Path $InspectDirectory "cpu-partition.json"
$SnapshotFile = Join-Path $InspectDirectory "cpu-topology.json"
$FullFile     = Join-Path $InspectDirectory "cpu-full-status.json"      # full モードの起動タスク (CpuPartition-Boot) が書く状態

# -VMName を明示していない場合は、保存済み計画の 登録名を使う
if (-not $PSBoundParameters.ContainsKey("VMName") -and (Test-Path -LiteralPath $ConfigFile)) {
    try {
        $c0 = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($c0.VMName) { $VMName = [string]$c0.VMName }
    } catch { }
}
# その名前の登録が無ければ (名前を変えた等)、Edge Box の物理ディスクを持つ登録か 1 つしかない登録を使う
$script:VmLookupError = ""
try {
    if (Get-Command Get-VM -ErrorAction SilentlyContinue) {
        if (-not $PSBoundParameters.ContainsKey('VMName') -and -not (Test-Path -LiteralPath $ConfigFile) -and
            -not (Get-VM -Name $VMName -ErrorAction SilentlyContinue)) {
            $all = @(Get-VM -ErrorAction SilentlyContinue)
            $found = @($all | Where-Object { @(Get-VMHardDiskDrive -VMName $_.Name -ErrorAction SilentlyContinue | Where-Object { $null -ne $_.DiskNumber }).Count -gt 0 })
            if ($found.Count -eq 1) { $VMName = $found[0].Name } elseif ($all.Count -eq 1) { $VMName = $all[0].Name }
        }
    } else { $script:VmLookupError = "EdgeBox の管理機能を利用できません" }
} catch { $script:VmLookupError = "EdgeBox の登録を確認できません" }

# ============================================================ 情報源

function ConvertTo-LpRangeText([int[]]$Lps) {
    if (-not $Lps -or $Lps.Count -eq 0) { return "-" }
    $sorted = @($Lps | Sort-Object -Unique)
    $parts = @(); $start = $sorted[0]; $prev = $sorted[0]
    for ($k = 1; $k -lt $sorted.Count; $k++) {
        $i = $sorted[$k]
        if ($i -eq ($prev + 1)) { $prev = $i; continue }
        if ($start -eq $prev) { $parts += "$start" } else { $parts += "$start-$prev" }
        $start = $i; $prev = $i
    }
    if ($start -eq $prev) { $parts += "$start" } else { $parts += "$start-$prev" }
    return ($parts -join ",")
}

# CPU トポロジの検出 (P コア / E コア / SMT を CPU 自身から取得。設定コンソールと同じ方法)
if (-not ("CpuTopoApi" -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public class CpuTopoApi {
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetLogicalProcessorInformationEx(int RelationshipType, IntPtr Buffer, ref uint ReturnedLength);

    // 物理コアごとに "効率クラス|論理CPU番号,..." を ";" 区切りで返す。
    // 効率クラスは CPU が申告する値で、大きいほど高性能 (P コア)。
    public static string GetCoreMap() {
        uint len = 0;
        GetLogicalProcessorInformationEx(0, IntPtr.Zero, ref len);   // 0 = RelationProcessorCore
        if (len == 0) { return ""; }
        IntPtr buf = Marshal.AllocHGlobal((int)len);
        try {
            if (!GetLogicalProcessorInformationEx(0, buf, ref len)) { return ""; }
            StringBuilder sb = new StringBuilder();
            int offset = 0;
            while (offset < (int)len) {
                IntPtr p = new IntPtr(buf.ToInt64() + offset);
                int rel  = Marshal.ReadInt32(p, 0);
                int size = Marshal.ReadInt32(p, 4);
                if (size <= 0) { break; }
                if (rel == 0) {
                    byte eff = Marshal.ReadByte(p, 9);
                    short groupCount = Marshal.ReadInt16(p, 30);
                    List<string> lps = new List<string>();
                    for (int g = 0; g < groupCount; g++) {
                        int off = 32 + g * (IntPtr.Size + 8);        // GROUP_AFFINITY のサイズ
                        long mask = (IntPtr.Size == 8)
                            ? Marshal.ReadInt64(p, off)
                            : (long)(uint)Marshal.ReadInt32(p, off);
                        short grp = Marshal.ReadInt16(p, off + IntPtr.Size);
                        for (int b = 0; b < 64; b++) {
                            if (((mask >> b) & 1L) != 0) { lps.Add((grp * 64 + b).ToString()); }
                        }
                    }
                    if (lps.Count > 0) {
                        sb.Append(eff).Append('|').Append(string.Join(",", lps.ToArray())).Append(';');
                    }
                }
                offset += size;
            }
            return sb.ToString();
        } finally {
            Marshal.FreeHGlobal(buf);
        }
    }
}
'@
}

# コア構成: まず CPU 自身から取得 (P/E の区別付き)。取れなければ設定コンソールが保存した
# cpu-topology.json、それも無ければ 1 論理 = 1 コア とみなす
function Get-Cores {
    $raw = @()
    try {
        $map = [CpuTopoApi]::GetCoreMap()
        foreach ($entry in ($map -split ';')) {
            if (-not $entry) { continue }
            $parts = $entry -split '\|'
            if ($parts.Count -lt 2) { continue }
            $lps = @($parts[1] -split ',' | Where-Object { $_ -ne '' } | ForEach-Object { [int]$_ })
            if ($lps.Count -gt 0) { $raw += [pscustomobject]@{ Eff = [int]$parts[0]; Lps = $lps; Kind = "C"; Label = "" } }
        }
    } catch { $raw = @() }
    # minroot 適用中は Windows から Edge Box 用の CPU が見えないため、設定コンソールが保存した
    # 構成 (cpu-topology.json) の方が多ければそちらを使う
    $liveLps = 0; foreach ($r in $raw) { $liveLps += $r.Lps.Count }
    $snapRaw = @()
    if (Test-Path -LiteralPath $SnapshotFile) {
        try {
            $json = Get-Content -LiteralPath $SnapshotFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $items = @()
            if ($json.PSObject.Properties["Cores"]) {
                # 新形式: この PC の CPU 名と一致するときだけ使う (別 PC の構成を持ち込んだ場合の誤表示を防ぐ)
                $cpuName = ""
                try { $cpuName = ((Get-CimInstance Win32_Processor | Select-Object -First 1).Name.Trim()) } catch { }
                if ([string]$json.Cpu -eq $cpuName) { $items = @($json.Cores) }
            } else {
                # 旧形式: 論理 CPU 数が一致するときだけ使う
                $items = @($json)
                $n = 0; foreach ($r in $items) { $n += @([int[]]$r.Lps).Count }
                if ($n -ne [Environment]::ProcessorCount) { $items = @() }
            }
            foreach ($r in $items) {
                $lps = @([int[]]$r.Lps)
                if ($lps.Count -gt 0) { $snapRaw += [pscustomobject]@{ Eff = [int]$r.Eff; Lps = $lps; Kind = "C"; Label = "" } }
            }
        } catch { $snapRaw = @() }
    }
    $snapLps = 0; foreach ($r in $snapRaw) { $snapLps += $r.Lps.Count }
    if ($snapLps -gt $liveLps) { $raw = $snapRaw }
    if ($raw.Count -eq 0) {
        foreach ($i in 0..([Environment]::ProcessorCount - 1)) {
            $raw += [pscustomobject]@{ Eff = 0; Lps = @($i); Kind = "C"; Label = "" }
        }
    }
    # それでも割り当ての計画にある CPU 番号が足りなければ (保存した構成が無いまま minroot になった)、
    # 隠れている CPU を 1 つずつ E コア相当として補う
    try {
        $plan0 = $null
        if (Test-Path -LiteralPath $ConfigFile) { $plan0 = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json }
        $have = @{}; foreach ($r in $raw) { foreach ($l in $r.Lps) { $have[[int]$l] = $true } }
        $minEff = ($raw | ForEach-Object { $_.Eff } | Measure-Object -Minimum).Minimum
        foreach ($l in @([int[]]$plan0.HostLps) + @([int[]]$plan0.GuestLps)) {
            if (-not $have.ContainsKey([int]$l)) { $raw += [pscustomobject]@{ Eff = [int]$minEff; Lps = @([int]$l); Kind = "C"; Label = "" }; $have[[int]$l] = $true }
        }
    } catch { }
    $raw = @($raw | Sort-Object { $_.Lps[0] })
    $effs = @($raw | ForEach-Object { $_.Eff } | Sort-Object -Unique)
    $maxEff = $effs[-1]
    $np = 0; $ne = 0; $nc = 0
    foreach ($c in $raw) {
        if ($effs.Count -gt 1) {
            if ($c.Eff -eq $maxEff) { $c.Kind = "P"; $c.Label = "P$np"; $np++ }
            else                    { $c.Kind = "E"; $c.Label = "E$ne"; $ne++ }
        } else { $c.Kind = "C"; $c.Label = "C$nc"; $nc++ }
    }
    # 注意: ",$raw" で返すと呼び出し側の @() で二重に包まれる (1 要素の配列の中に配列) ため、そのまま返す
    return $raw
}

# 割り当ての計画 (cpu-partition.json)
function Get-Plan {
    $h = @(); $g = @(); $mode = ""
    if (Test-Path -LiteralPath $ConfigFile) {
        try {
            $c = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $h = @([int[]]$c.HostLps); $g = @([int[]]$c.GuestLps); $mode = [string]$c.Mode
        } catch { }
    }
    return [pscustomobject]@{ Host = $h; Guest = $g; Mode = $mode }
}

# 論理 CPU と実行先ごとの性能カウンター
$script:lpName = $null; $script:rvName = $null
$lpCls = Get-CimClass -ClassName "Win32_PerfRawData_*HyperVHypervisorLogicalProcessor" -ErrorAction SilentlyContinue | Select-Object -First 1
$rvCls = Get-CimClass -ClassName "Win32_PerfRawData_*HyperVHypervisorRootVirtualProcessor" -ErrorAction SilentlyContinue | Select-Object -First 1
$vpCls = Get-CimClass -ClassName "Win32_PerfRawData_*HyperVHypervisorVirtualProcessor" -ErrorAction SilentlyContinue | Select-Object -First 1
if ($lpCls) { $script:lpName = $lpCls.CimClassName }
if ($rvCls) { $script:rvName = $rvCls.CimClassName }
$script:vpName = $null
if ($vpCls) { $script:vpName = $vpCls.CimClassName }

# EdgeBox のカウンター: インスタンス名 "EdgeBox:Hv VP 0" のように登録名が付く
function Get-VpCounterMap([string]$ClassName, [string]$Name) {
    $map = @{}
    $script:OtherVpCount = 0
    if (-not $ClassName) { return $map }
    foreach ($x in @(Get-CimInstance -ClassName $ClassName -ErrorAction SilentlyContinue)) {
        $n = [string]$x.Name
        if ($n -match '^(.+):[^:]+$' -and $Matches[1] -eq $Name) {
            if ($map.ContainsKey($n)) { $script:OtherVpCount++ }
            $map[$n] = $x
        }
        elseif ($n -and $n -ne "_Total") { $script:OtherVpCount++ }   # 別の登録先の実行単位
    }
    return $map
}
$cpuTool = Import-Module (Join-Path $PSScriptRoot 'cpu-tool.psm1') -PassThru -ErrorAction Stop
$script:HasFullAudit = $cpuTool.ExportedFunctions.ContainsKey('Test-EdgeBoxFullStatus')
$script:CpuBootId = try { Get-EdgeBoxCpuHostBootId } catch { '' }
# 現在の起動・計画に一致する直近の記録のみを扱う。
function Test-FullBound {
    try {
        if (-not $script:Plan -or $script:Plan.Mode -ne "full") { return $false }
        if (-not (Test-Path -LiteralPath $FullFile)) { return $false }
        $fs = Get-Content -LiteralPath $FullFile -Raw -Encoding UTF8 | ConvertFrom-Json
        # PowerShell 7 は JSON の UTC 文字列を DateTime にする。再解析時も UTC を保つ。
        if ($fs.AtUtc -is [datetime]) { $fs.AtUtc = $fs.AtUtc.ToUniversalTime().ToString('o') }
        $planNow = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($fs.VMState -ne 'Running' -or $script:Mem.VmState -ne 'Running' -or
            $planNow.VMId -ne $script:Mem.VmId -or $script:Mem.VcpuCount -ne $script:Plan.Guest.Count -or
            $planNow.VMName -ne $VMName -or ($script:Plan.Host -join ',') -ne ($planNow.HostLps -join ',') -or
            ($script:Plan.Guest -join ',') -ne ($planNow.GuestLps -join ',')) { return $false }
        if ($fs.AuditError -or $planNow.PendingVM -or $fs.VisibleLps -ne $script:Plan.Host.Count -or
            $fs.VcpuCount -ne $script:Plan.Guest.Count -or $fs.Scheduler -notin 'core','classic' -or
            ($fs.Scheduler -ne $planNow.Scheduler -and -not ($planNow.Scheduler -eq 'core' -and $fs.Scheduler -eq 'classic')) -or
            ($fs.ObservedLps -join ',') -ne ($script:Plan.Guest -join ',')) { return $false }
        return (Test-EdgeBoxFullStatus $fs $planNow $script:CpuBootId)
    } catch { return $false }
}

function Get-CounterMap($ClassName) {
    $map = @{}
    if (-not $ClassName) { return $map }
    foreach ($x in @(Get-CimInstance -ClassName $ClassName -ErrorAction SilentlyContinue)) {
        if ($x.Name -notmatch '(\d+)\s*$') { continue }
        if ($map.ContainsKey([int]$Matches[1])) { return @{} }
        $map[[int]$Matches[1]] = $x
    }
    return $map
}
function Get-DeltaPct($A, $B, [string]$Prop) {
    if ($null -eq $A.$Prop -or $null -eq $B.$Prop -or $null -eq $A.Timestamp_Sys100NS -or
        $null -eq $B.Timestamp_Sys100NS -or $B.Timestamp_Sys100NS -le $A.Timestamp_Sys100NS -or
        $B.$Prop -lt $A.$Prop) { return $null }
    $dt = [double]($B.Timestamp_Sys100NS - $A.Timestamp_Sys100NS)
    return [Math]::Min(100.0, 100.0 * ($B.$Prop - $A.$Prop) / $dt)
}

# 同じ番号の LP とルート VP だけを比較する。LP の GuestRunTime は内部処理の時間を含まない。
# 2 種類のカウンターを別々に読むため、ルートの測定区間からはみ出した時間だけで
# 説明できる差は Edge Box の実行とは判定しない。別の LP への振り分けは行わない。
function Measure-LpLoad($A, $B, $RootA, $RootB, [bool]$NoRoot, [bool]$SingleVm) {
    $guest = Get-DeltaPct $A $B 'PercentGuestRunTime'
    # 内部処理は LP 自身の値。直接のカウンターがない環境では同じ LP の合計との差を使う。
    $hv = Get-DeltaPct $A $B 'PercentHypervisorRunTime'
    if ($null -eq $guest) {
        if ($null -eq $hv) { return $null }
        return @{ Win = 0.0; Vm = 0.0; Hv = $hv; Partial = $true }
    }
    if ($null -eq $hv) {
        $total = Get-DeltaPct $A $B 'PercentTotalRunTime'
        if ($null -eq $total -or $total -lt $guest) { return $null }
        $hv = $total - $guest
    }
    $usage = @{ Win = 0.0; Vm = 0.0; Hv = [Math]::Min($hv, 100.0 - $guest); Partial = $false }
    if ($NoRoot) {
        if ($SingleVm) { $usage.Vm = $guest } else { $usage.Partial = $true }
        return $usage
    }
    $root = Get-DeltaPct $RootA $RootB 'PercentGuestRunTime'
    if ($null -eq $root -or $RootA.Timestamp_Sys100NS -ge $B.Timestamp_Sys100NS -or
        $RootB.Timestamp_Sys100NS -le $A.Timestamp_Sys100NS) {
        $usage.Partial = $true
        return $usage
    }

    $win = [Math]::Min($guest, $root)
    $vm = 0.0
    if ($SingleVm -and $guest -gt $win) {
        $before = [Math]::Max(0.0, [double]$RootA.Timestamp_Sys100NS - [double]$A.Timestamp_Sys100NS)
        $after = [Math]::Max(0.0, [double]$B.Timestamp_Sys100NS - [double]$RootB.Timestamp_Sys100NS)
        $rootMax = 100.0 * ([double]($RootB.PercentGuestRunTime - $RootA.PercentGuestRunTime) + $before + $after) /
            ($B.Timestamp_Sys100NS - $A.Timestamp_Sys100NS)
        if ($guest -gt $rootMax) { $vm = $guest - $win }
    }
    $usage.Win = $win
    $usage.Vm = $vm
    $usage.Partial = -not $SingleVm -and $guest -gt $win
    return $usage
}

function Get-VpTotal($Previous, $Current) {
    if (-not $Current.Count -or $Previous.Count -ne $Current.Count) { return $null }
    $sum = 0.0
    foreach ($k in $Current.Keys) {
        $value = Get-DeltaPct $Previous[$k] $Current[$k] 'PercentGuestRunTime'
        if ($null -eq $value) { return $null }
        $sum += $value
    }
    return $sum
}

function Measure-CpuLoad($Previous, $Current, $Plan, [int]$Visible) {
    $lp = $Current.Lp; $rv = $Current.Rv
    $vmTotal = Get-VpTotal $Previous.Vp $Current.Vp
    $rootTotal = Get-VpTotal $Previous.Rv $rv
    if ($Plan.Guest.Count -and $Current.Vp.Count -ne $Plan.Guest.Count) { $vmTotal = $null }
    $singleVm = ($null -ne $vmTotal -and -not $Previous.Other -and -not $Current.Other)
    # ルート VP が無い LP と、カウンターを取得できなかった LP を区別する。
    $rootsMatch = ($Plan.Mode -eq 'full' -and $Plan.Host.Count -eq $Visible -and
        $rv.Count -eq $Visible -and $null -ne $rootTotal)
    foreach ($i in $Plan.Host) {
        if (-not $rv.ContainsKey([int]$i)) { $rootsMatch = $false }
    }
    $stat = @{}
    $mixed = $false
    $partial = $false
    foreach ($i in $lp.Keys) {
        $noRoot = ($rootsMatch -and $Plan.Guest -contains $i -and -not $rv.ContainsKey($i))
        $usage = Measure-LpLoad $Previous.Lp[$i] $lp[$i] $Previous.Rv[$i] $rv[$i] $noRoot $singleVm
        if ($null -eq $usage) { continue }
        $stat[$i] = $usage
        if ($usage.Partial) { $partial = $true }
        if (($Plan.Host -contains $i -and $usage.Vm -gt 1.0) -or
            ($Plan.Guest -contains $i -and $usage.Win -gt 1.0)) { $mixed = $true }
    }
    $complete = (-not $partial -and $stat.Count -eq $lp.Count -and $rv.Count -eq $Visible -and $null -ne $rootTotal -and $singleVm)
    if ($Plan.Mode -eq 'full' -and $lp.Count -ne ($Plan.Host.Count + $Plan.Guest.Count)) { $complete = $false }
    foreach ($i in @($Plan.Host) + @($Plan.Guest)) {
        if (-not $stat.ContainsKey([int]$i)) { $complete = $false }
    }
    if ($rv.Count -ne $Visible -or $Visible -lt 1) { $rootTotal = $null }
    for ($i=0; $i -lt $Visible; $i++) {
        if (-not $rv.ContainsKey($i)) { $rootTotal = $null; $rootsMatch = $false; $complete = $false; break }
    }
    return @{
        Stat = $stat; VmTotal = $vmTotal; RootTotal = $rootTotal; Complete = $complete
        RootsMatch = $rootsMatch; Mixed = $mixed; RootCount = $Visible
    }
}

function Reset-CpuSample {
    $script:Previous = $null
    $script:Stat = @{}
    $script:Load = $null
}

function Get-MonitorStatus {
    if (-not $script:Load) { return '測定待ち' }
    if ($script:Load.Mixed) { return '割り当て外の負荷あり (推定)' }
    if ($script:OtherVpCount) { return '別の登録先も稼働中・内訳未確認' }
    if (-not $script:Load.Complete) { return '計測データ不足・分離未確認' }
    if ($script:Plan.Mode -ne 'full') { return '負荷推定・完全分離の検査なし' }
    if (-not $script:Load.RootsMatch) { return 'Windows の CPU 数・配置を確認' }
    if (-not $script:HasFullAudit) { return '旧版のため分離未確認' }
    if (Test-FullBound) { return '直近の分離検査 OK' }
    return '分離未確認・検査記録を確認'
}

# ============================================================ 状態

$script:Cores  = @(Get-Cores)
$script:Plan   = Get-Plan
$script:Hybrid = (@($script:Cores | Where-Object { $_.Kind -eq "E" }).Count -gt 0)
Reset-CpuSample
$script:OtherVpCount = 0
$script:Mem    = @{ TotalGB = 0.0; WinGB = 0.0; VmGB = 0.0; FreeGB = 0.0; VmAssignedGB = 0.0; VmState = "?"
                    WinCommitPct = 0.0; WinPagesPerSec = 0.0                    # Windows のメモリ負荷 (コミット率・ページング)
                    VmReported = $false; VmVisibleGB = 0.0; VmAvailGB = 0.0    # Edge Box 内部 (統合サービスの報告)
                    VmDemandGB = 0.0; VmPressure = 0.0; VmMemStatus = ""; VmDynamic = $false }
$dmCls = Get-CimClass -ClassName "Win32_PerfFormattedData_*HyperVDynamicMemoryVM" -ErrorAction SilentlyContinue | Select-Object -First 1
$script:dmName = $null
if ($dmCls) { $script:dmName = $dmCls.CimClassName }
$script:LastErr = ""
$script:TickNo  = 0
# この画面自身の負荷 (自プロセスの CPU 時間の増分 / 経過時間。Windows が使える CPU 全体に対する %)
$script:SelfCpu = $null; $script:SelfAt = $null; $script:SelfPct = -1.0

function Sample {
    $script:TickNo++
    if ($script:lpName) {
        # LP とルート VP は続けて読み、差し引く区間のずれを小さくする。
        $lp = Get-CounterMap $script:lpName
        $rv = Get-CounterMap $script:rvName
        $vp = Get-VpCounterMap $script:vpName $VMName
        $current = @{ Lp = $lp; Rv = $rv; Vp = $vp; Other = $script:OtherVpCount }
        if ($script:Previous) {
            $script:Load = Measure-CpuLoad $script:Previous $current $script:Plan ([Environment]::ProcessorCount)
            $script:Stat = $script:Load.Stat
        }
        $script:Previous = $current
    }
    # メモリ: PC 全体 = Windows 使用中 + Edge Box 使用中 (vmmem の実メモリ) + 空き
    try {
        $os = Get-CimInstance Win32_OperatingSystem
        $totGB  = [double]$os.TotalVisibleMemorySize / 1MB      # KB → GB
        $freeGB = [double]$os.FreePhysicalMemory / 1MB
        $vmWs = 0.0
        foreach ($p in @(Get-Process -Name "vmmem*" -ErrorAction SilentlyContinue)) {
            $vmWs += [double]$p.WorkingSet64
        }
        $vmGB = $vmWs / 1GB
        $script:Mem.TotalGB = $totGB
        $script:Mem.FreeGB  = $freeGB
        $script:Mem.VmGB    = $vmGB
        $script:Mem.WinGB   = [Math]::Max(0.0, ($totGB - $freeGB) - $vmGB)
        # Windows のメモリ負荷: コミット率 (仮想メモリの使い切り具合) とページング (ディスクへの退避の激しさ)
        try {
            $pm = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_Memory -ErrorAction Stop | Select-Object -First 1
            $script:Mem.WinCommitPct   = [double]$pm.PercentCommittedBytesInUse
            $script:Mem.WinPagesPerSec = [double]$pm.PagesPersec
        } catch { }
    } catch { }
    # Edge Box の状態と割り当て (重いので 3 回に 1 回)
    if (($script:TickNo % 3) -eq 1) {
        try {
            $vm = Get-VM -Name $VMName -ErrorAction Stop
            $script:Mem.VmState = [string]$vm.State
            $script:Mem.VmId = [string]$vm.Id
            $script:Mem.VcpuCount = [int]$vm.ProcessorCount
            $asg = [double]$vm.MemoryAssigned / 1GB
            if ($asg -le 0) { try { $asg = [double](Get-VMMemory -VMName $VMName -ErrorAction Stop).Startup / 1GB } catch { } }
            $script:Mem.VmAssignedGB = $asg
            # Edge Box 内部のメモリ: Edge Box が 統合サービス (動的メモリの報告) で知らせてくる値。
            # 報告が無い Edge Box (統合サービスの無い OS / 固定メモリ) では外からは見えないので、その旨を出す
            $script:Mem.VmDynamic   = [bool]$vm.DynamicMemoryEnabled
            $script:Mem.VmDemandGB  = [double]$vm.MemoryDemand / 1GB
            $script:Mem.VmMemStatus = [string]$vm.MemoryStatus
            $vis = 0.0; $avail = 0.0; $pres = 0.0
            if ($script:dmName) {
                foreach ($d in @(Get-CimInstance -ClassName $script:dmName -ErrorAction SilentlyContinue)) {
                    if ([string]$d.Name -ne $VMName) { continue }
                    $vis = [double]$d.GuestVisiblePhysicalMemory / 1024.0    # MB → GB
                    $avail = [double]$d.GuestAvailableMemory / 1024.0
                    $pres = [double]$d.CurrentPressure
                }
            }
            $script:Mem.VmVisibleGB = $vis; $script:Mem.VmAvailGB = $avail; $script:Mem.VmPressure = $pres
            $script:Mem.VmReported  = (($vis -gt 0 -and $avail -gt 0) -or $script:Mem.VmDemandGB -gt 0)
        } catch { $script:Mem.VmState = "取得不可 (" + $(if ($script:VmLookupError) { $script:VmLookupError } else { "登録と管理権限を確認してください" }) + ")" }
    }
    # この画面自身の負荷
    try {
        $me = [System.Diagnostics.Process]::GetCurrentProcess()
        $cpu = $me.TotalProcessorTime; $now = Get-Date
        if ($script:SelfAt) {
            $dt = ($now - $script:SelfAt).TotalSeconds
            if ($dt -gt 0) { $script:SelfPct = 100.0 * ($cpu - $script:SelfCpu).TotalSeconds / $dt / [Math]::Max(1, [Environment]::ProcessorCount) }
        }
        $script:SelfCpu = $cpu; $script:SelfAt = $now
    } catch { }

}

function Get-Avg($Lps, [string]$Key) {
    $vals = @()
    foreach ($l in @($Lps)) {
        $s = $script:Stat[[int]$l]
        if (-not $s -or $s.Partial) { return $null }
        $value = [double]$s[$Key]
        if ($Key -eq 'Vm') { $value += [double]$s.Hv }
        $vals += $value
    }
    if ($vals.Count -eq 0) { return $null }
    return [double](($vals | Measure-Object -Average).Average)
}

# ============================================================ 描画

# 色: 青 = Windows / 緑 = Edge Box。背景は灰色 (#616061)。棒の空き部分は背景より一段濃くする。
# 内部処理は緑に含め、赤い下線は Windows と EdgeBox の実行だけで判定する。
$ColWin  = [CoreUi.Theme]::Win
$ColVm   = [CoreUi.Theme]::Edge
$ColFree = [CoreUi.Theme]::Inset
$BrWin   = New-Object System.Drawing.SolidBrush $ColWin
$BrVm    = New-Object System.Drawing.SolidBrush $ColVm
# 棒の塗りは少しだけ落ち着かせる (画面いっぱいに並ぶため、純色だと強すぎる)
$BrWinBar = New-Object System.Drawing.SolidBrush ([CoreUi.Theme]::Mix([CoreUi.Theme]::Panel, $ColWin, 0.8))
$BrVmBar  = New-Object System.Drawing.SolidBrush ([CoreUi.Theme]::Mix([CoreUi.Theme]::Panel, $ColVm, 0.82))
$BrFree  = New-Object System.Drawing.SolidBrush $ColFree
$BrText  = New-Object System.Drawing.SolidBrush ([CoreUi.Theme]::Text)
$BrGray  = New-Object System.Drawing.SolidBrush ([CoreUi.Theme]::SubText)
# P / E の印は明るさで分ける (緑・青は Windows / Edge Box の色なので使わない)
$BrP     = New-Object System.Drawing.SolidBrush ([CoreUi.Theme]::Text)                            # P コアの印
$BrE     = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(224, 224, 224))   # E コアの印
$BrBad   = New-Object System.Drawing.SolidBrush ([CoreUi.Theme]::ErrText)                         # 混ざっている印 (文字)
$BrGood  = New-Object System.Drawing.SolidBrush ([CoreUi.Theme]::OkText)                          # 分かれている印 (文字)
# 混ざっている印は文字の色だけに頼らず、赤い下線と「△」も付ける (灰色の背景では淡い赤と白が見分けにくいため)
$BrBadMark = New-Object System.Drawing.SolidBrush ([CoreUi.Theme]::Err)
# 文字に使う Windows / Edge Box の色 (灰色の背景の上でも読めるよう明るくしたもの)
$BrWinText = New-Object System.Drawing.SolidBrush ([CoreUi.Theme]::WinText)
$BrVmText  = New-Object System.Drawing.SolidBrush ([CoreUi.Theme]::EdgeText)
$PenHost  = New-Object System.Drawing.Pen -ArgumentList @([CoreUi.Theme]::Mix([CoreUi.Theme]::Border, $ColWin, 0.8), [float]1.5)
$PenGuest = New-Object System.Drawing.Pen -ArgumentList @([CoreUi.Theme]::Mix([CoreUi.Theme]::Border, $ColVm, 0.8), [float]1.5)
$PenNone  = New-Object System.Drawing.Pen -ArgumentList @([CoreUi.Theme]::Border, [float]1)
$PenRule  = New-Object System.Drawing.Pen -ArgumentList @([CoreUi.Theme]::Border, [float]1)
$FontTitle = [CoreUi.Theme]::UiBold
$FontBody  = [CoreUi.Theme]::Ui
$FontSmall = [CoreUi.Theme]::UiSmall
$FontNum   = New-Object System.Drawing.Font -ArgumentList @([CoreUi.Theme]::MonoFamily, [float]9, [System.Drawing.FontStyle]::Bold)
$FontPct   = [CoreUi.Theme]::Mono

function Rect([int]$x, [int]$y, [int]$w, [int]$h) {
    if ($w -lt 0) { $w = 0 }; if ($h -lt 0) { $h = 0 }
    return New-Object System.Drawing.Rectangle -ArgumentList @($x, $y, $w, $h)
}
function PointF([double]$x, [double]$y) { return New-Object System.Drawing.PointF -ArgumentList @([float]$x, [float]$y) }

function Draw-Legend($g, [int]$x, [int]$y) {
    $items = @(@($BrVm, "EdgeBox の実行"), @($BrWin, "Windows の実行"))
    foreach ($it in $items) {
        $g.FillRectangle($it[0], (Rect $x $y 12 12))
        $g.DrawString($it[1], $FontSmall, $BrText, (PointF ($x + 16) ($y - 2)))
        $x += 16 + [int]$g.MeasureString($it[1], $FontSmall).Width + 14
    }
}

# 論理 CPU を番号順に並べる (種類 P/E と、属するコアの名前を付ける)
function Get-LpList {
    $list = @()
    foreach ($c in $script:Cores) {
        foreach ($lp in $c.Lps) { $list += [pscustomobject]@{ Lp = [int]$lp; Kind = $c.Kind; Core = $c.Label } }
    }
    return @($list | Sort-Object Lp)
}

# 論理 CPU を番号順に格子で描く: 上に「CPU 番号」と種類 (P0/E3)、縦棒、下に使用率 (%)
# (以前はコアごとに P/E の行に分けていたため、番号順に追いにくく、細い棒では数字も出なかった)
# $only = 表示する論理 CPU 番号の一覧 ($null = 全部)。$side = "host" (Windows 用) / "guest" (Edge Box 用) / ""
# $cols = 1 行に並べる数 (0 = 幅から決める)。区画どうしで同じ数を渡すと、棒の幅と高さがそろう
# Windows 用の区画で Edge Box が動いた、または Edge Box 用の区画で Windows が動いた論理 CPU は、使用率を赤で出す
function Draw-LpGrid($g, [int]$x, [int]$y, [int]$w, [int]$h, [string]$title, $only, [string]$side, [int]$cols = 0) {
    $lps = @(Get-LpList)
    if ($only) { $lps = @($lps | Where-Object { $only -contains $_.Lp }) }
    if ($title) {
        # 区画の見出し: 左に区画の色の印 (青 = Windows 用 / 緑 = Edge Box 用)
        $mark = if ($side -eq "host") { $BrWin } elseif ($side -eq "guest") { $BrVm } else { $BrGray }
        $g.FillRectangle($mark, (Rect $x ($y + 4) 3 12))
        $g.DrawString($title, $FontTitle, $BrText, (PointF ($x + 9) $y))
        $y += 22; $h -= 22
    }
    if ($lps.Count -eq 0) { $g.DrawString("(該当する CPU なし)", $FontBody, $BrGray, (PointF $x $y)); return }
    $minSlot = 54
    if ($cols -lt 1) { $cols = [Math]::Max(1, [Math]::Min($lps.Count, [int]($w / $minSlot))) }
    $rows = [int][Math]::Ceiling($lps.Count / $cols)
    $slotW = [int]($w / $cols)
    $rowH = [int]($h / $rows)
    if ($rowH -lt 80) { $rowH = 80 }
    $i = 0
    foreach ($e in $lps) {
        $r = [int][Math]::Floor($i / $cols); $ci = $i % $cols; $i++
        $sx = $x + $ci * $slotW; $sy = $y + $r * $rowH
        $vm = 0.0; $win = 0.0
        $st = $script:Stat[[int]$e.Lp]
        if ($st) { $vm = [double]$st.Vm; $win = [double]$st.Win }
        $green = $vm + [double]$st.Hv
        $total = $green + $win
        # 上: 番号と種類
        $g.DrawString(("CPU {0}" -f $e.Lp), $FontNum, $BrText, (PointF ($sx + 2) $sy))
        $brKind = if ($e.Kind -eq "P") { $BrP } elseif ($e.Kind -eq "E") { $BrE } else { $BrGray }
        $g.DrawString($e.Core, $FontSmall, $brKind, (PointF ($sx + 3) ($sy + 16)))
        # 縦棒 (枠の色 = 割り当ての計画: 青 = Windows 用 / 緑 = Edge Box 用)
        $barTop = $sy + 33
        $barH = $rowH - 33 - 20
        if ($barH -lt 12) { $barH = 12 }
        $bx = $sx + 4; $bw = $slotW - 8
        $pen = $PenNone
        if ($script:Plan.Guest -contains $e.Lp) { $pen = $PenGuest } elseif ($script:Plan.Host -contains $e.Lp) { $pen = $PenHost }
        $g.DrawRectangle($pen, (Rect ($bx - 1) ($barTop - 1) ($bw + 2) ($barH + 2)))
        $g.FillRectangle($BrFree, (Rect $bx $barTop $bw $barH))
        $hVm  = [int]($barH * $green / 100.0)
        $hWin = [int]($barH * $win / 100.0)
        if (($hVm + $hWin) -gt $barH) { $hWin = [Math]::Max(0, $barH - $hVm) }
        $yy = $barTop + $barH
        if ($hVm -gt 0)  { $yy -= $hVm;  $g.FillRectangle($BrVmBar,  (Rect $bx $yy $bw $hVm)) }
        if ($hWin -gt 0) { $yy -= $hWin; $g.FillRectangle($BrWinBar, (Rect $bx $yy $bw $hWin)) }
        # 下: 使用率 (常に表示)。区画に合わない側の使用が 1% を超えていれば赤 (混ざっている印)
        $brPct = $BrText
        if (($side -eq "host" -and $vm -gt 1.0) -or ($side -eq "guest" -and $win -gt 1.0)) { $brPct = $BrBad }
        $pct = if ($st -and -not $st.Partial) { "{0:N0}%" -f $total } else { "--" }
        $g.DrawString($pct, $FontPct, $brPct, (PointF ($sx + 2) ($barTop + $barH + 3)))
        if ($brPct -eq $BrBad) { $g.FillRectangle($BrBadMark, (Rect ($sx + 2) ($barTop + $barH + 17) $bw 2)) }
    }
}

function Draw-All($g, [int]$W, [int]$H) {
    $g.Clear([CoreUi.Theme]::Bg)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::None
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
    $pad = 10

    # --- 見出し: 平均 ---
    $hostLps = @($script:Plan.Host); $guestLps = @($script:Plan.Guest)
    $allLps = @($script:Stat.Keys)
    # 見出しは各区画内の同じ色の棒を平均する。欠測をゼロに置き換えない。
    $win = if ($hostLps.Count) { Get-Avg $hostLps 'Win' } else { Get-Avg $allLps 'Win' }
    $green = if ($guestLps.Count) { Get-Avg $guestLps 'Vm' } else { Get-Avg $allLps 'Vm' }
    $winAvg = if ($null -eq $win) { "--" } else { "{0:N0}%" -f $win }
    $vmAvg = if ($null -eq $green) { "--" } else { "{0:N0}%" -f $green }
    if ($hostLps.Count -gt 0) {
        $l1 = "Windows : 平均 {0}   (割り当て CPU {1} / {2} スレッド)" -f $winAvg, (ConvertTo-LpRangeText $hostLps), $hostLps.Count
        if ($script:Load.RootCount) { $l1 += "   Windows 可視 $($script:Load.RootCount) LP" }
    } else {
        $l1 = "Windows : 平均 {0}   (割り当てなし = 全コア)" -f $winAvg
    }
    if ($guestLps.Count -gt 0) {
        $l2 = "EdgeBox : 平均 {0}   (割り当て CPU {1} / {2} スレッド)   状態: {3}" -f $vmAvg, (ConvertTo-LpRangeText $guestLps), $guestLps.Count, $script:Mem.VmState
    } else {
        $l2 = "EdgeBox : 平均 {0}   状態: {1}" -f $vmAvg, $script:Mem.VmState
    }
    $g.DrawString($l1, $FontBody, $BrWinText, (PointF $pad 4))
    $g.DrawString($l2, $FontBody, $BrVmText,  (PointF $pad 22))
    Draw-Legend $g ([Math]::Max($pad, $W - 400)) 8
    $top = 46
    if (-not $script:lpName) {
        $g.DrawString("EdgeBox の CPU 使用率を取得できません。性能カウンターを確認してください。", $FontBody, $BrBad, (PointF $pad 44))
        $top = 66
    }
    $avail = $H - $top - $pad
    $gridW = $W - 2 * $pad

    if ($hostLps.Count -gt 0 -and $guestLps.Count -gt 0) {
        # --- 区画ごとに分けて、論理 CPU を番号順に (P/E は色付きの印で区別) ---
        $allLpNums = @((Get-LpList) | ForEach-Object { $_.Lp })
        $other = @($allLpNums | Where-Object { ($hostLps -notcontains $_) -and ($guestLps -notcontains $_) })
        $secs = @()
        $secs += ,@(("Windows 用  (CPU {0} / {1} スレッド)" -f (ConvertTo-LpRangeText $hostLps), $hostLps.Count), $hostLps, "host")
        $secs += ,@(("EdgeBox 用  (CPU {0} / {1} スレッド)" -f (ConvertTo-LpRangeText $guestLps), $guestLps.Count), $guestLps, "guest")
        if ($other.Count -gt 0) { $secs += ,@(("割り当て外  (CPU {0})" -f (ConvertTo-LpRangeText $other)), $other, "") }
        # どの区画も同じ列数で並べ、棒の幅と高さをそろえる (Edge Box 用も Windows 用と同じ縦長の棒にする)。
        # 高さは各区画の行数に応じて配分する (見出し 22 px + 行数 × 1 行の高さ)
        $maxN = 1; foreach ($sec in $secs) { $maxN = [Math]::Max($maxN, $sec[1].Count) }
        $cols = [Math]::Max(1, [Math]::Min($maxN, [int]($gridW / 54)))
        $rowsAll = 0; foreach ($sec in $secs) { $rowsAll += [Math]::Max(1, [int][Math]::Ceiling($sec[1].Count / $cols)) }
        $rowH = [Math]::Max(80, [int](($avail - 22 * $secs.Count) / $rowsAll))
        $y = $top
        foreach ($sec in $secs) {
            $hh = 22 + [Math]::Max(1, [int][Math]::Ceiling($sec[1].Count / $cols)) * $rowH
            Draw-LpGrid $g $pad $y $gridW $hh $sec[0] $sec[1] $sec[2] $cols
            $y += $hh
        }
    } else {
        $g.DrawString("割り当ての計画がありません (設定コンソールで CPU コアを分割すると、区画ごとに表示します)", $FontBody, $BrGray, (PointF $pad $top))
        Draw-LpGrid $g $pad ($top + 22) $gridW ($avail - 22) "" $null ""
    }
}
# ============================================================ ウィンドウ

# --- 普通のアプリらしく見せる: 専用のアイコンと、タスクバーでの独立 ---
# これを入れないと、PowerShell のアイコンで PowerShell と同じ束にまとめられてしまう
if (-not ("Win.AppShell" -as [type])) {
    Add-Type -Namespace Win -Name AppShell -MemberDefinition @'
[DllImport("shell32.dll", CharSet = CharSet.Unicode)]
public static extern int SetCurrentProcessExplicitAppUserModelID(string AppID);
'@ -ErrorAction SilentlyContinue
}
try { [Win.AppShell]::SetCurrentProcessExplicitAppUserModelID("Edge Box.Monitor") | Out-Null } catch { }

$form = New-Object System.Windows.Forms.Form
Initialize-UiForm $form
$appIcon = Get-UiAppIcon "monitor"
if ($appIcon) { $form.Icon = $appIcon }
$form.Text = "EdgeBox 監視 — 各コアの負荷"
$form.ClientSize = New-Object System.Drawing.Size(1120, 600)
$form.StartPosition = "CenterScreen"
$form.FormBorderStyle = "FixedDialog"   # 大きさは固定
$form.MaximizeBox = $false
$form.MinimizeBox = $true              # 最小化してしまっておける
$form.TopMost = [bool]$TopMost

# 上のバー: 更新間隔・常に手前・状態
$top = New-Object CoreUi.Strip
$top.Line = "Bottom"
$top.Dock = "Top"
$top.Height = 44
$top.Width = $form.ClientSize.Width
$lblIv = New-UiLabel "更新間隔" 14 13 0 "sub"
$cmbIv = New-Object CoreUi.DarkComboBox
$cmbIv.DropDownStyle = "DropDownList"
[void]$cmbIv.Items.AddRange(@("1 秒", "2 秒", "5 秒"))
$cmbIv.Location = New-Object System.Drawing.Point(78, 8)
$cmbIv.Size = New-Object System.Drawing.Size(80, 28)
$cmbIv.SelectedIndex = $(if ($IntervalMs -ge 5000) { 2 } elseif ($IntervalMs -ge 2000) { 1 } else { 0 })
$chkTop = New-Object CoreUi.ToggleSwitch
$chkTop.Text = "常に手前に表示"
$chkTop.Location = New-Object System.Drawing.Point(176, 9)
$chkTop.Size = New-Object System.Drawing.Size(160, 26)
$chkTop.Checked = [bool]$TopMost
$lblStatus = New-UiLabel "" 352 13 754 "small"
$lblStatus.Anchor = "Top,Left,Right"
$top.Controls.AddRange(@($lblIv, $cmbIv, $chkTop, $lblStatus))

# 描画面 (ちらつき防止のため二重バッファ)
$panel = New-Object System.Windows.Forms.Panel
$panel.Dock = "Fill"
$panel.BackColor = [CoreUi.Theme]::Bg
try {
    $prop = $panel.GetType().GetProperty("DoubleBuffered",
        ([System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic))
    $prop.SetValue($panel, $true, $null)
} catch { }

$form.Controls.Add($panel)   # Fill を先に、Top を後に追加すると Top の分だけ Fill が避ける
$form.Controls.Add($top)

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = [Math]::Max(500, $IntervalMs)

$panel.Add_Paint({
    param($s, $e)
    try { Draw-All $e.Graphics $s.ClientSize.Width $s.ClientSize.Height } catch { }
})
$panel.Add_Resize({ $panel.Invalidate() })

$timer.Add_Tick({
    if ($form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) { Reset-CpuSample; return }   # しまっている間は休む
    try { Sample; $script:LastErr = "" } catch { Reset-CpuSample; $script:LastErr = "EdgeBox の負荷を取得できません。性能カウンターと権限を確認してください。" }
    if ($script:LastErr) { $lblStatus.Text = "エラー: $($script:LastErr)" }
    else {
        $selfTxt = if ($script:SelfPct -ge 0) { "   この画面自身の負荷 {0:N1}%" -f $script:SelfPct } else { "" }
        $proofText = Get-MonitorStatus
        $lblStatus.Text = "更新 " + (Get-Date -Format "HH:mm:ss") + $selfTxt + "   $proofText   (枠は計画・棒は推定)"
    }
    $panel.Invalidate()
})
$cmbIv.Add_SelectedIndexChanged({
    $timer.Interval = @(1000, 2000, 5000)[$cmbIv.SelectedIndex]
    Reset-CpuSample   # 間隔を変えた直後の 1 回は捨てる
})
$chkTop.Add_CheckedChanged({ $form.TopMost = $chkTop.Checked })
$form.Add_Shown({
    try { Sample } catch { }
    $timer.Start()
})
$form.Add_FormClosing({ $timer.Stop() })

[void]$form.ShowDialog()
