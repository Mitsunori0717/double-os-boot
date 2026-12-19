<#
.SYNOPSIS
    Windows と EdgeBox の間で CPU コアを分割し、固定割り当て (ピンニング) します。

.DESCRIPTION
    2 つの分割モードがあります。どちらも -Undo で完全に元へ戻せます。

    ■ runtime モード (再起動不要・root スケジューラ用)
        EdgeBox の登録 ID とプロセスの親子関係を確認し、vmmem と vmwp のプロセスアフィニティを
        設定して読み戻します。対応を特定できないときは設定を保留します。
        常駐 'CpuPartition-Watch' は変更可能な Windows プロセスを 3 秒ごとに見回り、
        EdgeBox を約 10 秒ごとに再確認します。保護プロセス、割り込み、別の登録先の処理などが
        同じコアを使う可能性があり、物理コアの専有や収集期限は保証できません。

    ■ full モード (起動設定と再起動後の実効検査)
        Windows ルート VP の配置と Edge Box 用の物理コア、CPU グループを照合します。
        独立性を確認できない場合は EdgeBox の新規起動を保留します。
        稼働中の EdgeBox は強制停止しません。専用コアでも割り込みや共有 I/O の時間は保証できません。
        Windows クライアントでのスケジューラ変更は Microsoft のサポート外です。

.EXAMPLE
    .\cpu-partition.ps1                                   # 現状の確認 (何も変更しない)
    .\cpu-partition.ps1 -HostCores 4                      # 分割案のプレビュー (何も変更しない)
    .\cpu-partition.ps1 -Apply -Mode runtime -HostCores 4 # 再起動なしで分割 (Windows に物理4コア)
    .\cpu-partition.ps1 -Apply -Mode full    -HostCores 4 # 完全分割 (再起動→もう一度同じコマンド)
    .\cpu-partition.ps1 -Verify                           # 負荷の推定と full の実効配置を読み取り専用で確認
    .\cpu-partition.ps1 -Verify -VerifyDirectory 'C:\double-os-boot\console\windows-cpu-partition'
    .\cpu-partition.ps1 -SelfTest                         # 撤退手順の予行 (収集は止まらない)
    .\cpu-partition.ps1 -MemoryGB 12                      # Edge Box のメモリを 12 GB に (Edge Box 停止中に反映)
    .\cpu-partition.ps1 -MemoryGB 12 -RestartVM           # 今すぐ反映 (Edge Box を停止→設定→起動)
    .\cpu-partition.ps1 -Undo                             # 全て元に戻す

.EXAMPLE
    # P/E コア混成 CPU (Intel 12世代以降) や、割り当てを番号で決めたい場合
    .\cpu-partition.ps1 -Apply -Mode runtime -HostLps "0-11" -GuestLps "12-19"

.NOTES
    管理者権限の PowerShell で実行してください。負荷のみの採取は管理者なしでも可能です。
    -VerifyDirectory で指定した運用フォルダーから計画と署名済み tools\CpuGroups.exe を読みます。
    設定は cpu-partition.json に保存され、自動タスクが参照します。
    EdgeBox の登録名は -VMName で指定します。既定の登録名は EdgeBox です。
#>
[CmdletBinding()]
param(
    [string]$VMName = "EdgeBox",

    # --- 適用 ---
    [switch]$Apply,
    [switch]$RefreshFull,       # 稼働中の登録済み full を照合し、5 分反復の起動タスクを更新
    [string]$ExpectedComputerName,
    [string[]]$AllowedIPv4,
    [ValidateSet("runtime", "full")]
    [string]$Mode = "",

    # Windows に残す物理コア数 (SMT 有効なら論理 CPU は 2 倍になる)
    [int]$HostCores = 0,
    # Edge Box に渡す物理コア数 (省略時: 残り全部)
    [int]$GuestCores = 0,
    # 論理 CPU 番号での明示指定 (例: "0-7" や "0-3,8-11")。指定時は -HostCores より優先
    [string]$HostLps = "",
    [string]$GuestLps = "",

    # full モードで使うハイパーバイザースケジューラ (core 推奨。classic は旧方式)
    [ValidateSet("core", "classic")]
    [string]$Scheduler = "core",

    [switch]$NoPriorityBoost,   # runtime: vmmem の優先度昇格をしない
    [switch]$NoContain,         # runtime: Windows 側のプロセスを Windows 用コアへ締め出す常駐 (CpuPartition-Watch) を使わない
    [switch]$NoReserve,         # 旧コマンド互換。分離失敗時に予約率は変更しない
    [switch]$AutoGetTools,      # full: CpuGroups.exe を確認なしで取得する (設定コンソール用)
    [switch]$AllowMissingVM,    # Edge Box が未作成でも計画を保存する (作成・起動後に自動タスクが適用)

    # --- 確認・解除 ---
    [switch]$Verify,            # 負荷の推定と full の実効配置を読み取る
    [string]$VerifyDirectory,   # -Verify 専用。既存の CPU 運用フォルダー
    [int]$Seconds = 5,          # -Verify の採取時間
    [switch]$Undo,              # 全設定の解除
    [switch]$SelfTest,          # 撤退手順の予行 (-Undo → 再適用 まで自動。収集は止まらない)

    # --- メモリ ---
    [int]$MemoryGB = 0,         # Edge Box に割り当てるメモリ (GB)。0 = 変更しない
    [switch]$RestartVM,         # -MemoryGB: Edge Box が実行中なら 停止→設定→起動 で今すぐ反映する

    # --- 内部用 (自動タスクが呼ぶ) ---
    [switch]$ApplyRuntime,
    [switch]$Watch,             # 常駐: vmmem を Edge Box 用コアへ、それ以外の全プロセスを Windows 用コアへ固定し続ける
    [switch]$PrepareOnly,       # 起動操作の呼び出し元が EdgeBox を起動する
    [switch]$BootApply,         # full モードの起動時処理: CPU グループを作り直して Edge Box を固定し、Edge Box を起動する
    [switch]$Quiet,
    [switch]$NoConfirm
)

$ErrorActionPreference = "Stop"

# 併用した操作に進む前に中止する。指定先から PowerShell のコードは読み込まない。
if ($PSBoundParameters.ContainsKey('Verify') -or $PSBoundParameters.ContainsKey('VerifyDirectory')) {
    if (-not $Verify -or $Seconds -lt 1 -or
        @($PSBoundParameters.Keys | Where-Object { $_ -notin 'Verify','VerifyDirectory','Seconds','VMName' }).Count) {
        throw '-Verify には -VerifyDirectory、-Seconds (1 以上)、-VMName だけを併用できます。'
    }
}

Import-Module (Join-Path $PSScriptRoot 'cpu-tool.psm1') -ErrorAction Stop

$ConfigFile  = Join-Path $PSScriptRoot "cpu-partition.json"
$LogFile     = Join-Path $PSScriptRoot "cpu-partition-log.txt"
$ToolsDir    = Join-Path $PSScriptRoot "tools"
if ($PSBoundParameters.ContainsKey('VerifyDirectory')) {
    $directory = Get-Item -LiteralPath $VerifyDirectory -ErrorAction Stop
    if ($directory -isnot [IO.DirectoryInfo]) { throw '運用中の CPU フォルダーを指定してください。' }
    $ConfigFile = Join-Path $directory.FullName 'cpu-partition.json'
    $ToolsDir = Join-Path $directory.FullName 'tools'
}
$PinTaskName = "CpuPartition-Pin"
$WatchTaskName = "CpuPartition-Watch"                        # 締め出しの常駐タスク
$BootTaskName  = "CpuPartition-Boot"                         # full モード: 起動のたびに CPU グループを作り直すタスク
$FullStatusFile = Join-Path $PSScriptRoot "cpu-full-status.json"   # full モードの成立状態 (監視画面・設定コンソールが読む)
$ContainStatusFile = Join-Path $PSScriptRoot "cpu-contain-status.json"   # 常駐の状態 (監視画面が読む)
$AppsFile    = Join-Path $PSScriptRoot "cpu-apps.json"       # アプリ単位の割り当て (締め出しの例外)
$GroupId     = "b0edb0ed-c01e-4a11-8000-0000000000e1"   # 本ツール専用の CPU グループ固定 ID
$NullGroupId = "00000000-0000-0000-0000-000000000000"
$CpuGroupsUrl = "https://go.microsoft.com/fwlink/?linkid=865968"  # Microsoft 公式配布の CpuGroups.exe

# ============================================================ 共通ヘルパー

function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-PinLog([string]$Text) {
    try {
        $line = "{0}  {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Text
        Add-Content -Path $LogFile -Value $line -Encoding UTF8
        $lines = @(Get-Content $LogFile -Encoding UTF8)
        if ($lines.Count -gt 400) {
            $lines | Select-Object -Last 200 | Set-Content -Path $LogFile -Encoding UTF8
        }
    } catch { }
}

# 1 行 1 イベント。人向けの短いログとは別に、日ごとの検査証跡を残す。
function Write-CpuAudit([string]$Mode, [hashtable]$Entry) {
    $now = [datetime]::UtcNow
    $Entry['AtUtc'] = $now.ToString('o')
    $Entry['Mode'] = $Mode
    $Entry['Computer'] = $env:COMPUTERNAME
    $Entry['ProcessId'] = $PID
    if (-not $Entry.BootId) {
        try { $Entry['BootId'] = Get-EdgeBoxCpuHostBootId } catch { $Entry['BootId'] = $null }
    }
    $path = Join-Path $PSScriptRoot ('cpu-audit-' + $now.ToString('yyyyMMdd') + '.jsonl')
    try {
        $line = (ConvertTo-Json -InputObject $Entry -Compress -Depth 6) + [Environment]::NewLine
        for ($attempt=0; $attempt -lt 4; $attempt++) {
            try {
                [IO.File]::AppendAllText($path, $line, [Text.UTF8Encoding]::new($false))
                return
            } catch [IO.IOException] {
                if ($attempt -eq 3) { throw }
                Start-Sleep -Milliseconds 50
            }
        }
    } catch {
        $reason = "CPU audit write failed: $($_.Exception.Message)"
        Write-PinLog $reason
        Write-Warning $reason
        $Entry['AuditError'] = $reason
    }
}

function Say([string]$Text, [string]$Color = "Gray") {
    if (-not $Quiet) { Write-Host $Text -ForegroundColor $Color }
}

# 途中で失敗しても、必ず理由をログと画面に残す (設定コンソールはこのログを表示する)
trap {
    $msg = $_.Exception.Message
    $at  = ""
    try { $at = ($_.InvocationInfo.PositionMessage -split "`n")[0].Trim() } catch { }
    if (-not ($PSBoundParameters.ContainsKey('Verify') -or $PSBoundParameters.ContainsKey('VerifyDirectory'))) {
        try { Write-PinLog "エラー: $msg  $at" } catch { }
        if ($RefreshFull) {
            try { Write-CpuAudit 'full' @{Source='refresh-error';Result='fail';Message=$msg} } catch { }
        }
    }
    Write-Host ""
    Write-Host "エラー: $msg" -ForegroundColor Red
    if ($at) { Write-Host "  $at" -ForegroundColor DarkGray }
    exit 1
}

# --- CPU トポロジ (物理コア数・論理 CPU 数・SMT・P/E 混成の疑い) ---
function Get-CpuTopology {
    $procs = @(Get-CimInstance Win32_Processor)
    $cores = [int](($procs | Measure-Object -Property NumberOfCores -Sum).Sum)
    $lps   = [int](($procs | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum)
    $smt = 1
    if ($cores -gt 0 -and ($lps % $cores) -eq 0) { $smt = [int]($lps / $cores) }
    # 全コア SMT (lps=2*cores) でも SMT なし (lps=cores) でもない → P/E 混成の可能性
    $hybrid = ($cores -gt 0) -and ($lps -ne $cores) -and ($lps -ne 2 * $cores)
    [pscustomobject]@{
        Cores = $cores; Lps = $lps; SmtPerCore = $smt; HybridSuspected = $hybrid
        Name = (($procs | ForEach-Object { $_.Name.Trim() }) -join " / ")
    }
}

# --- "0-3,8" 形式 → 論理 CPU 番号の配列 ---
function ConvertTo-LpArray([string]$Spec, [int]$Max) {
    $list = New-Object System.Collections.Generic.List[int]
    foreach ($part in ($Spec -split ",")) {
        $p = $part.Trim()
        if ($p -eq "") { continue }
        if ($p -match '^(\d+)-(\d+)$') {
            $a = [int]$Matches[1]; $b = [int]$Matches[2]
        } elseif ($p -match '^\d+$') {
            $a = [int]$p; $b = [int]$p
        } else {
            throw "CPU 番号の書式が不正です: '$p' (例: 0-3,8,10-11)"
        }
        if ($b -lt $a) { throw "範囲が逆順です: '$p'" }
        if ($b -ge $Max) { throw "論理 CPU $b は存在しません (この PC にあるのは 0〜$($Max - 1))" }
        for ($i = $a; $i -le $b; $i++) { [void]$list.Add($i) }
    }
    $arr = @($list | Sort-Object -Unique)
    return ,$arr
}

# --- 論理 CPU 番号の配列 → "0-3,8" 形式 ---
function ConvertTo-LpRangeText([int[]]$Lps) {
    if (-not $Lps -or $Lps.Count -eq 0) { return "(なし)" }
    $sorted = @($Lps | Sort-Object -Unique)
    $parts = @()
    $start = $sorted[0]; $prev = $sorted[0]
    for ($k = 1; $k -lt $sorted.Count; $k++) {
        $i = $sorted[$k]
        if ($i -eq ($prev + 1)) { $prev = $i; continue }
        if ($start -eq $prev) { $parts += "$start" } else { $parts += "$start-$prev" }
        $start = $i; $prev = $i
    }
    if ($start -eq $prev) { $parts += "$start" } else { $parts += "$start-$prev" }
    return ($parts -join ",")
}

function Get-LpMask([int[]]$Lps) {
    $mask = [int64]0
    foreach ($i in $Lps) {
        if ($i -ge 63) { throw "論理 CPU 63 以上のピン留めは本スクリプト未対応です" }
        $mask = $mask -bor ([int64]1 -shl $i)
    }
    return $mask
}

# --- 現在のハイパーバイザースケジューラ種別 (起動イベントの値から判定) ---
function Get-HvSchedulerType {
    try {
        $ev = Get-WinEvent -FilterHashtable @{ ProviderName = "Microsoft-Windows-Hyper-V-Hypervisor"; Id = 2 } `
            -MaxEvents 1 -ErrorAction Stop
        $boot = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime
        if (-not $ev.TimeCreated -or $ev.TimeCreated -lt $boot.AddSeconds(-5) -or $ev.TimeCreated -gt (Get-Date)) { return 'unknown' }
        $val = 0
        if ($ev.Properties.Count -ge 1) { $val = [int]$ev.Properties[0].Value }
        if ($val -eq 0 -and $ev.Message -match '0x([0-9a-fA-F]+)') {
            $val = [Convert]::ToInt32($Matches[1], 16)
        }
        switch ($val) {
            1 { return "classic" }   # classic (SMT 無効)
            2 { return "classic" }
            3 { return "core" }
            4 { return "root" }
        }
        return "unknown"
    } catch {
        return "unknown"   # ハイパーバイザー未起動 (Hyper-V 無効) 等
    }
}

# --- bcdedit に書かれているハイパーバイザー設定 (要管理者) ---
# 注: 各関数の先頭で $ErrorActionPreference を Continue に戻しているのは、
#     Stop のまま外部コマンドの stderr を 2>&1 で拾うと、その時点でスクリプト全体が
#     停止してしまう (Windows PowerShell 5.1 の仕様) ため。
function Get-BcdHvSettings {
    $ErrorActionPreference = "Continue"
    $out = (bcdedit /enum "{current}" 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) { throw "bcdedit を実行できません (管理者権限が必要です)" }
    $sched = $null; $rootproc = $null
    if ($out -match '(?m)^\s*hypervisorschedulertype\s+(\S+)') { $sched = $Matches[1].ToLower() }
    if ($out -match '(?m)^\s*hypervisorrootproc\s+(\S+)') {
        $v = $Matches[1]
        if ($v -match '^0x') { $rootproc = [Convert]::ToInt32($v.Substring(2), 16) }
        else { $rootproc = [int]$v }
    }
    [pscustomobject]@{ SchedulerType = $sched; RootProc = $rootproc }
}

function Invoke-Bcdedit([string[]]$BcdArgs) {
    $ErrorActionPreference = "Continue"
    $out = (& bcdedit $BcdArgs 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw "bcdedit $($BcdArgs -join ' ') が失敗しました: $out" }
}

# 値が存在しない場合も正常系として扱う削除 (戻り値: 削除したか)
function Invoke-BcdDeleteValue([string]$Name) {
    $ErrorActionPreference = "Continue"
    bcdedit /deletevalue $Name 2>&1 | Out-Null
    return ($LASTEXITCODE -eq 0)
}

# --- 保存済み設定 ---
function Get-SavedConfig {
    if (-not (Test-Path -LiteralPath $ConfigFile)) { return $null }
    return (Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop)
}

function Save-Config($Obj) {
    Write-EdgeBoxCpuJson $ConfigFile $Obj
}

function Assert-FullPlanTarget($Config, $VM) {
    if ($Config -and $Config.Mode -eq 'full' -and
        ($Config.VMName -ne $VMName -or ($Config.VMId -and [string]$Config.VMId -ne [string]$VM.Id))) {
        throw '選択した EdgeBox が既存の CPU 計画の登録先と一致しません。対象を変更する前に既存の分割を解除してください。'
    }
}

function Save-FullPlan($Plan, $VM, $Config, [bool]$PendingReboot) {
    Assert-FullPlanTarget $Config $VM
    $auto = $null
    if ($VM) {
        $VM = Get-FullPlanVM $VM
        $auto = $Config.VmAutoStart
        if (-not $auto) { $auto = @{ Action = [string]$VM.AutomaticStartAction; Delay = [int]$VM.AutomaticStartDelay } }
    }
    Save-Config ([pscustomobject]@{
        Mode = 'full'; VMName = $VMName; VMId = [string]$VM.Id
        HostLps = $Plan.HostLps; GuestLps = $Plan.GuestLps; Scheduler = $Scheduler
        NoPriorityBoost = $false; VmAutoStart = $auto; ManageVmStart = [bool]$VM
        PendingReboot = $PendingReboot; GroupBound = $false; PendingVM = (-not $VM)
        LastVmStartBootId = $(if ($VM -and [string]$Config.VMId -eq [string]$VM.Id) { $Config.LastVmStartBootId })
        ManualStopBootId = $(if ($VM -and [string]$Config.VMId -eq [string]$VM.Id) { $Config.ManualStopBootId })
        UpdatedAt = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    })
    if ($VM -and [string]$VM.AutomaticStartAction -ne 'Nothing') {
        Set-VM -VM $VM -AutomaticStartAction Nothing -ErrorAction Stop
    }
}

# --- メモリ ---
# PC 全体のメモリを Windows と Edge Box で分ける。Edge Box は固定メモリ (動的メモリは
# 専用機のような装置には向かない: バルーン ドライバー前提で、収集中の挙動が読めない)
$MemHostReserveGB = 8    # Windows 側に最低限残す量 (Windows 11 + アプリ + Hyper-V 自身)
$MemGuestMinGB    = 4    # Edge Box の最低量
$MemGuestRecGB    = 8    # Edge Box の推奨量 (Edge Box の元の構成に相当)

function Get-MemoryInfo([string]$Name) {
    # 戻り値: TotalGB (PC 全体) / VmGB (Edge Box の設定値) / Dynamic (動的メモリか) / Vm
    $totalGB = 0.0
    try { $totalGB = [Math]::Round(([double](Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory) / 1GB, 1) } catch { }
    $vmGB = 0.0; $dyn = $false; $vm = $null
    if (Get-Command Get-VMMemory -ErrorAction SilentlyContinue) {
        $vm = Get-VM -Name $Name -ErrorAction SilentlyContinue
        if ($vm) {
            try {
                $m = Get-VMMemory -VMName $Name -ErrorAction Stop
                $vmGB = [Math]::Round(([double]$m.Startup) / 1GB, 1)
                $dyn  = [bool]$m.DynamicMemoryEnabled
            } catch { }
        }
    }
    return [pscustomobject]@{ TotalGB = $totalGB; VmGB = $vmGB; Dynamic = $dyn; Vm = $vm }
}

function Test-MemoryPlan([double]$TotalGB, [int]$GuestGB, [string]$Name) {
    # PC の実メモリに対して、その割り当てが成り立つかを検査する
    $errors = @(); $warnings = @()
    $hostGB = [Math]::Round($TotalGB - $GuestGB, 1)
    if ($GuestGB -lt $MemGuestMinGB) {
        $errors += "登録 '$Name' には最低 $MemGuestMinGB GB 必要です (指定: $GuestGB GB)"
    }
    if ($TotalGB -gt 0 -and $hostGB -lt $MemHostReserveGB) {
        $errors += ("Windows 側に最低 $MemHostReserveGB GB 残す必要があります " +
                    "(この PC は $TotalGB GB のため、Edge Box は最大 $([int][Math]::Floor($TotalGB - $MemHostReserveGB)) GB まで)")
    }
    if ($GuestGB -lt $MemGuestRecGB) { $warnings += "登録 '$Name' の推奨は $MemGuestRecGB GB 以上です" }
    if ($TotalGB -gt 0 -and $GuestGB -gt ($TotalGB / 2)) {
        $warnings += "Edge Box に PC の半分以上を割り当てています (Windows 側が窮屈になるかもしれません)"
    }
    return [pscustomobject]@{ Errors = $errors; Warnings = $warnings; HostGB = $hostGB }
}

# --- Edge Box に対応する vmwp / vmmem プロセスを探す ---
function Get-VmProcesses([string]$Name) {
    $found = @(Get-VM -ErrorAction Stop | Where-Object { $_.Name -eq $Name })
    if ($found.Count -gt 1) { throw '同じ登録名の EdgeBox が複数あります。' }
    $result = [pscustomobject]@{ Vm = $found[0]; Vmwp = $null; Vmmem = $null }
    if (-not $result.Vm -or $result.Vm.State -ne 'Running') { return $result }
    $vmId = [guid]$result.Vm.Id
    if ($vmId -eq [guid]::Empty) { throw 'EdgeBox の登録 ID を確認できません。' }

    # 同名の別 VM や単独で残った WSL の vmmem を候補にしない。
    $pattern = '(?<![\w-])' + [regex]::Escape($vmId.ToString('D')) + '(?![\w-])'
    $workers = @(Get-CimInstance Win32_Process -Filter "Name='vmwp.exe'" -ErrorAction Stop |
        Where-Object { $_.CommandLine -match $pattern -and $_.ProcessId -gt 4 })
    if ($workers.Count -ne 1) { return $result }
    $worker = $workers[0]
    $children = @(Get-CimInstance Win32_Process -Filter "Name LIKE 'vmmem%'" -ErrorAction Stop |
        Where-Object { $_.Name -match '^vmmem(?:\.exe)?$' -and $_.ParentProcessId -eq $worker.ProcessId -and
            $_.ProcessId -gt 4 -and $_.ProcessId -ne $worker.ProcessId })
    if ($children.Count -eq 1 -and $worker.CreationDate -is [datetime] -and
        $children[0].CreationDate -is [datetime] -and $children[0].CreationDate -ge $worker.CreationDate) {
        $result.Vmwp = $worker
        $result.Vmmem = $children[0]
    }
    return $result
}

# --- CpuGroups.exe を探す ---
function Find-CpuGroupsExe {
    $local = Join-Path $ToolsDir "CpuGroups.exe"
    if (Test-Path -LiteralPath $local) { Assert-EdgeBoxCpuTool $local; return $local }
    $cmd = Get-Command "CpuGroups.exe" -CommandType Application -ErrorAction SilentlyContinue
    if ($cmd) { Assert-EdgeBoxCpuTool $cmd.Source; return $cmd.Source }
    return $null
}

function Invoke-CpuGroups([string]$Exe, [string[]]$CgArgs) {
    $ErrorActionPreference = "Continue"   # 失敗も戻り値で扱う (stderr で停止させない)
    $out = (& $Exe $CgArgs 2>&1 | Out-String).Trim()
    [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); ExitCode = $LASTEXITCODE; Output = $out }
}

function Assert-FullLayout([string]$Exe, [int[]]$HostArr, [int[]]$GuestArr, [string]$Requested, [hashtable]$Evidence) {
    $settings = Get-BcdHvSettings
    $Evidence.BcdScheduler = $settings.SchedulerType
    $Evidence.RootProc = $settings.RootProc
    if ($Requested -notin 'core','classic' -or $settings.SchedulerType -ne $Requested -or $settings.RootProc -ne $HostArr.Count) {
        throw 'BCD のスケジューラまたは Windows 用 CPU 数が計画と異なります。'
    }
    if (-not $Exe) { throw 'Microsoft 署名を確認した CpuGroups.exe が必要です。' }
    $live = Invoke-CpuGroups $Exe @('GetCpuTopology')
    $Evidence.Topology = [string]$live.Output
    if (-not $live.Ok -or -not (Test-GuestCoresExclusive $live.Output $HostArr $GuestArr)) {
        throw 'GetCpuTopology で EdgeBox 用の物理コアの独立性を確認できません。LP 欠落・重複、SMT 共有、RootVpIndex を確認してください。'
    }
}

# --- CpuGroups.exe の取得 (Microsoft Download Center)。戻り値: パス (取れなければ $null) ---
function Get-CpuGroupsExe {
    $exe = Find-CpuGroupsExe
    if ($exe) { return $exe }
    try {
        if (-not (Test-Path $ToolsDir)) { New-Item -ItemType Directory -Path $ToolsDir | Out-Null }
        $dest = Join-Path $ToolsDir "CpuGroups.exe"
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
        $temporary = Join-Path $ToolsDir ('CpuGroups-' + [guid]::NewGuid().ToString('N') + '.exe')
        try {
            Invoke-WebRequest -Uri $CpuGroupsUrl -OutFile $temporary -UseBasicParsing
            Assert-EdgeBoxCpuTool $temporary
            [IO.File]::Move($temporary,$dest)
        } finally {
            if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
        }
        Write-PinLog "CpuGroups.exe を取得: $dest"
        return $dest
    } catch {
        Write-PinLog "CpuGroups.exe の取得に失敗: $($_.Exception.Message)"
        return $null
    }
}

# --- Edge Box がいまどの CPU グループに属しているか (GUID 小文字。無し/不明は "") ---
# 実機の出力: "VmName VmId CpuGroupId / Edge Box CB46099F-... B0EDB0ED-..." のように
# Edge Box 自身の ID (VmId) も GUID で出るため、それを除いた最後の GUID をグループ ID とみなす
function Get-VmGroupId([string]$Exe, [string]$Name, [string]$ExpectedVmId = '', [hashtable]$Evidence = @{}) {
    $r = Invoke-CpuGroups $Exe @("GetVmGroup", "/VmName:$Name")
    $Evidence.VmGroupTable = $r.Output
    if (-not $r.Ok) { return "" }
    try { $vmid = [guid](Get-VM -Name $Name -ErrorAction Stop).Id } catch { return "" }
    if ($ExpectedVmId -and $vmid.ToString() -ne $ExpectedVmId) { return "" }
    $group = Resolve-EdgeBoxVmGroupId $r.Output $vmid
    if ($group -eq $NullGroupId) { return "none" }
    return $group
}

# Microsoft の表形式: CpuGroupId CpuCap LpIndexes (LP はカンマ区切り)。
# https://learn.microsoft.com/windows-server/virtualization/hyper-v/manage/manage-hyper-v-cpugroups
function Get-FullGroupState([string]$Exe, [int[]]$GuestLpsToCheck, [hashtable]$Evidence = @{}) {
    $r = Invoke-CpuGroups $Exe @('GetGroups')
    $Evidence.GroupTable = $r.Output
    if (-not $r.Ok) { throw 'GetGroups で CPU グループ全件を確認できません。' }
    Resolve-EdgeBoxCpuGroup $r.Output $GroupId $GuestLpsToCheck
}

function Assert-FullMembers([string]$Exe, $VM, [bool]$Attached, [hashtable]$Evidence = @{}) {
    $members = Invoke-CpuGroups $Exe @('GetGroupVms', "/GroupId:$GroupId")
    $Evidence.MemberTable = $members.Output
    if (-not $members.Ok -or -not (Test-EdgeBoxGroupMembers $members.Output $GroupId $VM.Id $Attached)) {
        throw 'CPU グループを別の登録先と共有しているか、所属情報が一致しません。EdgeBox の専有を確認できません。'
    }
}

# グループ未所属の VM が同じ LP で動く可能性があるため、認識できる他 VM を毎回再照会する。
function Assert-OnlyEdgeBoxActive($VM, [hashtable]$Evidence) {
    $Evidence.OtherActiveVMs = @(Get-VM -ErrorAction Stop |
        Where-Object { $_.Id -ne $VM.Id -and [string]$_.State -notin 'Off','Saved' } |
        ForEach-Object { [string]$_.Id })
    if ($Evidence.OtherActiveVMs.Count) { throw '別の登録先が稼働中か、状態を取得できません。EdgeBox が CPU を専有しているか確認できません。' }
}

function Get-FullPlanVM($ExpectedVM, [switch]$RequireOff) {
    $found = @(Get-VM -Name $ExpectedVM.Name -ErrorAction Stop)
    if ($found.Count -ne 1 -or $found[0].Name -ne $ExpectedVM.Name -or
        -not $ExpectedVM.Id -or [string]$found[0].Id -ne [string]$ExpectedVM.Id) {
        throw 'CPU 計画の対象が変わりました。EdgeBox の登録名と登録 ID を確認してください。'
    }
    if ($RequireOff -and [string]$found[0].State -ne 'Off') {
        throw 'CPU グループの変更には Edge Box の正常停止が必要です。停止後に再適用してください。'
    }
    return $found[0]
}

function Start-AfterMemoryChange($ExpectedVM) {
    $VM = Get-FullPlanVM $ExpectedVM -RequireOff
    $config = Get-SavedConfig
    if ($config -and $config.Mode -eq 'full' -and $config.VMName -eq $VM.Name) {
        $PrepareOnly = $true
        if ($config.Scheduler) { $Scheduler = $config.Scheduler }
        if (-not (Invoke-FullStage2 $config.HostLps $config.GuestLps $false)) {
            throw 'CPU の完全分離を確認できないため Edge Box の起動を保留しました。'
        }
        $VM = Get-FullPlanVM $VM -RequireOff
    }
    Start-VM -VM $VM -ErrorAction Stop
}

# --- CPU グループを作り直して Edge Box を固定する (何度呼んでも同じ結果になる) ---
# 所属と実際の LP の両方を確認する。変更は停止中だけ、他 VM の使うグループは変更しない。
# 戻り値: @{ Bound = 成立したか; Message = 説明 }
function Invoke-FullBind([string]$Exe, [int[]]$GuestArr, $VmObj, [switch]$VerifyOnly, [hashtable]$Evidence = @{}) {
    if (-not $Exe) { return [pscustomobject]@{ Bound = $false; Message = "CpuGroups.exe がありません" } }
    if (-not $VmObj) {
        $names = @(Get-VM -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
        return [pscustomobject]@{ Bound = $false; Message = ("登録 '$VMName' が見つかりません (ある登録: " + $(if ($names.Count -gt 0) { $names -join ", " } else { "なし" }) + ")") }
    }
    $lpText = ConvertTo-LpRangeText $GuestArr
    $Evidence.VmGroupTable = $null
    $Evidence.GroupTable = $null
    $Evidence.MemberTable = $null
    try {
        if (-not $GuestArr.Count -or @($GuestArr | Where-Object { $_ -lt 0 }).Count -or
            @($GuestArr | Sort-Object -Unique).Count -ne $GuestArr.Count) { throw 'CPU 計画の LP 番号が不正です。計画を作成し直してください。' }
        $expectedLps = (@($GuestArr | Sort-Object) -join ',')
        $VmObj = Get-FullPlanVM $VmObj
        $cur = Get-VmGroupId $Exe $VmObj.Name ([string]$VmObj.Id) $Evidence
        if (-not $cur) { throw 'CPU グループへの所属を確認できません。EdgeBox の登録 ID を確認してください。' }
        $group = Get-FullGroupState $Exe $GuestArr $Evidence
        if ($cur -notin @('none',$GroupId)) { throw "EdgeBox は別の CPU グループに所属しています ($cur)。" }
        if ($group.Exists) {
            Assert-FullMembers $Exe $VmObj ($cur -eq $GroupId) $Evidence
        } elseif ($cur -eq $GroupId) { throw '所属先がグループ一覧にありません。' }
        $affinityMatches = $group.Exists -and (($group.Lps -join ',') -eq $expectedLps)
        if ($cur -eq $GroupId -and $affinityMatches) {
            $null = Get-FullPlanVM $VmObj
            return [pscustomobject]@{ Bound = $true; CpuCap = $group.CpuCap; ObservedLps = $group.Lps; Message = "Edge Box は CPU グループ (CPU $lpText) に固定済み" }
        }
        if ($VerifyOnly -or [string]$VmObj.State -ne 'Off') {
            throw "CPU グループが計画と一致しません (所属=$cur / LpIndexes=$($group.Lps -join ',') / 計画=$expectedLps)。Edge Box を正常停止してから再適用してください。"
        }
        $VmObj = Get-FullPlanVM $VmObj -RequireOff
        if ($group.Exists -and -not $affinityMatches) {
            if ($cur -eq $GroupId) {
                $VmObj = Get-FullPlanVM $VmObj -RequireOff
                $detach = Invoke-CpuGroups $Exe @('SetVmGroup', "/VmName:$($VmObj.Name)", "/GroupId:$NullGroupId")
                if (-not $detach.Ok -or (Get-VmGroupId $Exe $VmObj.Name ([string]$VmObj.Id) $Evidence) -ne 'none') {
                    throw "古い CPU グループの解除を確認できません: $($detach.Output)"
                }
            }
            $VmObj = Get-FullPlanVM $VmObj -RequireOff
            Assert-FullMembers $Exe $VmObj $false $Evidence
            $deleted = Invoke-CpuGroups $Exe @('DeleteGroup', "/GroupId:$GroupId")
            if (-not $deleted.Ok) { throw "古い CPU グループを削除できません: $($deleted.Output)" }
            $group = Get-FullGroupState $Exe $GuestArr $Evidence
            if ($group.Exists) { throw '古い CPU グループが残っています。GetGroups を確認して再適用してください。' }
        }
        if (-not $group.Exists) {
            $Evidence.BeforeCreate = $Evidence.GroupTable
            $VmObj = Get-FullPlanVM $VmObj -RequireOff
            $created = Invoke-CpuGroups $Exe @('CreateGroup', "/GroupId:$GroupId", "/GroupAffinity:$($GuestArr -join ',')")
            if (-not $created.Ok) { throw "CPU グループを作成できません: $($created.Output)" }
            $group = Get-FullGroupState $Exe $GuestArr $Evidence
            if (-not $group.Exists -or ($group.Lps -join ',') -ne $expectedLps) { throw '作成した CPU グループの LP が計画と一致しません。GetGroups の LpIndexes を確認してください。' }
        }
        $VmObj = Get-FullPlanVM $VmObj -RequireOff
        Assert-FullMembers $Exe $VmObj $false $Evidence
        $Evidence.BeforeAttach = $Evidence.MemberTable
        $bound = Invoke-CpuGroups $Exe @('SetVmGroup', "/VmName:$($VmObj.Name)", "/GroupId:$GroupId")
        if (-not $bound.Ok) { throw "CPU グループを割り当てられません: $($bound.Output)" }
        $group = Get-FullGroupState $Exe $GuestArr $Evidence
        if ((Get-VmGroupId $Exe $VmObj.Name ([string]$VmObj.Id) $Evidence) -ne $GroupId -or
            -not $group.Exists -or ($group.Lps -join ',') -ne $expectedLps) {
            throw '割り当て後の CPU グループへの所属または論理 CPU 番号を確認できません。EdgeBox の登録先とグループの一覧を確認してください。'
        }
        Assert-FullMembers $Exe $VmObj $true $Evidence
        $null = Get-FullPlanVM $VmObj -RequireOff
        return [pscustomobject]@{ Bound = $true; CpuCap = $group.CpuCap; ObservedLps = $group.Lps; Message = "CPU グループを作成し、Edge Box を CPU $lpText に固定しました" }
    } catch {
        return [pscustomobject]@{ Bound = $false; Message = $_.Exception.Message }
    }
}

function Write-FullStatus([hashtable]$H) {
    $H.At = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
    $H.VMName = $VMName
    $H.RequestedScheduler = $Scheduler
    $H.GroupId = $GroupId
    if (-not $H.Source) { $H.Source = 'plan' }
    if ($H.Bound -eq $false) { $H.ObservedLps = $null; $H.CpuCap = $null }
    Write-CpuAudit 'full' $H
    Write-EdgeBoxCpuJson $FullStatusFile $H
}

# 起動時とサインイン時のほか、登録から 5 分ごとに未ログオンでも再検査する。
function Register-BootTask {
    $action = New-ScheduledTaskAction -Execute "powershell.exe" `
        -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSCommandPath`" -BootApply -Quiet"
    $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    $boot = New-ScheduledTaskTrigger -AtStartup
    $timer = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Minutes 5)
    $logon = New-ScheduledTaskTrigger -AtLogOn
    Register-ScheduledTask -TaskName $BootTaskName -Trigger @($boot,$logon,$timer) -Action $action -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    $registered = Get-ScheduledTask -TaskName $BootTaskName -TaskPath '\' -ErrorAction Stop
    if (-not (Test-EdgeBoxBootRepeat $registered)) { throw '起動後 5 分ごとの CPU 再検査を登録できません。' }
}
function Unregister-BootTask {
    try { Unregister-ScheduledTask -TaskName $BootTaskName -Confirm:$false -ErrorAction SilentlyContinue } catch { }
    Remove-Item $FullStatusFile -Force -ErrorAction SilentlyContinue
}

# full モードの成立状態 (状態ファイルから)。戻り値: 表示用の 1 行
function Get-FullStatusText {
    $st = $null
    try { if (Test-Path $FullStatusFile) { $st = Get-Content $FullStatusFile -Raw -Encoding UTF8 | ConvertFrom-Json } } catch { }
    if (-not $st) { return "まだ起動タスクが動いていません (再起動後に自動で行います)" }
    if ($st.Bound -and -not (Test-EdgeBoxFullStatus $st (Get-SavedConfig) (Get-EdgeBoxCpuHostBootId))) { return "未確認 — 古い記録または計画不一致。CpuPartition-Boot の結果を確認してください。" }
    if ($st.Bound) { return ("検査時の割り当てを確認 — Windows は CPU {0} に封じ込め (minroot) / Edge Box は CPU {1} に固定 (CPU グループ)  最終確認 {2}" -f $st.HostLps, $st.GuestLps, $st.At) }
    if (-not $st.MinrootOk) { return ("未反映 — {0}  最終確認 {1}" -f $st.Message, $st.At) }
    return ("準分割 (Edge Box の固定が効いていません: {0})  最終確認 {1}" -f $st.Message, $st.At)
}

# full モードの第 2 段階 (再起動後): minroot の反映を確かめ、CPU グループで Edge Box を固定し、
# 状態を記録して、自動起動を任されていれば Edge Box を起動する。起動タスクからも手動 -Apply からも呼ぶ。
# 何度呼んでも同じ結果になる。戻り値: 完全分割が成立したか
function Invoke-FullStage2([int[]]$HostArr, [int[]]$GuestArr, [bool]$Interactive) {
    if ($HostArr.Count -lt 2 -or $GuestArr.Count -lt 1 -or
        (Compare-Object $HostArr @(0..($HostArr.Count-1))) -or
        @($GuestArr | Where-Object { $_ -lt $HostArr.Count }).Count -or
        @($GuestArr | Sort-Object -Unique).Count -ne $GuestArr.Count) {
        throw 'CPU 計画の Windows と Edge Box の論理 CPU 番号を確認してください。'
    }
    $hostText = ConvertTo-LpRangeText $HostArr
    $guestText = ConvertTo-LpRangeText $GuestArr
    $wantRootProc = $HostArr.Count
    $proof = @{
        Source = $(if ($RefreshFull) {'refresh'} elseif ($PrepareOnly) {'prepare'} elseif ($Interactive) {'apply'} else {'boot'})
        MinrootOk = $false; Bound = $false; HostLps = $hostText; GuestLps = $guestText
        HostIndexes = $HostArr; GuestIndexes = $GuestArr
    }
    $allVMs = @(Get-VM -ErrorAction Stop)
    $matchingVMs = @($allVMs | Where-Object { $_.Name -eq $VMName })
    if ($matchingVMs.Count -eq 0 -and $AllowMissingVM) {
        $msg = "登録 '$VMName' は未作成です。計画を保存し、作成後に CPU グループを確認します。"
        Write-FullStatus @{ MinrootOk = $false; Bound = $false; PendingVM = $true; Message = $msg; HostLps = $hostText; GuestLps = $guestText }
        Say $msg 'Yellow'
        return $false
    }
    if ($matchingVMs.Count -ne 1) { throw 'CPU 計画の対象を特定できません。EdgeBox の登録名を確認してください。' }
    $vm2 = $matchingVMs[0]
    $proof.VMId = [string]$vm2.Id
    $proof.VMState = [string]$vm2.State
    $cfg2 = Get-SavedConfig
    if ($vm2.Name -ne $VMName -or -not $vm2.Id -or
        ($cfg2 -and $cfg2.VMId -and $cfg2.VMName -eq $VMName -and [string]$cfg2.VMId -ne [string]$vm2.Id)) {
        throw '登録 ID が CPU 計画と一致しません。対象の EdgeBox を確認してください。'
    }
    if ($cfg2.PendingVM -and -not $RefreshFull) {
        Save-FullPlan ([pscustomobject]@{HostLps=$HostArr;GuestLps=$GuestArr}) $vm2 $cfg2 $false
        $cfg2 = Get-SavedConfig
    }
    $schedNow2 = Get-HvSchedulerType
    $visibleLps = [Environment]::ProcessorCount
    $proof.Scheduler = $schedNow2
    $proof.VisibleLps = $visibleLps
    $proof.BootId = Get-EdgeBoxCpuHostBootId
    try {
        if ($visibleLps -ne $wantRootProc -or $schedNow2 -notin 'core','classic' -or
            ($schedNow2 -ne $Scheduler -and -not ($Scheduler -eq 'core' -and $schedNow2 -eq 'classic'))) {
            throw "実効スケジューラ=$schedNow2 (指定=$Scheduler)、Windows LP 数=$visibleLps (計画=$wantRootProc)。再起動と現在の起動イベントを確認してください。"
        }
        if ([string]$vm2.State -notin 'Running','Off') { throw "Edge Box は状態遷移中です ($($vm2.State))。" }
        Assert-OnlyEdgeBoxActive $vm2 $proof
        # CpuGroups.exe
        $exe2 = Find-CpuGroupsExe
        if (-not $exe2) {
            if ($RefreshFull) { throw '再検査時は CpuGroups.exe をダウンロードしません。' }
            $get = (-not $Interactive) -or $AutoGetTools
            if (-not $get -and $Interactive -and -not $NoConfirm) {
                Write-Host ""
                Write-Host "Edge Box 側の完全固定には Microsoft 製 CpuGroups.exe が必要です (未検出)。" -ForegroundColor Yellow
                $get = ((Read-Host "Microsoft Download Center から取得しますか? (y/N)") -eq "y")
            }
            if ($get) { $exe2 = Get-CpuGroupsExe }
            if ($exe2) { Say "  CpuGroups.exe を取得しました: $exe2" "Green" }
            elseif ($Interactive) { Write-Host "  CpuGroups.exe がありません。手動で入手する場合: $CpuGroupsUrl をブラウザで開き、tools\ に置いてください。" -ForegroundColor Yellow }
        }

        Assert-FullLayout $exe2 $HostArr $GuestArr $Scheduler $proof
        $proof.MinrootOk = $true
    } catch {
        $proof.Message = $_.Exception.Message
        Write-FullStatus $proof
        Write-PinLog "Full: $($proof.Message)"
        Say $proof.Message 'Yellow'
        return $false
    }

    # 同じ起動中の確認では構成を書き換えず、失敗しても修復処理に進めない。
    if ($RefreshFull -and ([string]$vm2.State -ne 'Running' -or [string]$vm2.AutomaticStartAction -ne 'Nothing' -or
        [int](Get-VMProcessor -VM $vm2 -ErrorAction Stop).Count -ne $GuestArr.Count)) {
        $proof.Message = '再検査中に EdgeBox の稼働状態またはプロセッサ数が変わりました。'
        Write-FullStatus $proof
        return $false
    }
    if ($RefreshFull -or ($cfg2.GroupBound -and -not $cfg2.PendingReboot -and $cfg2.ManageVmStart -and -not $PrepareOnly -and
        [string]$cfg2.LastVmStartBootId -eq $proof.BootId -and [string]$vm2.State -eq 'Running' -and
        [string]$vm2.AutomaticStartAction -eq 'Nothing' -and
        [int](Get-VMProcessor -VM $vm2 -ErrorAction Stop).Count -eq $GuestArr.Count)) {
        $existing = Invoke-FullBind $exe2 $GuestArr $vm2 -Evidence $proof -VerifyOnly
        if (-not $RefreshFull) { $proof.Source = 'recheck' }
        $proof.Bound = [bool]$existing.Bound
        $proof.Message = $existing.Message
        $proof.ObservedLps = $existing.ObservedLps
        $proof.CpuCap = $existing.CpuCap
        $proof.VcpuCount = $GuestArr.Count
        Write-FullStatus $proof
        if (-not $existing.Bound) { Write-PinLog "Full: $($existing.Message)" }
        return $proof.Bound
    }
    try { Unregister-ScheduledTask -TaskName $PinTaskName -Confirm:$false -ErrorAction Stop } catch { }
    Stop-WatchTask

    # vCPU 数と Edge Box 用コア数を合わせる (停止中のみ変更可能)
    try {
        $vm2 = Get-FullPlanVM $vm2
        if ($cfg2.ManageVmStart -and [string]$vm2.AutomaticStartAction -ne 'Nothing') {
            throw 'CPU 固定前に EdgeBox が自動起動する設定です。完全分離の計画を再適用してください。'
        }
        $vcpu2 = [int](Get-VMProcessor -VM $vm2 -ErrorAction Stop).Count
        if ($vcpu2 -ne $GuestArr.Count -and [string]$vm2.State -eq 'Off') {
            Set-VMProcessor -VM $vm2 -Count $GuestArr.Count -ErrorAction Stop
            $vcpu2 = [int](Get-VMProcessor -VM $vm2 -ErrorAction Stop).Count
        }
        if ($vcpu2 -ne $GuestArr.Count) {
            throw "EdgeBox のプロセッサ数 ($vcpu2) が計画 ($($GuestArr.Count)) と一致しません。正常停止後に再適用してください。"
        }
        $proof.VcpuCount = $vcpu2
        $bind = Invoke-FullBind $exe2 $GuestArr $vm2 -Evidence $proof
    } catch { $bind = [pscustomobject]@{ Bound = $false; Message = $_.Exception.Message } }
    Write-PinLog "Full: $($bind.Message)"
    if ($bind.Bound) {
        Say "  $($bind.Message)" "Green"
    } else {
        Say "  $($bind.Message)" "Yellow"
        if ($Interactive) {
            Write-Host "  (CPU グループは Windows Server の機能で、クライアント版では動かない環境もあります)" -ForegroundColor Yellow
        }
    }

    if ($cfg2 -and $cfg2.VMName -eq $VMName) {
        $cfg2 | Add-Member -NotePropertyName VMId -NotePropertyValue ([string]$vm2.Id) -Force
        $cfg2 | Add-Member -NotePropertyName PendingVM -NotePropertyValue $false -Force
        $cfg2 | Add-Member -NotePropertyName GroupBound -NotePropertyValue ([bool]$bind.Bound) -Force
        $cfg2 | Add-Member -NotePropertyName PendingReboot -NotePropertyValue $false -Force
        Save-Config $cfg2
    }
    $proof.Bound = [bool]$bind.Bound
    $proof.Message = $bind.Message
    $proof.ObservedLps = $bind.ObservedLps
    $proof.CpuCap = $bind.CpuCap
    Write-FullStatus $proof
    if (-not $bind.Bound) { return $false }

    # 表示ツール側で予約された入出力の設定 (メモリの固定など) があれば、停止中のいまのうちに反映する
    if ($vm2 -and [string]$vm2.State -eq "Off") {
        $s11 = Join-Path (Split-Path $PSScriptRoot -Parent) "windows-host\11-io-passthrough.ps1"
        if (Test-Path $s11) { try { $r11 = & $s11 -VMName $VMName -ApplyPending -Quiet; if ($r11) { Write-PinLog ([string]$r11) } } catch { } }
    }
    if ($PrepareOnly) {
        $proof.Source = 'prepare-final'
        try {
            $vm2 = Get-FullPlanVM $vm2
            Assert-OnlyEdgeBoxActive $vm2 $proof
            Assert-FullLayout $exe2 $HostArr $GuestArr $Scheduler $proof
            $final = Invoke-FullBind $exe2 $GuestArr $vm2 -Evidence $proof -VerifyOnly
            $proof.VcpuCount = [int](Get-VMProcessor -VM $vm2 -ErrorAction Stop).Count
            $proof.ObservedLps = $final.ObservedLps; $proof.CpuCap = $final.CpuCap
            if (-not $final.Bound -or $proof.VcpuCount -ne $GuestArr.Count) { throw "起動準備後の割り当て不一致。$($final.Message)" }
        } catch {
            $proof.Bound = $false; $proof.Message = $_.Exception.Message
        }
        Write-FullStatus $proof
        return $proof.Bound
    }
    if (-not $cfg2.ManageVmStart -or $cfg2.VMName -ne $VMName) { return $true }
    $bootId = $proof.BootId
    if ([string]$cfg2.LastVmStartBootId -eq $bootId -or [string]$cfg2.ManualStopBootId -eq $bootId) { return $true }

    # この Windows 起動中に一度 Running を確認したら、以後の定期確認は手動停止を尊重する。
    $vm2 = Get-FullPlanVM $vm2
    # 2 台目のストレージに FsBP がまだ入っていなければ起動しない。定期確認 (5 分ごと) で
    # インストールを検出したら、その時点で起動する (LastVmStartBootId は記録しない)。
    if ([string]$vm2.State -eq 'Off') {
        $installed = $true
        try {
            Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'windows-host\vm-shutdown.psm1') -ErrorAction Stop
            $installed = Test-EdgeBoxSystemInstalled $vm2
        } catch { $installed = $true }
        if (-not $installed) {
            if ([string]$cfg2.FsbpMissingBootId -ne $bootId) {
                Write-PinLog "Full: FsBP がまだインストールされていません (Edge Box のストレージが空)。インストールされたら定期確認で自動的に起動します"
                $cfg2 | Add-Member -NotePropertyName FsbpMissingBootId -NotePropertyValue $bootId -Force
                Save-Config $cfg2
            }
            return $true
        }
    }
    if ([string]$vm2.State -eq 'Off') {
        try {
            $vm2 = Get-FullPlanVM $vm2 -RequireOff
            Assert-FullLayout $exe2 $HostArr $GuestArr $Scheduler $proof
            $finalBind = Invoke-FullBind $exe2 $GuestArr $vm2 -Evidence $proof -VerifyOnly
            if ($finalBind.Bound -and [int](Get-VMProcessor -VM $vm2 -ErrorAction Stop).Count -ne $GuestArr.Count) {
                throw '起動直前の EdgeBox のプロセッサ数が計画と一致しません。'
            }
        } catch { $finalBind = [pscustomobject]@{ Bound = $false; Message = $_.Exception.Message } }
        if (-not $finalBind.Bound) {
            $cfg2 | Add-Member -NotePropertyName GroupBound -NotePropertyValue $false -Force
            Save-Config $cfg2
            $proof.Source = 'prestart'; $proof.Bound = $false; $proof.Message = $finalBind.Message
            Write-FullStatus $proof
            Write-PinLog "Full: 起動を中止しました: $($finalBind.Message)"
            return $false
        }
        try {
            $vm2 = Get-FullPlanVM $vm2 -RequireOff
            Assert-OnlyEdgeBoxActive $vm2 $proof
            Start-VM -VM $vm2 -ErrorAction Stop
            $vm2 = Get-FullPlanVM $vm2
            if ([string]$vm2.State -ne 'Running') { throw 'Edge Box の Running 状態を確認できません。次回の確認で再試行します。' }
            Assert-OnlyEdgeBoxActive $vm2 $proof
            Assert-FullLayout $exe2 $HostArr $GuestArr $Scheduler $proof
            $after = Invoke-FullBind $exe2 $GuestArr $vm2 -Evidence $proof -VerifyOnly
            $proof.Source = 'running'; $proof.VMState = 'Running'
            $proof.ObservedLps = $after.ObservedLps; $proof.CpuCap = $after.CpuCap
            $proof.VcpuCount = [int](Get-VMProcessor -VM $vm2 -ErrorAction Stop).Count
            $proof.Bound = $after.Bound -and $proof.VcpuCount -eq $GuestArr.Count
            $proof.Message = $after.Message
            if (-not $proof.Bound) {
                $proof.Message = "起動後のグループまたはプロセッサ数が計画と一致しません。稼働中の EdgeBox は停止しません。$($after.Message)"
                $cfg2.GroupBound = $false
                Save-Config $cfg2
            }
            Write-FullStatus $proof
            Write-PinLog "Full: 起動後 $($proof.Message)"
        }
        catch {
            $proof.Source = 'start-error'
            $proof.Bound = $false
            $proof.Message = $_.Exception.Message
            Write-FullStatus $proof
            Write-PinLog "Full: 起動時のエラー $($proof.Message)"
            throw
        }
    }
    if ([string]$vm2.State -eq 'Running') {
        $cfg2 | Add-Member -NotePropertyName LastVmStartBootId -NotePropertyValue $bootId -Force
        Save-Config $cfg2
    }
    return [bool]$proof.Bound
}

# ============================================================ 分割案の決定

# 戻り値: @{ HostLps=[int[]]; GuestLps=[int[]] }
function Resolve-Plan([object]$Topo, [string]$PlanMode) {
    $total = $Topo.Lps
    if ($PlanMode -eq 'full' -and $bcd.RootProc -gt 0) {
        $total = Get-EdgeBoxHypervisorLpCount $Topo.Lps
        if ($total -gt $Topo.Lps -and ($HostCores -gt 0 -or $GuestCores -gt 0)) {
            throw 'Windows の CPU 制限中は物理コア数を推定できません。-HostLps / -GuestLps で論理 CPU 番号を指定してください。'
        }
    }

    if ($HostLps -ne "") {
        $h = ConvertTo-LpArray $HostLps $total
    } elseif ($HostCores -gt 0) {
        if ($Topo.HybridSuspected) {
            throw ("この CPU は P コア/E コア混成の可能性があります (物理 {0} コア / 論理 {1})。`n" -f $Topo.Cores, $total) +
                  "コア数指定では意図しない割り当てになるため、-HostLps / -GuestLps で論理 CPU 番号を明示してください。`n" +
                  "番号の対応はタスクマネージャーのパフォーマンスタブ、または CpuGroups.exe GetCpuTopology で確認できます。"
        }
        $n = $HostCores * $Topo.SmtPerCore
        if ($n -ge $total) { throw "Windows に $HostCores コア (論理 $n) を残すとEdge Box 用が残りません (全論理 $total)" }
        $h = @(0..($n - 1))
    } else {
        throw "分割の指定がありません。-HostCores <残す物理コア数> か -HostLps `"0-7`" の形式で指定してください。"
    }

    if ($GuestLps -ne "") {
        $g = ConvertTo-LpArray $GuestLps $total
    } elseif ($GuestCores -gt 0) {
        if ($Topo.HybridSuspected) { throw "P/E コア混成の可能性があるため -GuestLps で明示してください。" }
        $n = $GuestCores * $Topo.SmtPerCore
        $rest = @(0..($total - 1) | Where-Object { $h -notcontains $_ })
        if ($n -gt $rest.Count) { throw "Edge Box 用に $GuestCores コア (論理 $n) は確保できません (残り論理 $($rest.Count))" }
        $g = @($rest | Select-Object -First $n)
    } else {
        $g = @(0..($total - 1) | Where-Object { $h -notcontains $_ })
    }

    # --- 妥当性 ---
    foreach ($i in $g) {
        if ($h -contains $i) { throw "論理 CPU $i がWindows とEdge Box の両方に指定されています" }
    }
    if ($h.Count -lt 2) { throw "Windows 側は最低 2 論理 CPU 必要です (Edge Box のディスク/ネットワーク処理もWindows 側で動くため 4 以上を推奨)" }
    if ($g.Count -lt 1) { throw "Edge Box 側の論理 CPU がありません" }

    if ($PlanMode -eq "full") {
        if (($h.Count + $g.Count) -ne $total) { throw 'full では未割り当ての LP を残せません。全 LP をどちらかに指定してください。' }
        # minroot はWindows を「先頭から N 個」の論理 CPU に閉じ込める方式のため、
        # full モードのWindows 側は 0 始まりの連番であることが必須
        $expected = @(0..($h.Count - 1))
        $diff = Compare-Object $h $expected
        if ($diff) {
            throw "full モードのWindows 側は 0 から始まる連番 (例: 0-7) である必要があります (minroot の仕様)。`n" +
                  "指定: $(ConvertTo-LpRangeText $h)  → 例えば -HostLps `"0-$($h.Count - 1)`" としてください。"
        }
    }

    if (($h.Count + $g.Count) -lt $total) {
        $rest = @(0..($total - 1) | Where-Object { ($h -notcontains $_) -and ($g -notcontains $_) })
        Say ("注意: 論理 CPU {0} はどちらにも割り当てられず遊びます。" -f (ConvertTo-LpRangeText $rest)) "Yellow"
    }
    if ($h.Count -lt 4) {
        Say "注意: Windows 側が論理 4 未満です。Edge Box のディスク/ネットワーク処理はWindows 側コアで動くため、細くしすぎると Edge Box の I/O も遅くなります。" "Yellow"
    }
    # SMT 境界チェック (同一物理コアの 2 スレッドが両側にまたがると分割が甘くなる)
    if (-not $Topo.HybridSuspected -and $Topo.SmtPerCore -eq 2) {
        foreach ($i in $h) {
            $sib = $i -bxor 1
            if ($g -contains $sib) {
                Say ("注意: 論理 CPU {0} と {1} は同じ物理コアの SMT ペアの可能性が高く、両側にまたがっています (キャッシュ/実行資源を共有するため分割効果が下がります)。" -f $i, $sib) "Yellow"
                break
            }
        }
    }

    return [pscustomobject]@{ HostLps = $h; GuestLps = $g }
}

# ============================================================ runtime モードの実体

function Get-RuntimeMasks([int[]]$HostArr, [int[]]$GuestArr) {
    $all = @($HostArr) + @($GuestArr)
    if ($HostArr.Count -lt 2 -or -not $GuestArr.Count -or
        @($all | Sort-Object -Unique).Count -ne $all.Count -or
        @($all | Where-Object { $_ -lt 0 -or $_ -ge [Environment]::ProcessorCount }).Count) {
        throw 'runtime の論理 CPU 番号が範囲外、重複、または不足しています。'
    }
    return @{ HostMask = Get-LpMask $HostArr; GuestMask = Get-LpMask $GuestArr }
}

function Open-RuntimeProcess($Record, [string]$ExpectedName) {
    $proc = Get-Process -Id $Record.ProcessId -ErrorAction Stop
    try {
        # PID が再利用されても別のプロセスを変更しない。ハンドルを保持し、CIM のマイクロ秒精度で照合する。
        if (-not $proc.Handle -or $proc.Handle -eq [IntPtr]::Zero -or $proc.HasExited -or
            $proc.Id -ne $Record.ProcessId -or $proc.ProcessName -ne $ExpectedName -or
            $Record.CreationDate -isnot [datetime] -or $proc.StartTime -isnot [datetime] -or
            [Math]::Abs($proc.StartTime.ToUniversalTime().Ticks - $Record.CreationDate.ToUniversalTime().Ticks) -ge 10) {
            throw "$ExpectedName の PID と生成時刻を照合できません。"
        }
        return $proc
    } catch { $proc.Dispose(); throw }
}

function Set-RuntimePin([int[]]$HostArr, [int[]]$GuestArr, [bool]$Boost, [string]$ExpectedVmId = '') {
    $mem = $null; $worker = $null
    try {
        $masks = Get-RuntimeMasks $HostArr $GuestArr
        $procs = Get-VmProcesses $VMName
        if (-not $procs.Vm) { return "skip: 登録 '$VMName' がありません" }
        if ($ExpectedVmId -and [string]$procs.Vm.Id -ne $ExpectedVmId) { throw 'EdgeBox の現在の登録 ID が計画と異なります。' }
        if ($procs.Vm.State -ne 'Running') { return "skip: 登録 '$VMName' は $($procs.Vm.State) です" }
        if (-not $procs.Vmwp -or -not $procs.Vmmem) { throw 'EdgeBox の管理プロセスと実行プロセスの親子関係を特定できません。' }
        $worker = Open-RuntimeProcess $procs.Vmwp 'vmwp'
        $mem = Open-RuntimeProcess $procs.Vmmem 'vmmem'
        $changed = @()
        if ([int64]$mem.ProcessorAffinity -ne $masks.GuestMask) {
            $mem.ProcessorAffinity = [IntPtr]$masks.GuestMask
            $changed += 'vmmem'
        }
        if ([int64]$worker.ProcessorAffinity -ne $masks.HostMask) {
            $worker.ProcessorAffinity = [IntPtr]$masks.HostMask
            $changed += 'vmwp'
        }
        if ($Boost -and $mem.PriorityClass -ne 'High') {
            $mem.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::High
            $changed += 'High'
        }
        $mem.Refresh(); $worker.Refresh()
        if ($mem.HasExited -or $worker.HasExited) { throw '設定中に vmwp または vmmem が終了しました。' }
        $actualGuest = [int64]$mem.ProcessorAffinity
        $actualHost = [int64]$worker.ProcessorAffinity
        if ($actualGuest -ne $masks.GuestMask -or $actualHost -ne $masks.HostMask -or ($Boost -and $mem.PriorityClass -ne 'High')) {
            throw "読み戻し不一致: vmmem=$actualGuest vmwp=$actualHost (マスクの十進値) 優先度=$($mem.PriorityClass)"
        }
        $message = "ok: EdgeBox=$($procs.Vm.Id) vmmem(PID $($mem.Id)) CPU $(ConvertTo-LpRangeText $GuestArr) / vmwp(PID $($worker.Id)) CPU $(ConvertTo-LpRangeText $HostArr)"
        if ($changed.Count) { $message += " 変更=$($changed -join ',')" }
        return $message
    } catch {
        return "fail: $($_.Exception.Message)"
    } finally {
        if ($mem) { $mem.Dispose() }
        if ($worker) { $worker.Dispose() }
    }
}

function Write-RuntimeResult([string]$Source, $Plan, [string]$Message, [string[]]$Unpinnable = @()) {
    $result = if ($Message -like 'ok:*') { 'ok' } elseif ($Message -like 'skip:*') { 'skip' } else { 'fail' }
    $sweep = if ($Source -ne 'Watch' -or $result -ne 'ok') { 'not_checked' } elseif ($Unpinnable.Count) { 'partial' } else { 'checked' }
    Write-PinLog "$($Source): $Message"
    Write-CpuAudit 'runtime' @{
        Source = $Source; Result = $result; VMName = $Plan.VMName; VMId = [string]$Plan.VMId
        HostLps = ConvertTo-LpRangeText $Plan.HostLps; GuestLps = ConvertTo-LpRangeText $Plan.GuestLps
        Message = $Message; HostSweep = $sweep; Unpinnable = $Unpinnable
    }
}

# ============================================================ Windows 側の締め出し (runtime モードの常駐)
#   vmwp / vmmem は別に照合する。ここでは変更可能な Windows プロセスを対象にする。

# アプリ単位の割り当て (cpu-apps.json) に登録されたプロセスは、そちらの指定を優先して触らない
function Get-AppExceptionPids {
    $set = @{}
    if (-not (Test-Path $AppsFile)) { return $set }
    try {
        foreach ($a in @(Get-Content $AppsFile -Raw -Encoding UTF8 | ConvertFrom-Json)) {
            if (-not $a.Match) { continue }
            foreach ($p in @(Get-Process -Name ([string]$a.Match) -ErrorAction SilentlyContinue)) { $set[[int]$p.Id] = $p.ProcessName }
        }
    } catch { }
    return $set
}

# 1 回の見回り: Edge Box 用コアに掛かっている Windows 側のプロセスを Windows 用コアへ固定する
# 変更できなかったプロセスは 5 分間再試行を控え、再試行待ちの名前も記録する。
function Invoke-HostContainment([int64]$HostMask, [int64]$GuestMask, [hashtable]$Skip, [hashtable]$Except) {
    $contained = 0; $pinned = 0; $unpin = @{}
    $now = Get-Date
    foreach ($id in @($Skip.Keys)) {
        if (($now - $Skip[$id].At).TotalSeconds -ge 300) { $Skip.Remove($id) }
    }
    foreach ($p in @(Get-Process -ErrorAction Stop)) {
        $id = [int]$p.Id
        if ($id -le 4) { continue }
        $n = [string]$p.ProcessName
        if ($n -like 'vmmem*' -or $n -eq 'vmwp') { continue }
        if ($Except[$id] -eq $n) { continue }
        if ($Skip[$id].Name -eq $n) { $unpin[$n] = $true; continue }
        try {
            $aff = [int64]$p.ProcessorAffinity
            if (-not $aff) { throw 'Affinity unavailable' }
            if (($aff -band $GuestMask) -ne 0) {
                if (-not $p.Handle -or $p.HasExited) { throw 'Process unavailable' }
                $p.Refresh()
                if ($p.ProcessName -ne $n) { throw 'Process changed' }
                $p.ProcessorAffinity = [IntPtr]$HostMask
                $p.Refresh()
                if ([int64]$p.ProcessorAffinity -ne $HostMask) { throw 'Readback mismatch' }
                $pinned++
            }
            $contained++
        } catch {
            $gone = $false
            try { $gone = $p.HasExited } catch { }
            if ($gone) { continue }
            $Skip[$id] = @{ Name = $n; At = $now }
            $unpin[$n] = $true
        } finally { $p.Dispose() }
    }
    return [pscustomobject]@{ Contained = $contained; Pinned = $pinned; Unpinnable = @($unpin.Keys | Sort-Object) }
}

function Get-WatchProcesses {
    $pattern = '\s-File\s+"' + [regex]::Escape($PSCommandPath) + '"\s+-Watch\s+-Quiet\s*$'
    return @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match $pattern -and $_.ProcessId -ne $PID })
}

# 常駐タスクの登録 (SYSTEM 権限・起動時とログオン時に開始・実行時間の制限なし・落ちたら再開)
function Register-WatchTask {
    $action = New-ScheduledTaskAction -Execute "powershell.exe" `
        -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Watch -Quiet"
    $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Seconds 0) `
        -RestartCount 5 -RestartInterval (New-TimeSpan -Minutes 1)
    $boot = New-ScheduledTaskTrigger -AtStartup
    try { $boot.Delay = "PT1M" } catch { }
    $logon = New-ScheduledTaskTrigger -AtLogOn
    Register-ScheduledTask -TaskName $WatchTaskName -Trigger @($boot, $logon) `
        -Action $action -Principal $principal -Settings $settings -Force | Out-Null
}

# 常駐が動いていなければ起動する。戻り値: 起動したか
function Start-WatchTask {
    $t = Get-ScheduledTask -TaskName $WatchTaskName -ErrorAction SilentlyContinue
    if (-not $t) { return $false }
    if ($t.State -eq "Running") { return $false }
    Start-ScheduledTask -TaskName $WatchTaskName -ErrorAction Stop
    return $true
}

function Stop-WatchTask {
    try { Stop-ScheduledTask -TaskName $WatchTaskName -ErrorAction SilentlyContinue } catch { }
    try { Unregister-ScheduledTask -TaskName $WatchTaskName -Confirm:$false -ErrorAction SilentlyContinue } catch { }
    foreach ($w in (Get-WatchProcesses)) {
        $watchProcess = $null
        try {
            $watchProcess = Open-RuntimeProcess $w 'powershell'
            Stop-Process -InputObject $watchProcess -Force -ErrorAction Stop
        } catch { Write-PinLog "Watch: 常駐の終了を確認できません: $($_.Exception.Message)" }
        finally { if ($watchProcess) { $watchProcess.Dispose() } }
    }
    Remove-Item $ContainStatusFile -Force -ErrorAction SilentlyContinue
}

# 常駐の状態 (状態ファイルから)。戻り値: 表示用の 1 行
function Get-ContainStatusText {
    $t = Get-ScheduledTask -TaskName $WatchTaskName -ErrorAction SilentlyContinue
    if (-not $t) { return "未設定 (runtime モードを適用すると常駐 '$WatchTaskName' が登録されます)" }
    $st = $null
    try { if (Test-Path $ContainStatusFile) { $st = Get-Content $ContainStatusFile -Raw -Encoding UTF8 | ConvertFrom-Json } } catch { }
    if (-not $st) { return ("タスクは登録済み (" + $t.State + ") ですが、まだ状態の記録がありません") }
    $age = ((Get-Date) - [datetime]$st.At).TotalSeconds
    $alive = ($age -ge 0 -and $age -lt 30 -and $t.State -eq "Running")
    $unp = @($st.Unpinnable)
    return ("{0} — Windows のプロセス {1} 個を CPU {2} に固定中 (固定不可: {3}) 最終確認 {4} / EdgeBox {5}" -f
        $(if ($alive) { "動作中" } else { "停止中? (最終確認から " + [int]$age + " 秒)" }),
        $st.Contained, $st.HostLps, $(if ($unp.Count -gt 0) { $unp -join ", " } else { "なし" }), $st.At, $(if ($alive) { $st.Vm } else { "未確認" }))
}

# Edge Box 起動を検出して自動で再適用するタスク (SYSTEM 権限)
# 戻り値: 制限があった場合の説明 (無ければ空文字)
function Register-PinTask {
    $action = New-ScheduledTaskAction -Execute "powershell.exe" `
        -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSCommandPath`" -ApplyRuntime -Quiet"
    $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10)

    # 1) Edge Box 起動イベント (最速で反映される)。作れない環境ではスキップ
    $evTrigger = $null
    try {
        $xml = '<QueryList><Query Id="0" Path="Microsoft-Windows-Hyper-V-Worker-Admin">' +
               '<Select Path="Microsoft-Windows-Hyper-V-Worker-Admin">' +
               "*[System[Provider[@Name='Microsoft-Windows-Hyper-V-Worker'] and EventID=18500]]" +
               '</Select></Query></QueryList>'
        $evClass = Get-CimClass -Namespace "Root/Microsoft/Windows/TaskScheduler" `
            -ClassName "MSFT_TaskEventTrigger" -ErrorAction Stop
        $evTrigger = New-CimInstance -CimClass $evClass -ClientOnly `
            -Property @{ Enabled = $true; Subscription = $xml } -ErrorAction Stop
    } catch {
        Write-PinLog "Register-PinTask: イベントトリガー不可 ($($_.Exception.Message))"
    }

    $boot = New-ScheduledTaskTrigger -AtStartup
    try { $boot.Delay = "PT2M" } catch { }

    # 2) ログオン + 2 分ごとの再適用。
    #    繰り返し期間は指定しない (無期限扱い)。[TimeSpan]::MaxValue は
    #    タスク XML の範囲外としてタスクスケジューラに拒否される環境がある
    $logonRep = New-ScheduledTaskTrigger -AtLogOn
    try {
        $logonRep.Repetition = (New-ScheduledTaskTrigger -Once -At (Get-Date) `
            -RepetitionInterval (New-TimeSpan -Minutes 2)).Repetition
    } catch { }
    $logonPlain = New-ScheduledTaskTrigger -AtLogOn

    # 受け付けられる組み合わせは環境によって違うため、
    # 機能の多い順に試し、必ずどれかで登録できるようにする
    $plans = @()
    if ($evTrigger) { $plans += [pscustomobject]@{ T = @($evTrigger, $boot, $logonRep);   N = "" } }
    $plans += [pscustomobject]@{ T = @($boot, $logonRep)
                                 N = "Edge Box 起動イベントのトリガーが使えないため、2 分ごとの再適用で補います" }
    if ($evTrigger) { $plans += [pscustomobject]@{ T = @($evTrigger, $boot, $logonPlain)
                                                   N = "定期実行が使えないため、Edge Box 起動イベントと起動/ログオン時に適用します" } }
    $plans += [pscustomobject]@{ T = @($boot, $logonPlain)
                                 N = "この環境では起動時とログオン時のみの適用になります (Edge Box 起動時の即時反映は不可)" }

    $lastErr = $null
    foreach ($plan in $plans) {
        try {
            Register-ScheduledTask -TaskName $PinTaskName -Trigger $plan.T `
                -Action $action -Principal $principal -Settings $settings -Force | Out-Null
            if ($plan.N) { Write-PinLog "Register-PinTask: $($plan.N)" }
            return $plan.N
        } catch {
            $lastErr = $_
        }
    }
    throw "自動タスク '$PinTaskName' を登録できませんでした: $($lastErr.Exception.Message)"
}

# PowerShell のパターンを対象 VM 名としてコマンドに渡さない。
function Assert-LiteralVMName([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name) -or [Management.Automation.WildcardPattern]::ContainsWildcardCharacters($Name)) {
        throw 'CPU 計画には EdgeBox の登録名を指定してください。'
    }
}

function Assert-RefreshTarget([string]$Expected, [string[]]$Allowed, [string]$Computer, [string[]]$Addresses) {
    if (-not $Expected -or $Computer -ne $Expected -or -not $Allowed.Count -or
        @($Addresses | Where-Object { $_ -in $Allowed }).Count -ne 1) {
        throw '対象の PC 名と有効な IPv4 を一意に照合できません。設定は変更しません。'
    }
}

# 設定済みの専用機だけで、既存の分割を動かしたまま検査とタスク更新を行う。
if ($RefreshFull) {
    if (@($PSBoundParameters.Keys | Where-Object { $_ -notin 'RefreshFull','ExpectedComputerName','AllowedIPv4' }).Count) {
        throw 'RefreshFull には PC 名と IPv4 の候補だけを指定してください。'
    }
    if (-not (Test-Admin)) { throw '管理者の Windows PowerShell で実行してください。' }
    $addresses = @(Get-NetIPAddress -AddressFamily IPv4 -AddressState Preferred -ErrorAction Stop | Select-Object -ExpandProperty IPAddress)
    Assert-RefreshTarget $ExpectedComputerName $AllowedIPv4 ([Environment]::MachineName) $addresses
    $lock = Enter-EdgeBoxCpuPlanLock
    try {
        $current = Get-SavedConfig
        if ($current.Mode -ne 'full' -or -not $current.VMId -or -not $current.ManageVmStart -or
            $current.PendingReboot -or $current.PendingVM -or $current.Scheduler -notin 'core','classic') {
            throw '再起動待ちのない既存 full 計画が必要です。'
        }
        $VMName = [string]$current.VMName
        $Scheduler = [string]$current.Scheduler
        Assert-LiteralVMName $VMName
        $target = Get-FullPlanVM ([pscustomobject]@{Name=$VMName;Id=$current.VMId})
        if ($target.State -ne 'Running' -or $target.AutomaticStartAction -ne 'Nothing' -or -not (Find-CpuGroupsExe)) {
            throw '起動タスクで管理している EdgeBox が稼働中か、署名済みの CpuGroups.exe があるかを確認してください。'
        }
        if (-not (Invoke-FullStage2 $current.HostLps $current.GuestLps $false)) {
            throw '実効割り当てを確認できません。監査ログを確認してください。'
        }
        $latest = Get-Content -LiteralPath $FullStatusFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($latest.AuditError -or -not (Test-EdgeBoxFullStatus $latest $current (Get-EdgeBoxCpuHostBootId))) {
            throw '今回の監査記録を確認できません。'
        }
        Register-BootTask
        Write-CpuAudit 'full' @{Source='task-refresh';Result='registered';VMName=$VMName;VMId=$current.VMId;Interval='PT5M'}
        Write-Host '実効割り当てを確認し、起動後 5 分ごとの再検査を登録しました。'
    } finally { $lock.ReleaseMutex(); $lock.Dispose() }
    exit 0
}
if ($ExpectedComputerName -or $AllowedIPv4) { throw 'PC 名と IPv4 指定は RefreshFull 専用です。' }

# -VMName を明示していない場合は、保存済み計画の 登録名を採用する。
# 既定値 (Edge Box) のまま -Undo すると別 Edge Box を対象にしてしまい、
# 「タスクは消えたが vmmem の固定は外れていない」という中途半端な状態になる。
if (-not $PSBoundParameters.ContainsKey("VMName")) {
    $cfgVm = Get-SavedConfig
    if ($cfgVm -and $cfgVm.VMName) { $VMName = [string]$cfgVm.VMName }
}


Assert-LiteralVMName $VMName

# 起動タスクと手動適用が同じグループ・計画を同時に書き換えないようにする。
$fullMutex = $null
try {
if ($BootApply -or $Apply -or $MemoryGB -gt 0 -or $Undo) {
    $fullMutex = Enter-EdgeBoxCpuPlanLock
}

# ============================================================ -MemoryGB (Edge Box のメモリ)
#
# メモリは Edge Box の停止中にしか変更できない (固定メモリ)。実行中に指定された場合は
# -RestartVM があるときだけ 停止→設定→起動 を行う。停止は正常シャットダウンのみで、
# 強制電源断は行わない (収集中のデータやファイルシステムを壊しうるため)。

if ($MemoryGB -gt 0) {
    if (-not (Test-Admin)) { Write-Error "管理者権限の PowerShell で実行してください。"; exit 1 }
    if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) { Write-Error "EdgeBox の管理機能が使えません。初期設定の手順 03 を確認してください。"; exit 1 }
    $mi = Get-MemoryInfo $VMName
    if (-not $mi.Vm) { Write-Error "登録 '$VMName' がありません。-VMName で対象の 登録名を指定してください。"; exit 1 }

    Write-Host ""
    Write-Host "=== Edge Box のメモリ割り当て ===" -ForegroundColor Cyan
    Write-Host ("  この PC のメモリ : {0} GB" -f $mi.TotalGB)
    Write-Host ("  現在の設定       : {0} GB{1}" -f $mi.VmGB, $(if ($mi.Dynamic) { " (動的)" } else { " (固定)" }))
    $chk = Test-MemoryPlan $mi.TotalGB $MemoryGB $VMName
    Write-Host ("  新しい設定       : {0} GB (固定) → Windows 側に {1} GB" -f $MemoryGB, $chk.HostGB)
    foreach ($w in $chk.Warnings) { Write-Host "  注意: $w" -ForegroundColor Yellow }
    if ($chk.Errors.Count -gt 0) {
        foreach ($e in $chk.Errors) { Write-Host "  不可: $e" -ForegroundColor Red }
        exit 2
    }
    if ($mi.VmGB -eq $MemoryGB -and -not $mi.Dynamic) {
        Write-Host "  既に同じ設定です。変更はありません。" -ForegroundColor Green
        exit 0
    }

    $state = [string]$mi.Vm.State
    if ($state -ne "Off") {
        if (-not $RestartVM) {
            Write-Host ""
            Write-Host "  登録 '$VMName' は $state のため、メモリは停止中にしか変更できません。" -ForegroundColor Yellow
            Write-Host "  今すぐ反映するには (収集が数分止まります): .\cpu-partition.ps1 -MemoryGB $MemoryGB -RestartVM" -ForegroundColor Cyan
            exit 3
        }
        if (-not $NoConfirm) {
            $ans = Read-Host "  Edge Box を 停止 → 設定 → 起動 します (収集が数分止まります)。よろしいですか? (y/N)"
            if ($ans -ne "y") { exit 0 }
        }
        Write-Host "  Edge Box を停止しています (正常シャットダウン)..."
        try {
            Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'windows-host\vm-shutdown.psm1') -ErrorAction Stop
            Wait-EdgeBoxShutdown -VMName $VMName -ExpectedVmId ([string]$mi.Vm.Id) -NextAction '停止を確認したらメモリ割り当てを変更し、Edge Box を起動し直します。'
        } catch {
            Write-PinLog "Memory: 停止失敗 $($_.Exception.Message)"
            Write-Error ("Edge Box を停止できませんでした: $($_.Exception.Message)`n" +
                "Edge Box の管理画面から先にシャットダウンし、停止後にもう一度 -MemoryGB $MemoryGB を実行してください。")
            exit 1
        }
        Write-Host "  停止しました。"
    }

    try {
        $memoryVM = Get-FullPlanVM $mi.Vm -RequireOff
        Set-VMMemory -VM $memoryVM -DynamicMemoryEnabled $false -StartupBytes ([int64]$MemoryGB * 1GB) -ErrorAction Stop
        Write-PinLog "Memory: 登録 '$VMName' を $MemoryGB GB に変更"
        Write-Host "  メモリを $MemoryGB GB に設定しました。" -ForegroundColor Green
    } catch {
        Write-PinLog "Memory: 設定失敗 $($_.Exception.Message)"
        if ($state -ne "Off") { Start-AfterMemoryChange $mi.Vm }
        Write-Error "メモリを設定できませんでした: $($_.Exception.Message)"
        exit 1
    }
    if ($state -ne "Off") {
        Write-Host "  Edge Box を起動しています..."
        try {
            Start-AfterMemoryChange $mi.Vm
            Write-Host "  Edge Box を起動しました。" -ForegroundColor Green
        } catch {
            Write-Error "Edge Box を起動できませんでした: $($_.Exception.Message)"
            exit 1
        }
    }
    exit 0
}

# ============================================================ -BootApply (full モードの起動時処理・内部用)
#   CPU グループは再起動で消えるため、起動のたびに作り直して Edge Box を固定し、そのあと Edge Box を起動する。
#   5 分ごとにも呼ばれ、固定が外れていれば作り直す (何度呼んでも同じ結果)

if ($BootApply) {
    $cfgB = Get-SavedConfig
    if (-not $cfgB -or $cfgB.Mode -ne "full") { if ($PrepareOnly) { exit 1 }; exit 0 }
    if ($PrepareOnly -and ((-not $PSBoundParameters.ContainsKey('VMName')) -or $VMName -ne $cfgB.VMName)) {
        throw 'CPU 計画の対象となる EdgeBox が変更されました。'
    }
    if ($cfgB.VMName) { $VMName = [string]$cfgB.VMName }
    if ($cfgB.Scheduler) { $Scheduler = [string]$cfgB.Scheduler }
    # Hyper-V の管理サービスが上がるまで待つ (最大 3 分)
    for ($i = 0; $i -lt 36; $i++) {
        $svc = Get-Service vmms -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq "Running") { break }
        Start-Sleep -Seconds 5
    }
    Start-Sleep -Seconds 3
    try {
        Assert-LiteralVMName $VMName
        if (-not (Invoke-FullStage2 @([int[]]$cfgB.HostLps) @([int[]]$cfgB.GuestLps) $false)) { exit 1 }
    } catch {
        Write-PinLog "BootApply: エラー $($_.Exception.Message)"
        Write-FullStatus @{ MinrootOk = $false; Bound = $false; Message = ("起動時処理でエラー: " + $_.Exception.Message); HostLps = (ConvertTo-LpRangeText @([int[]]$cfgB.HostLps)); GuestLps = (ConvertTo-LpRangeText @([int[]]$cfgB.GuestLps)) }
        exit 1
    }
    exit 0
}

# ============================================================ -Watch (常駐・内部用)
#   3 秒ごとに見回り: (1) 10 秒に 1 回 vmmem / vmwp の固定を確かめ直す
#                     (2) Edge Box 用コアに掛かっている Windows 側のプロセスを Windows 用コアへ戻す
#   状態は cpu-contain-status.json に書き、現状表示 (引数なしの実行) がそれを表示する

if ($Watch) {
    Write-PinLog "Watch: 常駐を開始 (PID $PID)"
    $skip = @{}; $except = @{}
    $schedulerVerified = $false
    $cfgW = $null; $lastCfgRead = [datetime]::MinValue
    $hostArr = @(); $guestArr = @(); $hostMask = [int64]0; $guestMask = [int64]0
    $vmMsg = ""; $lastVmMsg = ""; $lastVmAt = [datetime]::MinValue
    $acc = 0; $lastAccLog = Get-Date; $lastUnpin = ""; $lastAudit = [datetime]::MinValue
    while ($true) {
        try {
            if (((Get-Date) - $lastCfgRead).TotalSeconds -gt 30) {
                $cfgW = Get-SavedConfig
                if (-not $cfgW -or $cfgW.Mode -ne "runtime" -or $cfgW.HostContain -eq $false) {
                    Write-PinLog "Watch: 締め出しの対象外 (設定なし / full モード / 締め出しオフ) のため終了します"
                    Remove-Item $ContainStatusFile -Force -ErrorAction SilentlyContinue
                    exit 0
                }
                $VMName = [string]$cfgW.VMName
                Assert-LiteralVMName $VMName
                # 実行中のスケジューラは次の Windows 起動まで変わらない。
                if (-not $schedulerVerified) {
                    if ((Get-HvSchedulerType) -ne 'root') { throw 'root スケジューラを確認できません。' }
                    $schedulerVerified = $true
                }
                $hostArr = @([int[]]$cfgW.HostLps); $guestArr = @([int[]]$cfgW.GuestLps)
                $masks = Get-RuntimeMasks $hostArr $guestArr
                $hostMask = $masks.HostMask; $guestMask = $masks.GuestMask
                $except = Get-AppExceptionPids
                $lastCfgRead = Get-Date
                $lastVmAt = [datetime]::MinValue
            }
            if (((Get-Date) - $lastVmAt).TotalSeconds -ge 10) {
                $lastVmAt = Get-Date
                $vmMsg = Set-RuntimePin $hostArr $guestArr (-not [bool]$cfgW.NoPriorityBoost) $cfgW.VMId
            }
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $r = if ($vmMsg -like 'ok:*') {
                Invoke-HostContainment $hostMask $guestMask $skip $except
            } else { [pscustomobject]@{ Contained = 0; Pinned = 0; Unpinnable = @() } }
            $sw.Stop()
            $acc += $r.Pinned
            if ($acc -gt 0 -and ((Get-Date) - $lastAccLog).TotalSeconds -ge 60) {
                Write-PinLog "Watch: この 1 分で $acc 個のプロセスを Windows 用コア (CPU $(ConvertTo-LpRangeText $hostArr)) へ戻しました (固定中 $($r.Contained) 個)"
                $acc = 0; $lastAccLog = Get-Date
            }
            $unpinText = ($r.Unpinnable -join ", ")
            if ($vmMsg -ne $lastVmMsg -or $unpinText -ne $lastUnpin -or ((Get-Date) - $lastAudit).TotalSeconds -ge 300) {
                Write-RuntimeResult 'Watch' $cfgW $vmMsg $r.Unpinnable
                if ($unpinText -and $unpinText -ne $lastUnpin) { Write-PinLog "Watch: 固定できないプロセス: $unpinText" }
                $lastUnpin = $unpinText; $lastVmMsg = $vmMsg; $lastAudit = Get-Date
            }
            Write-EdgeBoxCpuJson $ContainStatusFile ([pscustomobject]@{
                At = (Get-Date -Format "yyyy-MM-dd HH:mm:ss"); Pid = $PID; VMName = $VMName
                HostLps = (ConvertTo-LpRangeText $hostArr); GuestLps = (ConvertTo-LpRangeText $guestArr)
                Contained = $r.Contained; Pinned = $r.Pinned; Unpinnable = $r.Unpinnable
                Vm = $vmMsg; SweepMs = $sw.ElapsedMilliseconds
            })
        } catch {
            $lastCfgRead = [datetime]::MinValue
            $vmMsg = "fail: $($_.Exception.Message)"
            if ($vmMsg -ne $lastVmMsg -or ((Get-Date) - $lastAudit).TotalSeconds -ge 300) {
                Write-PinLog "Watch: $vmMsg"
                Write-CpuAudit 'runtime' @{ Source = 'Watch'; VMName = $VMName; Result = 'fail'; Message = $vmMsg }
                $lastVmMsg = $vmMsg; $lastAudit = Get-Date
            }
        }
        Start-Sleep -Seconds 3
    }
}

# ============================================================ -ApplyRuntime (内部用)

if ($ApplyRuntime) {
    $cfg = Get-SavedConfig
    if (-not $cfg) { Write-PinLog "ApplyRuntime: 設定ファイルなし。何もしません"; exit 0 }
    if ($cfg.Mode -ne "runtime") { exit 0 }   # full モード時はハイパーバイザー側で固定済み
    $VMName = [string]$cfg.VMName; Assert-LiteralVMName $VMName
    if ((Get-HvSchedulerType) -ne 'root') {
        Write-RuntimeResult 'ApplyRuntime' $cfg 'fail: root スケジューラを確認できません。'
        exit 1
    }

    # Edge Box 起動直後は vmmem が出そろうまで少し待つ (最大 60 秒)
    $msg = ""
    for ($try = 1; $try -le 12; $try++) {
        try {
            if ($try -gt 1) {
                $cfg = Get-SavedConfig
                if (-not $cfg -or $cfg.Mode -ne 'runtime' -or $cfg.VMName -ne $VMName) { exit 0 }
            }
            $msg = Set-RuntimePin $cfg.HostLps $cfg.GuestLps (-not [bool]$cfg.NoPriorityBoost) $cfg.VMId
        } catch {
            $msg = "fail: $($_.Exception.Message)"
        }
        if ($msg -like "ok:*" -or $msg -like "skip:*") { break }
        Start-Sleep -Seconds 5
    }
    Write-RuntimeResult "ApplyRuntime" $cfg $msg
    # 締め出しの常駐が止まっていれば起こす (2 分ごとのこのタスクが保険になる)
    if ($cfg.HostContain -ne $false) {
        try { if (Start-WatchTask) { Write-PinLog "ApplyRuntime: 常駐 '$WatchTaskName' を起動し直しました" } } catch { Write-PinLog "ApplyRuntime: 常駐の起動に失敗: $($_.Exception.Message)" }
    }
    if (-not $Quiet) {
        if ($msg -like "ok:*") { Write-Host "CPU コア固定を適用: $msg" -ForegroundColor Green }
        elseif ($msg -like "skip:*") { Write-Host $msg }
        else { Write-Host "CPU コア固定に失敗: $msg" -ForegroundColor Yellow }
    }
    if ($msg -notlike "ok:*" -and $msg -notlike "skip:*") { exit 1 }
    exit 0
}

# ============================================================ -Undo

# ============================================================ -SelfTest (撤退手順の予行)
#
# 「いざというとき -Undo で戻せる」ことを、実際に戻して確かめる。
# 手作業だと途中で中断したときに分割が外れたまま残るため、
# 何があっても最後に必ず再適用する (finally)。
# 収集は止まらない (Edge Box は動いたまま。変わるのはコアの割り当てだけ)。

if ($SelfTest) {
    if (-not (Test-Admin)) { Write-Error "管理者権限の PowerShell で実行してください。"; exit 1 }

    $cfg = Get-SavedConfig
    if (-not $cfg) {
        Write-Error "適用済みの設定がありません。先に -Apply してから予行してください。"
        exit 1
    }
    if ([string]$cfg.Mode -ne "runtime") {
        Write-Error ("予行できるのは runtime モードの設定だけです (現在: $($cfg.Mode))。`n" +
            "full モードの解除は bcdedit を書き換えるため再起動が必要で、無人での予行に向きません。")
        exit 1
    }

    # -Undo は cpu-partition.json を消すため、復元に必要な情報を先に控える
    $tVm    = [string]$cfg.VMName
    $tHost  = ConvertTo-LpRangeText @([int[]]$cfg.HostLps)
    $tGuest = ConvertTo-LpRangeText @([int[]]$cfg.GuestLps)
    $tBoost = [bool]$cfg.NoPriorityBoost
    $guestMask = Get-LpMask @([int[]]$cfg.GuestLps)

    function Get-VmmemAffinity([string]$Name) {
        # 戻り値: vmmem の現在のアフィニティ (Edge Box 停止中など取得できない場合は $null)
        try {
            $pr = Get-VmProcesses $Name
            if (-not $pr.Vmmem) { return $null }
            return [int64](Get-Process -Id $pr.Vmmem.ProcessId -ErrorAction Stop).ProcessorAffinity
        } catch { return $null }
    }
    # 呼び出した子プロセスの出力は、NG が出たときだけ見せる (普段は邪魔なので伏せる)
    $script:lastOut = ""
    $script:lastOutShown = $true
    function Show-LastOutput {
        if ($script:lastOutShown -or -not $script:lastOut) { return }
        Write-Host "      --- 呼び出したコマンドの出力 ---" -ForegroundColor DarkGray
        foreach ($l in ($script:lastOut -split "`r?`n")) {
            if ($l.Trim()) { Write-Host "      | $l" -ForegroundColor DarkGray }
        }
        $script:lastOutShown = $true
    }

    function Invoke-Self([string[]]$ScriptArgs) {
        # 実際に運用者が打つのと同じ形で呼び出す (別プロセス・終了コードで判定)
        #
        # 引数名に $Args は使えない。PowerShell の自動変数と衝突し、
        # 渡したはずの引数が空になって「素の状態表示」が走ってしまう
        # (この予行自体が最初それで誤判定した)。
        $q = '"' + $PSCommandPath + '"'
        $all = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $q) + $ScriptArgs
        $tmp = Join-Path $env:TEMP ("cpu-selftest-" + [Guid]::NewGuid().ToString("N") + ".txt")
        try {
            $p = Start-Process -FilePath "powershell.exe" -ArgumentList $all -Wait -PassThru `
                -NoNewWindow -RedirectStandardOutput $tmp
            $script:lastOut = ""
            if (Test-Path $tmp) {
                try { $script:lastOut = [string](Get-Content $tmp -Raw -Encoding UTF8) } catch { }
            }
            $script:lastOutShown = $false
            return $p.ExitCode
        } finally {
            Remove-Item $tmp -Force -ErrorAction SilentlyContinue
        }
    }

    $results = @()
    function Add-Check([string]$Name, [bool]$Ok, [string]$Detail) {
        $script:results += [pscustomobject]@{ Name = $Name; Ok = $Ok; Detail = $Detail }
        $mark = if ($Ok) { "OK  " } else { "NG  " }
        $col  = if ($Ok) { "Green" } else { "Red" }
        Write-Host ("  {0}{1}{2}" -f $mark, $Name, $(if ($Detail) { " — $Detail" } else { "" })) -ForegroundColor $col
        if (-not $Ok) { Show-LastOutput }
    }

    Write-Host ""
    Write-Host "=== 撤退手順の予行 (-Undo → 再適用) ===" -ForegroundColor Cyan
    Write-Host "  対象  : $tVm"
    Write-Host "  戻す計画 : Windows = CPU $tHost / Edge Box = CPU $tGuest"
    Write-Host "  収集は止まりません (Edge Box は動いたまま)。最後に必ず元の割り当てへ戻します。"
    Write-Host ""

    $affBefore = Get-VmmemAffinity $tVm
    if ($affBefore -eq $null) {
        Write-Host "  注意: vmmem が見つからないため (Edge Box 停止中?)、コア固定の確認は省略します。" -ForegroundColor Yellow
    }

    try {
        # --- 1) 解除 ---
        Write-Host "[1/3] 解除 (-Undo)" -ForegroundColor Cyan
        $rc = Invoke-Self @("-Undo", "-VMName", $tVm, "-NoConfirm")
        Add-Check "-Undo が正常終了する" ($rc -eq 0) "終了コード $rc"
        Add-Check "自動タスクが削除される" `
            (-not (Get-ScheduledTask -TaskName $PinTaskName -ErrorAction SilentlyContinue)) $PinTaskName
        Add-Check "設定ファイルが削除される" (-not (Test-Path $ConfigFile)) "cpu-partition.json"
        if ($affBefore -ne $null) {
            $affUndo = Get-VmmemAffinity $tVm
            Add-Check "vmmem のコア固定が解除される" `
                ($affUndo -ne $null -and $affUndo -ne $guestMask) "全コアで実行可能な状態に戻る"
        }
    } finally {
        # --- 2) 再適用 (途中で失敗しても必ず通す) ---
        Write-Host ""
        Write-Host "[2/3] 再適用 (元の割り当てへ復帰)" -ForegroundColor Cyan
        $applyArgs = @("-Apply", "-Mode", "runtime", "-VMName", $tVm,
                       "-HostLps", $tHost, "-GuestLps", $tGuest, "-NoConfirm", "-Quiet")
        if ($tBoost) { $applyArgs += "-NoPriorityBoost" }
        $rc2 = Invoke-Self $applyArgs
        Add-Check "再適用が正常終了する" ($rc2 -eq 0) "終了コード $rc2"
        Add-Check "自動タスクが再登録される" `
            ([bool](Get-ScheduledTask -TaskName $PinTaskName -ErrorAction SilentlyContinue)) $PinTaskName
        Add-Check "設定ファイルが復元される" (Test-Path $ConfigFile) "cpu-partition.json"
        if ($affBefore -ne $null) {
            $affAfter = Get-VmmemAffinity $tVm
            Add-Check "vmmem が元のコアへ固定し直される" ($affAfter -eq $guestMask) "CPU $tGuest"
        }
    }

    # --- 3) 自動タスクが本当に固定し直せるか ---
    #
    # ここがいちばん静かに失敗する。分割が外れても Windows も Edge Box も普通に動くため
    # 誰も気付かない。再起動せずに、タスクの「中身」だけを試す
    # (再起動が確かめるのは引き金の方で、それは別途 1-5 で行う)。
    if ($affBefore -ne $null) {
        Write-Host ""
        Write-Host "[3/3] 自動タスクによる復元 (再起動せずに動作だけ確認)" -ForegroundColor Cyan
        try {
            $wideMask = Get-LpMask @(0..([Math]::Min([Environment]::ProcessorCount, 63) - 1))
            $pr = Get-VmProcesses $tVm
            $pp = Get-Process -Id $pr.Vmmem.ProcessId -ErrorAction Stop
            $pp.ProcessorAffinity = [IntPtr]$wideMask
            Add-Check "固定を一旦外す" ((Get-VmmemAffinity $tVm) -ne $guestMask) "わざと分割が外れた状態を作る"

            Start-ScheduledTask -TaskName $PinTaskName -ErrorAction Stop
            $restored = $false
            for ($i = 0; $i -lt 45; $i++) {
                Start-Sleep -Seconds 2
                if ((Get-VmmemAffinity $tVm) -eq $guestMask) { $restored = $true; break }
            }
            Add-Check "自動タスクが固定し直す" $restored `
                $(if ($restored) { "CPU $tGuest に復帰 (約 $($i * 2) 秒)" } else { "90 秒待っても復帰しませんでした" })
        } catch {
            Add-Check "自動タスクによる復元" $false $_.Exception.Message
        } finally {
            # 何があっても計画どおりの状態で終える
            $msg = Set-RuntimePin @([int[]]$cfg.HostLps) @([int[]]$cfg.GuestLps) (-not $tBoost)
            if ($msg -notlike "ok:*") { Write-Host "  最終確認: $msg" -ForegroundColor Yellow }
        }
    }

    $ng = @($results | Where-Object { -not $_.Ok })
    Write-Host ""
    Write-PinLog "SelfTest: $($results.Count) 項目中 $($ng.Count) 件 NG"
    if ($ng.Count -eq 0) {
        Write-Host "予行 合格 ($($results.Count)/$($results.Count))。いつでも安全に撤退できます。" -ForegroundColor Green
        Write-Host "  実運用での撤退: .\cpu-partition.ps1 -Undo -VMName $tVm" -ForegroundColor Cyan
        exit 0
    } else {
        Write-Host "予行 不合格 ($($ng.Count) 件)。撤退手順が確実でないため、本番運用に進まないでください。" -ForegroundColor Red
        foreach ($x in $ng) { Write-Host "  - $($x.Name)" -ForegroundColor Red }
        Write-Host "  現在の状態: .\cpu-partition.ps1 -Verify -VMName $tVm  で確認してください。" -ForegroundColor Yellow
        exit 1
    }
}

if ($Undo) {
    if (-not (Test-Admin)) { Write-Error "管理者権限の PowerShell で実行してください。"; exit 1 }

    Write-Host "CPU コア分割の設定を全て解除します。" -ForegroundColor Cyan
    if (-not $NoConfirm) {
        $ans = Read-Host "よろしいですか? (y/N)"
        if ($ans -ne "y") { exit 0 }
    }

    $cfgU = Get-SavedConfig
    if ($cfgU -and ($cfgU.VMName -ne $VMName -or ($cfgU.VMId -and
        [string](Get-VM -Name $VMName -ErrorAction Stop).Id -ne [string]$cfgU.VMId))) {
        throw '解除する EdgeBox の登録情報が保存された CPU 計画と一致しません。'
    }
    if ($cfgU) {
        Write-CpuAudit $cfgU.Mode @{Source='undo';Result='requested';VMName=$VMName;VMId=$cfgU.VMId;HostIndexes=$cfgU.HostLps;GuestIndexes=$cfgU.GuestLps}
    }

    # 0) 締め出しの常駐を止める (先に止めないと固定し直されてしまう)。固定していたプロセスを全コアへ戻す
    $hadWatch = [bool](Get-ScheduledTask -TaskName $WatchTaskName -ErrorAction SilentlyContinue)
    Stop-WatchTask
    if ($hadWatch) { Write-Host "  常駐 '$WatchTaskName' を停止・削除しました" -ForegroundColor Green }
    if (Get-ScheduledTask -TaskName $BootTaskName -ErrorAction SilentlyContinue) {
        Unregister-BootTask
        Write-Host "  起動タスク '$BootTaskName' を削除しました" -ForegroundColor Green
    }
    # full モードで Edge Box の自動起動を起動タスクに任せていた場合は、元の自動起動設定に戻す
    if ($cfgU -and $cfgU.VmAutoStart -and $cfgU.VmAutoStart.Action) {
        try {
            $vmA = Get-VM -Name $VMName -ErrorAction Stop
            Set-VM -Name $VMName -AutomaticStartAction ([string]$cfgU.VmAutoStart.Action) -AutomaticStartDelay ([int]$cfgU.VmAutoStart.Delay)
            Write-Host "  Edge Box の自動起動設定を元に戻しました ($($cfgU.VmAutoStart.Action))" -ForegroundColor Green
        } catch { }
    }
    try {
        if ($cfgU -and $cfgU.HostLps) {
            $topoU = Get-CpuTopology
            $allMaskU = Get-LpMask @(0..([Math]::Min($topoU.Lps, 63) - 1))
            $hostMaskU = Get-LpMask @([int[]]$cfgU.HostLps)
            $released = 0
            foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
                if ($p.Id -le 4 -or $p.ProcessName -like 'vmmem*') { continue }
                try { if ([int64]$p.ProcessorAffinity -eq $hostMaskU) { $p.ProcessorAffinity = [IntPtr]$allMaskU; $released++ } } catch { }
            }
            if ($released -gt 0) { Write-Host "  Windows 側のプロセス $released 個のコア固定を解除しました" -ForegroundColor Green }
        }
    } catch { }

    # 1) 自動タスク
    try {
        Unregister-ScheduledTask -TaskName $PinTaskName -Confirm:$false -ErrorAction Stop
        Write-Host "  自動タスク '$PinTaskName' を削除しました" -ForegroundColor Green
    } catch { Write-Host "  自動タスク: 登録なし" }

    # 2) vmmem / vmwp のコア固定と優先度を戻す (Edge Box 実行中のみ意味がある)
    try {
        $topo = Get-CpuTopology
        $allMask = Get-LpMask @(0..([Math]::Min($topo.Lps, 63) - 1))
        $procs = Get-VmProcesses $VMName
        if ($procs.Vmmem) {
            $p = Get-Process -Id $procs.Vmmem.ProcessId -ErrorAction Stop
            $p.ProcessorAffinity = [IntPtr]$allMask
            try { $p.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::Normal } catch { }
            Write-Host "  vmmem のコア固定を解除しました" -ForegroundColor Green
        }
        if ($procs.Vmwp) {
            $w = Get-Process -Id $procs.Vmwp.ProcessId -ErrorAction Stop
            $w.ProcessorAffinity = [IntPtr]$allMask
            Write-Host "  vmwp のコア固定を解除しました" -ForegroundColor Green
        }
    } catch { Write-Host "  プロセスのコア固定: 対象なし ($($_.Exception.Message))" }

    # 3) CPU グループ
    $exe = Find-CpuGroupsExe
    if ($exe -and $cfgU.Mode -eq 'full' -and $cfgU.VMId) {
        $owned = Get-VmGroupId $exe $VMName $cfgU.VMId
        if ($owned -eq $GroupId) {
            $undoVM = Get-VM -Name $VMName -ErrorAction Stop
            Assert-FullMembers $exe $undoVM $true
            $r1 = Invoke-CpuGroups $exe @("SetVmGroup", "/VmName:$VMName", "/GroupId:$NullGroupId")
            if ($r1.Ok -and (Get-VmGroupId $exe $VMName $cfgU.VMId) -eq 'none') {
                Assert-FullMembers $exe $undoVM $false
                $r2 = Invoke-CpuGroups $exe @("DeleteGroup", "/GroupId:$GroupId")
                if (-not $r2.Ok) { Write-Warning '空グループを削除できません。GetGroups を確認してください。' }
            } else { Write-Warning 'CPU グループの解除を確認できません。再起動後に再確認してください。' }
        }
    }

    # 4) 予約率は変更しない。既存の管理者設定を保存する。
    # 5) bcdedit (minroot・スケジューラ) を既定へ
    $bcdTouched = $false
    foreach ($name in @("hypervisorrootproc", "hypervisorschedulertype")) {
        if (Invoke-BcdDeleteValue $name) {
            Write-Host "  bcdedit: $name を削除しました (既定に戻ります)" -ForegroundColor Green
            $bcdTouched = $true
        }
    }

    # 6) 設定ファイル
    if (Test-Path $ConfigFile) { Remove-Item $ConfigFile -Force }
    Write-PinLog "Undo: 計画を解除。再起動後に実効設定を確認してください。"
    if ($cfgU) {
        Write-CpuAudit $cfgU.Mode @{Source='undo';Result='plan-removed';VMName=$VMName;VMId=$cfgU.VMId;BcdTouched=$bcdTouched}
    }

    Write-Host ""
    if ($bcdTouched) {
        Write-Host "解除しました。起動設定を元に戻すため、PC を再起動してください。" -ForegroundColor Yellow
    } else {
        Write-Host "解除しました。" -ForegroundColor Green
    }
    exit 0
}

# ============================================================ -Verify (読み取り専用)

# 起動・修復・タスク登録・監査書き込みを行う Invoke-FullStage2 は通らない。
# 検査時点の実効配置を、使用率や保存済みの Bound と独立に照合する。
function Get-LiveFullPlacement($Plan, [int]$VisibleLps = [Environment]::ProcessorCount) {
    if ($Plan.Mode -ne 'full' -or $Plan.PendingVM -or $Plan.PendingReboot -or
        $Plan.VMName -ne $VMName -or -not $Plan.VMId -or [guid]$Plan.VMId -eq [guid]::Empty) {
        throw 'EdgeBox の登録名と ID が一致し、再起動待ちのない full 計画が必要です。'
    }
    Assert-LiteralVMName $VMName
    $h = [int[]]$Plan.HostLps
    $g = [int[]]$Plan.GuestLps
    if ($h.Count -lt 2 -or -not $g.Count -or (Compare-Object $h @(0..($h.Count-1))) -or
        (Compare-Object $g @($h.Count..($h.Count + $g.Count - 1)))) {
        throw '計画の Windows と EdgeBox の論理 CPU 番号が不正です。'
    }
    $actual = Get-HvSchedulerType
    if ($VisibleLps -ne $h.Count -or $actual -notin 'core','classic' -or
        ($actual -ne $Plan.Scheduler -and -not ($Plan.Scheduler -eq 'core' -and $actual -eq 'classic'))) {
        throw "Windows 可視 LP 数=$VisibleLps (計画=$($h.Count))、実効スケジューラ=$actual (指定=$($Plan.Scheduler))。"
    }
    $vm = Get-FullPlanVM ([pscustomobject]@{Name=$VMName; Id=$Plan.VMId})
    if ([string]$vm.State -ne 'Running') { throw "EdgeBox は実行中ではありません ($($vm.State))。" }
    $proof = @{}
    Assert-OnlyEdgeBoxActive $vm $proof
    $exe = Join-Path $ToolsDir 'CpuGroups.exe'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw '運用フォルダーに tools\CpuGroups.exe がありません。' }
    Assert-EdgeBoxCpuTool $exe
    Assert-FullLayout $exe $h $g $Plan.Scheduler $proof
    $binding = Invoke-FullBind $exe $g $vm -VerifyOnly -Evidence $proof
    if (-not $binding.Bound) { throw $binding.Message }
    $vm = Get-FullPlanVM $vm
    Assert-OnlyEdgeBoxActive $vm $proof
    $count = [int](Get-VMProcessor -VM $vm -ErrorAction Stop).Count
    if ([string]$vm.State -ne 'Running' -or $count -ne $g.Count) {
        throw "EdgeBox の状態=$($vm.State)、プロセッサ数=$count (計画=$($g.Count)) を確認してください。"
    }
    return [pscustomobject]@{Scheduler=$actual; VisibleLps=$VisibleLps; Lps=$binding.ObservedLps; VcpuCount=$count}
}

function Show-CpuVerificationTask([string]$Name) {
    try {
        $task = Get-ScheduledTask -TaskName $Name -TaskPath '\' -ErrorAction Stop
        if (-not $task -or -not $task.Settings.Enabled) { throw '未登録または無効' }
        $info = Get-ScheduledTaskInfo -TaskName $Name -TaskPath '\' -ErrorAction Stop
        Write-Host "  自動タスク $Name / 状態 $($task.State) / 前回実行 $($info.LastRunTime) / 結果コード $($info.LastTaskResult)"
        if ($Name -eq $BootTaskName -and -not (Test-EdgeBoxBootRepeat $task)) {
            Write-Host '  起動時と 5 分ごとの再検査を確認できません。' -ForegroundColor Yellow
        }
    } catch {
        Write-Host "  自動タスク $Name を確認できません ($($_.Exception.Message))。" -ForegroundColor Yellow
    }
}

function Show-RuntimeAffinity($Plan) {
    try {
        $pair = Get-VmProcesses $Plan.VMName
        if (-not $Plan.VMId -or [string]$pair.Vm.Id -ne $Plan.VMId -or -not $pair.Vmwp -or -not $pair.Vmmem) {
            throw 'EdgeBox の登録 ID と対象プロセスの親子関係を確認できません。'
        }
        foreach ($name in 'vmwp','vmmem') {
            $process = Open-RuntimeProcess $pair.$name $name
            try {
                $mask = [int64]$process.ProcessorAffinity
                $lps = @(0..63 | Where-Object { ($mask -band ([int64]1 -shl $_)) -ne 0 })
                Write-Host "  $name のプロセス割り当て　CPU $(ConvertTo-LpRangeText $lps)"
            } finally { $process.Dispose() }
        }
    } catch { Write-Host "  プロセス割り当ては未確認です。$($_.Exception.Message)" -ForegroundColor Yellow }
}

function Show-CpuMeasurement($Measurement, [int[]]$Hosts, [int[]]$Guests) {
    $stat = $Measurement.Stat
    $complete = [bool]$Measurement.Complete
    $numbers = @(@($stat.Keys) + $Hosts + $Guests | Sort-Object -Unique)
    Write-Host ''
    Write-Host '負荷の推定 (%)　内部処理の時間を Windows と EdgeBox の実行時間から分けて表示します。'
    Write-Host ('  {0,4} {1,-10} {2,10} {3,10} {4,10} {5,8} {6,8} {7,8}' -f 'CPU','計画','EdgeBox','Windows','内部処理','時差内','不明','合計')
    foreach ($lp in $numbers) {
        $side = if ($Guests -contains $lp) { 'EdgeBox' } elseif ($Hosts -contains $lp) { 'Windows' } else { '-' }
        $r = $stat[$lp]
        if (-not $r) {
            Write-Host ('  {0,4} {1,-12}  取得不可' -f $lp,$side)
            $complete = $false
            continue
        }
        if ($r.Unknown -gt 0) { $complete = $false }
        Write-Host ('  {0,4} {1,-10} {2,10:N2} {3,10:N2} {4,10:N2} {5,8:N2} {6,8:N2} {7,8:N2}' -f $lp,$side,$r.Vm,$r.Win,$r.Hv,$r.Skew,$r.Unknown,$r.Total)
    }
    if (-not $complete -or -not $numbers.Count -or -not $Hosts.Count -or -not $Guests.Count) {
        Write-Host "  帰属または計画を確認できないため区画別の推定は保留します。$($Measurement.Reason)" -ForegroundColor Yellow
        return $false
    }
    $vmOnHost = 0.0; $winOnGuest = 0.0; $hvHost = 0.0; $hvGuest = 0.0
    foreach ($lp in $Hosts) { $vmOnHost += $stat[$lp].Vm; $hvHost += $stat[$lp].Hv }
    foreach ($lp in $Guests) { $winOnGuest += $stat[$lp].Win; $hvGuest += $stat[$lp].Hv }
    Write-Host ('  Windows 用 CPU の平均　EdgeBox {0:N2}% / 内部処理 {1:N2}%' -f ($vmOnHost/$Hosts.Count),($hvHost/$Hosts.Count))
    Write-Host ('  EdgeBox 用 CPU の平均　Windows {0:N2}% / 内部処理 {1:N2}%' -f ($winOnGuest/$Guests.Count),($hvGuest/$Guests.Count))
    Write-Host '  「時差内」は読み取り時刻のずれで説明できる差です。使用率から物理コアの専有は判定できません。'
    return $true
}

function Invoke-CpuVerification {
    $plan = Get-SavedConfig
    $h = @(); $g = @()
    Write-Host "=== CPU コア分割の確認 (読み取り専用 / $Seconds 秒) ===" -ForegroundColor Cyan
    if ($plan) {
        if ($plan.VMName -ne $VMName) { throw '選択した EdgeBox の登録名が保存した計画と異なります。' }
        $h = [int[]]$plan.HostLps; $g = [int[]]$plan.GuestLps
        Write-Host "  計画 ($($plan.Mode))　Windows = CPU $(ConvertTo-LpRangeText $h) / EdgeBox = CPU $(ConvertTo-LpRangeText $g)"
        if ($plan.Mode -eq 'full') { Show-CpuVerificationTask $BootTaskName }
        elseif ($plan.Mode -eq 'runtime') {
            Show-CpuVerificationTask $PinTaskName
            Show-RuntimeAffinity $plan
        }
    } else {
        Write-Host "  分割計画がありません ($ConfigFile)。" -ForegroundColor Yellow
    }
    $sampleOk = $false
    try {
        $classes = Get-EdgeBoxCounterClasses
        $a = Get-EdgeBoxCpuSample $classes $VMName
        Start-Sleep -Seconds $Seconds
        $b = Get-EdgeBoxCpuSample $classes $VMName
        $m = Measure-EdgeBoxCpuSample $a $b $h $g
        $sampleOk = Show-CpuMeasurement $m $h $g
        if ($sampleOk -and $plan.Mode -eq 'full' -and -not $m.RootExclusive) {
            Write-Host '  Windows が使用している CPU の番号が計画と一致しません。' -ForegroundColor Yellow
            $sampleOk = $false
        }
    } catch {
        Write-Host "  負荷を採取できません。$($_.Exception.Message)" -ForegroundColor Yellow
    }
    if ($plan.Mode -ne 'full') {
        Write-Host '  実効配置の検査は full 専用です。runtime のプロセス固定では物理コアの専有を確認できません。'
        return ($sampleOk -and $plan.Mode -eq 'runtime')
    }
    try {
        $live = Get-LiveFullPlacement $plan
        $current = Get-SavedConfig
        if ($current.Mode -ne 'full' -or $current.VMId -ne $plan.VMId -or $current.VMName -ne $plan.VMName -or
            $current.Scheduler -ne $plan.Scheduler -or $current.PendingVM -or $current.PendingReboot -or
            ($current.HostLps -join ',') -ne ($h -join ',') -or ($current.GuestLps -join ',') -ne ($g -join ',')) {
            throw '検査中に CPU 計画が変わりました。'
        }
        Write-Host ''
        Write-Host "  実効配置 (検査時点)　スケジューラ $($live.Scheduler) / Windows 可視 $($live.VisibleLps) LP / EdgeBox プロセッサ数 $($live.VcpuCount)"
        Write-Host "  Windows の割り当ては CPU $(ConvertTo-LpRangeText $h)、EdgeBox 専用グループは CPU $(ConvertTo-LpRangeText $live.Lps)。"
        if ($sampleOk) {
            Write-Host '  実効配置は計画と一致しました。' -ForegroundColor Green
        } else {
            Write-Host '  配置表は計画と一致しましたが、実行カウンターとの照合は未確認です。' -ForegroundColor Yellow
        }
        return $sampleOk
    } catch {
        Write-Host "  実効配置は未確認です。$($_.Exception.Message)" -ForegroundColor Yellow
        return $false
    }
}

if ($Verify) {
    if (Invoke-CpuVerification) { exit 0 }
    exit 1
}

# ============================================================ 現状表示 / プレビュー / -Apply

$topo = Get-CpuTopology
$isAdmin = Test-Admin

# --- 現状の収集 ---
$schedNow = Get-HvSchedulerType
$bcd = $null
if ($isAdmin) { try { $bcd = Get-BcdHvSettings } catch { } }
$cfg = Get-SavedConfig
$vm = $null
if (Get-Command Get-VM -ErrorAction SilentlyContinue) {
    $vm = Get-VM -Name $VMName -ErrorAction SilentlyContinue
}
$exe = Find-CpuGroupsExe

if (-not $Apply) {
    # ---------- 現状表示 (+ 指定があれば分割案プレビュー) ----------
    Write-Host ""
    Write-Host "=== CPU コア分割の現状 ===" -ForegroundColor Cyan
    Write-Host "  CPU               : $($topo.Name)"
    Write-Host ("  物理コア / 論理CPU : {0} / {1} (SMT x{2}{3})" -f $topo.Cores, $topo.Lps, $topo.SmtPerCore,
        $(if ($topo.HybridSuspected) { "・P/E混成の可能性" } else { "" }))
    Write-Host "  スケジューラ       : $schedNow $(if ($schedNow -eq 'root') { '(クライアント既定。Edge Box はWindows のスレッドとして実行)' })"
    if ($bcd) {
        Write-Host "  bcdedit 設定      : hypervisorschedulertype=$(if ($bcd.SchedulerType) { $bcd.SchedulerType } else { '(既定)' })  hypervisorrootproc=$(if ($bcd.RootProc) { $bcd.RootProc } else { '(既定)' })"
    } else {
        Write-Host "  bcdedit 設定      : (管理者権限がないため未取得)"
    }
    Write-Host "  Windows から見えるCPU: $([Environment]::ProcessorCount) 論理 $(if ([Environment]::ProcessorCount -lt $topo.Lps) { '← minroot が有効 (Windows封じ込め中)' })"
    if ($vm) {
        Write-Host ("  登録 '{0}'      : {1} / プロセッサ {2} / 予約 {3}%" -f $VMName, $vm.State,
            (Get-VMProcessor -VMName $VMName).Count, (Get-VMProcessor -VMName $VMName).Reserve)
        try {
            $mi0 = Get-MemoryInfo $VMName
            Write-Host ("  メモリ            : Edge Box {0} GB{1} / この PC {2} GB (Windows 側 {3} GB)" -f $mi0.VmGB,
                $(if ($mi0.Dynamic) { " (動的)" } else { "" }), $mi0.TotalGB, [Math]::Round($mi0.TotalGB - $mi0.VmGB, 1))
        } catch { }
        if ($vm.State -eq "Running") {
            try {
                $procs = Get-VmProcesses $VMName
                if ($procs.Vmmem) {
                    $p = Get-Process -Id $procs.Vmmem.ProcessId
                    $aff = [int64]$p.ProcessorAffinity
                    $lps = @(0..([Math]::Min($topo.Lps, 63) - 1) | Where-Object { ($aff -band ([int64]1 -shl $_)) -ne 0 })
                    Write-Host "  vmmem のコア固定   : CPU $(ConvertTo-LpRangeText $lps) (優先度 $($p.PriorityClass))"
                }
            } catch { }
        }
    } else {
        Write-Host "  登録 '$VMName'      : (未作成)"
    }
    Write-Host "  CpuGroups.exe     : $(if ($exe) { $exe } else { '(なし。full モードの完全固定時に使用)' })"
    if ($cfg) {
        Write-Host ""
        Write-Host "  適用済みの計画    : $($cfg.Mode) モード / Windows = CPU $(ConvertTo-LpRangeText @([int[]]$cfg.HostLps)) / Edge Box = CPU $(ConvertTo-LpRangeText @([int[]]$cfg.GuestLps))" -ForegroundColor Green
        if ($cfg.Mode -eq "runtime") { Write-Host "  Windows の締め出し : $(Get-ContainStatusText)" }
        if ($cfg.Mode -eq "full")    { Write-Host "  完全分割の状態    : $(Get-FullStatusText)" }
    } else {
        Write-Host ""
        Write-Host "  適用済みの計画    : なし" -ForegroundColor Yellow
    }

    if ($HostCores -gt 0 -or $HostLps -ne "") {
        Write-Host ""
        Write-Host "=== 分割案プレビュー (まだ適用しません) ===" -ForegroundColor Cyan
        $previewMode = $Mode
        if ($previewMode -eq "") { $previewMode = "runtime" }
        $plan = Resolve-Plan $topo $previewMode
        Write-Host "  Windows : CPU $(ConvertTo-LpRangeText $plan.HostLps) ($($plan.HostLps.Count) 論理)"
        Write-Host "  Edge Box      : CPU $(ConvertTo-LpRangeText $plan.GuestLps) ($($plan.GuestLps.Count) 論理)"
        Write-Host ""
        # 文字列の中に $( ... "..." ... ) を書くと Windows PowerShell 5.1 が解釈できないため、
        # 引数の文面は先に組み立ててから埋め込む
        $applyHint = if ($HostLps) { "-HostLps `"$HostLps`"" } else { "-HostCores $HostCores" }
        if ($GuestLps) { $applyHint += " -GuestLps `"$GuestLps`"" }
        Write-Host "  適用するには: .\cpu-partition.ps1 -Apply -Mode runtime $applyHint" -ForegroundColor Cyan
        Write-Host "    -Mode runtime : 再起動不要。Edge Box を専用コアへ固定 (まず推奨)"
        Write-Host "    -Mode full    : 再起動後に Windows 用 CPU とグループを検査"
    } else {
        Write-Host ""
        Write-Host "使い方: .\cpu-partition.ps1 -HostCores 4        ← 分割案を見る" -ForegroundColor Cyan
        Write-Host "        Get-Help .\cpu-partition.ps1 -Full      ← 説明"
    }
    exit 0
}

# ---------- -Apply ----------
if (-not $isAdmin) { Write-Error "管理者権限の PowerShell で実行してください。"; exit 1 }
if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) {
    Write-Error "EdgeBox の管理機能が使えません。初期設定の手順 03 を確認し、必要に応じて Windows を再起動してください。"
    exit 1
}
if ($Mode -eq "") {
    Write-Error "-Apply には -Mode runtime か -Mode full を指定してください (違いはヘルプ参照)。迷ったら runtime。"
    exit 1
}
if (-not $vm -and -not $AllowMissingVM) {
    Write-Error ("登録 '$VMName' がありません。EdgeBox の登録名を確認してください。`n" +
        "まだ Edge Box を作っていない場合は -AllowMissingVM を付けると、計画だけ保存して Edge Box の作成・起動後に自動適用します。")
    exit 1
}
if (-not $vm) {
    Write-Host "登録 '$VMName' は未作成です。計画を保存し、Edge Box を作成・起動した時点で自動適用します。" -ForegroundColor Yellow
}

# 適用のたびに指定がなければ、保存済み計画を引き継ぐ (full の 2 段階目で同じ指定を省略可能に)
if ($HostCores -eq 0 -and $HostLps -eq "" -and $cfg -and $cfg.Mode -eq $Mode) {
    $HostLps  = ConvertTo-LpRangeText @([int[]]$cfg.HostLps)
    $GuestLps = ConvertTo-LpRangeText @([int[]]$cfg.GuestLps)
    Say "保存済みの計画を使用します (Windows = $HostLps / Edge Box = $GuestLps)" "Cyan"
}
$plan = Resolve-Plan $topo $Mode
if ($Mode -eq 'full') { Assert-FullPlanTarget $cfg $vm }
$hostText  = ConvertTo-LpRangeText $plan.HostLps
$guestText = ConvertTo-LpRangeText $plan.GuestLps

# NUMA 複数ノードの注意 (工場 PC ではまれだが正直に案内)
try {
    $numa = @(Get-CimInstance Win32_Processor).Count
    if ($numa -ge 2) {
        Say "注意: マルチソケット構成です。NUMA ノードをまたぐ割り当ては性能が落ちることがあります。" "Yellow"
    }
} catch { }

Write-Host ""
Write-Host "=== CPU コア分割の適用 ($Mode モード) ===" -ForegroundColor Cyan
Write-Host "  Windows : CPU $hostText ($($plan.HostLps.Count) 論理)"
Write-Host "  Edge Box      : CPU $guestText ($($plan.GuestLps.Count) 論理)"

if ($Mode -eq "runtime") {
    # ======================== runtime モード ========================
    if ($schedNow -ne "root") {
        Write-Error ("runtime モードは root スケジューラ (クライアント既定) 専用ですが、現在は '$schedNow' です。`n" +
            "full モードを使うか、.\cpu-partition.ps1 -Undo で既定に戻して再起動してください。")
        exit 1
    }
    if (-not $bcd) { $bcd = Get-BcdHvSettings }
    if ($bcd.SchedulerType -or $bcd.RootProc) {
        Write-Error ("full モード用の起動設定が書き込み済みです (次回再起動で有効化され、runtime モードと矛盾します)。`n" +
            "full を続けるなら再起動して '-Apply -Mode full' を、runtime にするなら先に '-Undo' を実行してください。")
        exit 1
    }
    if (-not $NoConfirm) {
        $ans = Read-Host "適用します (再起動不要・-Undo でいつでも解除可)。よろしいですか? (y/N)"
        if ($ans -ne "y") { exit 0 }
    }

    $null = Get-RuntimeMasks $plan.HostLps $plan.GuestLps
    if (@($vm).Count -gt 1) { throw '同じ登録名の EdgeBox が複数あります。' }
    if ($vm) {
        $vm = Get-FullPlanVM $vm
        $vcpu = [int](Get-VMProcessor -VM $vm -ErrorAction Stop).Count
        if ($vcpu -ne $plan.GuestLps.Count -and $vm.State -eq 'Off') {
            Set-VMProcessor -VM $vm -Count $plan.GuestLps.Count -ErrorAction Stop
            $vcpu = [int](Get-VMProcessor -VM $vm -ErrorAction Stop).Count
        }
        if ($vcpu -ne $plan.GuestLps.Count) {
            Write-Host "  注意: EdgeBox のプロセッサ数 ($vcpu) と対象 LP 数 ($($plan.GuestLps.Count)) が異なります。試験前に正常停止して再適用してください。" -ForegroundColor Yellow
        }
    }
    $runtimePlan = [pscustomobject]@{
        Mode = "runtime"; VMName = $VMName; VMId = [string]$vm.Id
        HostLps = $plan.HostLps; GuestLps = $plan.GuestLps
        NoPriorityBoost = [bool]$NoPriorityBoost
        HostContain = (-not $NoContain)   # Windows 側のプロセスを Windows 用コアへ締め出す常駐を使う
        PendingVM = (-not $vm)     # Edge Box 未作成のまま保存した計画かどうか
        UpdatedAt = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
    }
    Save-Config $runtimePlan
    Write-PinLog "Apply(runtime): Windows=$hostText Edge Box=$guestText contain=$(-not $NoContain)"

    $taskNote = Register-PinTask
    Write-Host "  Edge Box 起動時に自動で固定し直すタスク '$PinTaskName' を登録しました" -ForegroundColor Green
    if ($taskNote) { Write-Host "  ($taskNote)" -ForegroundColor Yellow }

    if ($NoContain) {
        Stop-WatchTask
        Write-Host "  Windows 側の締め出し (常駐) は使いません (-NoContain)" -ForegroundColor Yellow
    } else {
        # 設定が変わった場合に備えて常駐は作り直す (古い常駐は設定を 30 秒ごとに読み直すが、確実に)
        Stop-WatchTask
        Register-WatchTask
        Start-WatchTask | Out-Null
        Write-Host "  Windows 側のプロセスを CPU $hostText へ締め出す常駐 '$WatchTaskName' を登録して起動しました" -ForegroundColor Green
    }

    $msg = Set-RuntimePin $plan.HostLps $plan.GuestLps (-not $NoPriorityBoost) $runtimePlan.VMId
    Write-RuntimeResult 'Apply' $runtimePlan $msg
    if ($msg -notlike 'ok:*') {
        Write-Host "  runtime 計画を保存しました。固定は未確認です。次回の自動適用時に再確認します。$msg" -ForegroundColor Yellow
        if ($msg -like 'skip:*') { exit 0 }
        exit 1
    }
    Write-Host "  プロセスの設定を読み戻しました。$msg" -ForegroundColor Green
    Write-Host "  保護プロセス・別の登録先の処理・割り込み等は対象外です。物理コア専有や収集期限の保証はありません。"
    Write-Host "  実行率の確認は .\cpu-partition.ps1 -Verify を使用してください。" -ForegroundColor Cyan
    exit 0
}

# ======================== full モード ========================
$wantRootProc = $plan.HostLps.Count
if (-not $bcd) { $bcd = Get-BcdHvSettings }
$bcdReady = ($bcd.SchedulerType -eq $Scheduler) -and ($bcd.RootProc -eq $wantRootProc)

if (-not $bcdReady) {
    # ---- 第 1 段階: ハイパーバイザー設定の書き込み (要再起動)。再起動後は起動タスクが残りを自動で行う ----
    Write-Host ""
    Write-Host "【第 1 段階】CPU 分割用の起動設定を書き込みます (反映には再起動が必要):" -ForegroundColor Cyan
    Write-Host "    bcdedit /set hypervisorschedulertype $Scheduler"
    Write-Host "    bcdedit /set hypervisorrootproc $wantRootProc   (Windows を先頭 $wantRootProc 論理 CPU に封じ込め)"
    Write-Host ""
    Write-Host "  ※ クライアント版 Windows でのスケジューラ変更は Microsoft 公式サポート外の構成です。" -ForegroundColor Yellow
    Write-Host "  ※ Windows 起動後に EdgeBox が動かない場合などに備え、次の復旧手順を控えてください。" -ForegroundColor Yellow
    Write-Host "       bcdedit /deletevalue hypervisorschedulertype"
    Write-Host "       bcdedit /deletevalue hypervisorrootproc"
    Write-Host "     (Windows 自体は通常どおり起動します。回復環境からでも同じコマンドで戻せます)"
    if (-not $NoConfirm) {
        $ans = Read-Host "書き込みます。よろしいですか? (y/N)"
        if ($ans -ne "y") { exit 0 }
    }

    # CpuGroups.exe は再起動前に用意しておく (起動直後はネットワークが無いことがある)
    if (-not $exe) {
        $get = [bool]$AutoGetTools
        if (-not $get -and -not $NoConfirm) {
            Write-Host "Edge Box 側の完全固定には Microsoft 製 CpuGroups.exe が必要です (未検出)。" -ForegroundColor Yellow
            $get = ((Read-Host "Microsoft Download Center から取得しますか? (y/N)") -eq "y")
        }
        if ($get) {
            $exe = Get-CpuGroupsExe
            if ($exe) { Write-Host "  CpuGroups.exe を取得しました: $exe" -ForegroundColor Green }
            else { Write-Host "  CpuGroups.exe を取得できませんでした。手動で入手する場合: $CpuGroupsUrl をブラウザで開き、tools\ に置いてください。" -ForegroundColor Yellow }
        }
    }

    if (-not $exe) { throw '署名済み CpuGroups.exe を準備できないため、BCD は変更しません。' }
    Register-BootTask
    Save-FullPlan $plan $vm $cfg $true
    Invoke-Bcdedit @("/set", "hypervisorschedulertype", $Scheduler)
    Invoke-Bcdedit @("/set", "hypervisorrootproc", "$wantRootProc")
    Write-PinLog "Apply(full) 第1段階: sched=$Scheduler rootproc=$wantRootProc"

    # runtime 用の自動タスク・常駐は外し、full 用の起動タスクを登録する
    try { Unregister-ScheduledTask -TaskName $PinTaskName -Confirm:$false -ErrorAction Stop } catch { }
    Stop-WatchTask
    Write-FullStatus @{ MinrootOk = $false; Bound = $false; Message = "再起動待ち (再起動後に起動タスクが CPU グループを作成します)"; HostLps = $hostText; GuestLps = $guestText }
    Write-Host "  起動タスク '$BootTaskName' を登録しました (再起動後、Edge Box の固定まで自動で完了します)" -ForegroundColor Green

    Write-Host ""
    Write-Host "書き込みました。PC を再起動してください。再起動後は自動で完了します。" -ForegroundColor Green
    Write-Host "  再起動後、管理者 PowerShell で .\cpu-partition.ps1 -Verify を実行し、実効配置を確認してください。" -ForegroundColor Cyan
    exit 0
}

# ---- 第 2 段階: 再起動後の確認と Edge Box のコア固定 (起動タスクと同じ処理を手動で行う) ----
Write-Host ""
Write-Host "【第 2 段階】再起動後の反映確認と Edge Box のコア固定を行います。" -ForegroundColor Cyan
# 起動タスクが健全で同じ VM の同じ計画なら、重複登録や起動履歴の初期化を避ける。
# 前回の中断や実際の割り当てのずれは第 2 段階で再確認する。
$samePlan = $false
if ($vm -and $cfg.Mode -eq 'full' -and $cfg.ManageVmStart -and $cfg.VMName -eq $VMName -and
    $cfg.VMId -eq [string]$vm.Id -and $cfg.Scheduler -eq $Scheduler -and
    [string]$vm.AutomaticStartAction -eq 'Nothing' -and
    ($cfg.HostLps -join ',') -eq ($plan.HostLps -join ',') -and
    ($cfg.GuestLps -join ',') -eq ($plan.GuestLps -join ',')) {
    $registered = Get-ScheduledTask -TaskName $BootTaskName -TaskPath '\' -ErrorAction SilentlyContinue
    $samePlan = $registered -and $registered.Settings.Enabled -and
        $registered.Settings.MultipleInstances -eq 'IgnoreNew' -and
        $registered.Principal.UserId -in 'SYSTEM','S-1-5-18','NT AUTHORITY\SYSTEM' -and
        @($registered.Actions).Count -eq 1 -and $registered.Actions[0].Execute -eq 'powershell.exe' -and
        $registered.Actions[0].Arguments -eq ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -BootApply -Quiet') -and
        (Test-EdgeBoxBootRepeat $registered)
}
if (-not $samePlan) {
    Register-BootTask
    Save-FullPlan $plan $vm $cfg ([Environment]::ProcessorCount -ne $wantRootProc)
} elseif ($cfg.PendingReboot -and [Environment]::ProcessorCount -ne $wantRootProc) {
    Write-Host '同じ CPU 設定は保存済みです。再起動待ちのため再適用しません。' -ForegroundColor Yellow
    exit 0
} else {
    Say '同じ CPU 設定と起動タスクを確認しました。再登録せず、実際の割り当てを確認します。' 'Cyan'
}
$bound = Invoke-FullStage2 $plan.HostLps $plan.GuestLps $true
Write-PinLog "Apply(full) 第2段階: groupBound=$bound"

Write-Host ""
if ($bound) {
    Write-Host "検査時の Windows 用 CPU と EdgeBox 用 CPU グループの分離を確認しました。収集期限は別途測定してください。" -ForegroundColor Green
    Write-Host "  - Windows 用 CPU    : CPU $hostText (minroot)"
    Write-Host "  - EdgeBox の実行先 : CPU $guestText (CPU グループ。起動のたびに '$BootTaskName' が作り直します)"
} elseif (-not $vm -and $AllowMissingVM) {
    Write-Host "未作成の Edge Box 用に計画を保存しました。作成後に CPU 固定を確認します。" -ForegroundColor Yellow
} else {
    Write-Host "完全分割を確認できません。CPU 計画による自動起動は保留しました。" -ForegroundColor Yellow
    Write-Host "  - 上記の理由を確認し、Edge Box を正常停止してから再適用してください。"
    Write-Host "  - 起動タスク '$BootTaskName' も 5 分ごとに固定を再確認します。"
}
Write-Host ""
Write-Host "実効配置の確認: .\cpu-partition.ps1 -Verify   各コアの負荷の推定は『Edge Box 監視』で確認できます。" -ForegroundColor Cyan
if (-not $bound -and $vm -and [Environment]::ProcessorCount -eq $wantRootProc) { exit 1 }
} finally {
    if ($fullMutex) { $fullMutex.ReleaseMutex(); $fullMutex.Dispose() }
}
