function Assert-EdgeBoxCpuTool([string]$Path) {
    $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    if ($signature.Status -ne 'Valid' -or -not $signature.SignerCertificate -or
        $signature.SignerCertificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false) -ne 'Microsoft Corporation') {
        throw "A valid Microsoft Corporation signature is required for CpuGroups.exe: $Path"
    }
}

function Resolve-EdgeBoxVmGroupId([string]$Output, [guid]$VMId) {
    $guidPattern = '[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}'
    $groups = @(foreach ($line in ($Output -split '\r?\n')) {
        if ($line -match ('(?:^|\s)(' + $guidPattern + ')\s+(' + $guidPattern + ')\s*$') -and
            $Matches[1] -eq $VMId.ToString('D')) { $Matches[2].ToLowerInvariant() }
    })
    if ($groups.Count -eq 1) { return $groups[0] }
    return ''
}

# minroot 後に Windows が列挙できるのはホスト用 CPU だけ。
# 実行中のハイパーバイザーから取得した表で、ゲストの全 LP が独立した物理コアかを確認する。
function Test-GuestCoresExclusive([string]$Table, [int[]]$HostArr, [int[]]$GuestArr) {
    $lines = @($Table -split '\r?\n' | Where-Object { $_.Trim() })
    if (-not $HostArr.Count -or -not $GuestArr.Count -or
        $lines.Count -ne (2 + $HostArr.Count + $GuestArr.Count) -or
        $lines[0] -notmatch '^\s*LpIndex\s+NodeNumber\s+PackageId\s+CoreId\s+RootVpIndex\s*$' -or
        $lines[1] -notmatch '^\s*-+\s+-+\s+-+\s+-+\s+-+\s*$') { return $false }
    $cores = @{}
    $seen = @{}
    for ($i = 2; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -notmatch '^\s*(\d+)\s+\d+\s+(\d+)\s+(\d+)\s+(-?\d+)\s*$') { return $false }
        $lp = [int]$Matches[1]
        $key = '{0}/{1}' -f [int]$Matches[2], [int]$Matches[3]
        $rootVp = [int]$Matches[4]
        if ($seen.ContainsKey($lp) -or $lp -ge $lines.Count - 2) { return $false }
        $seen[$lp] = $true
        $guest = $lp -in $GuestArr
        if ($guest -eq ($lp -in $HostArr)) { return $false }
        if ($guest) {
            if ($rootVp -ne -1) { return $false }
        } elseif ($rootVp -ne $lp) { return $false }
        # ゲストとホストの共有、ゲスト内の SMT 兄弟をどちらも拒否。
        if ($cores.ContainsKey($key) -and ($guest -or $cores[$key])) { return $false }
        $cores[$key] = $guest
    }
    return $true
}

# GetGroups 全件で、別グループからのゲスト LP 重複も検査する。
function Resolve-EdgeBoxCpuGroup([string]$Output, [guid]$GroupId, [int[]]$GuestLps = @()) {
    $lines = @($Output -split '\r?\n' | Where-Object { $_.Trim() })
    if (-not $lines.Count -or $lines[0] -notmatch '^\s*CpuGroupId\s+CpuCap\s+LpIndexes\s*$') {
        throw 'CPU グループの一覧を確認できません。'
    }
    $ids = @{}
    $state = [pscustomobject]@{ Exists = $false; Lps = @(); CpuCap = $null }
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($i -eq 1 -and $line -match '^\s*-+\s+-+\s+-+\s*$') { continue }
        if ($line -notmatch '^\s*([0-9a-f-]{36})\s+(\d+)\s+(\d+(?:\s*,\s*\d+)*)\s*$') {
            throw 'GetGroups の行を解析できません。'
        }
        $id = [guid]::ParseExact($Matches[1],'D')
        $cap = [int]$Matches[2]
        $lps = @($Matches[3] -split ',' | ForEach-Object { [int]$_.Trim() } | Sort-Object)
        if ($ids.ContainsKey($id) -or @($lps | Sort-Object -Unique).Count -ne $lps.Count) {
            throw 'GetGroups でグループ ID または LP 番号が重複しています。'
        }
        $ids[$id] = $true
        if ($id -eq $GroupId) {
            $state = [pscustomobject]@{ Exists = $true; Lps = $lps; CpuCap = $cap }
        } elseif (@($lps | Where-Object { $_ -in $GuestLps }).Count) {
            throw "別の CPU グループ $id が EdgeBox 用の論理 CPU を含んでいます。"
        }
    }
    return $state
}

# GetVmGroup と逆方向の表が一致することを要求する。未所属なら行はゼロ。
function Test-EdgeBoxGroupMembers([string]$Output, [guid]$GroupId, [guid]$VMId, [bool]$Attached) {
    $lines = @($Output -split '\r?\n' | Where-Object { $_.Trim() })
    if (-not $lines.Count -or $lines[0] -notmatch '^\s*CpuGroupId\s+VmName\s+VmId\s*$') { return $false }
    $count = 0
    for ($i = 1; $i -lt $lines.Count; $i++) {
        if ($i -eq 1 -and $lines[$i] -match '^\s*-+\s+-+\s+-+\s*$') { continue }
        if ($lines[$i] -notmatch '^\s*([0-9a-f-]{36})\s+\S.*?\s+([0-9a-f-]{36})\s*$' -or
            $Matches[1] -ne $GroupId.ToString('D') -or $Matches[2] -ne $VMId.ToString('D')) { return $false }
        $count++
    }
    return ($count -eq [int]$Attached)
}

# 5 分周期を 1 回逃したら次の周期までに「未確認」に戻す。
function Test-EdgeBoxFullStatus($Status, $Plan, [string]$BootId) {
    try {
        $age = ([datetime]::UtcNow - ([datetimeoffset]::Parse($Status.AtUtc)).UtcDateTime).TotalSeconds
        return ($age -ge 0 -and $age -le 420 -and $BootId -and $Status.BootId -eq $BootId -and
            $Status.Bound -is [bool] -and $Status.Bound -and $Status.MinrootOk -and
            $Plan.Mode -eq 'full' -and -not $Plan.PendingReboot -and $Plan.VMId -and
            $Status.VMId -eq [string]$Plan.VMId -and $Status.VMName -eq $Plan.VMName -and
            $Status.RequestedScheduler -eq $Plan.Scheduler -and
            ($Status.HostIndexes -join ',') -eq ($Plan.HostLps -join ',') -and
            ($Status.GuestIndexes -join ',') -eq ($Plan.GuestLps -join ','))
    } catch { return $false }
}

function Test-EdgeBoxBootRepeat($Task) {
    $boot = @($Task.Triggers | Where-Object { $_.Enabled -and $_.CimClass.CimClassName -eq 'MSFT_TaskBootTrigger' })
    $timer = @($Task.Triggers | Where-Object { $_.Enabled -and $_.CimClass.CimClassName -eq 'MSFT_TaskTimeTrigger' })
    return ($boot.Count -eq 1 -and -not $boot[0].EndBoundary -and $timer.Count -eq 1 -and
        $timer[0].Repetition.Interval -eq 'PT5M' -and -not $timer[0].Repetition.Duration -and
        -not $timer[0].EndBoundary -and $timer[0].StartBoundary -and
        [datetimeoffset]$timer[0].StartBoundary -le [datetimeoffset]::Now.AddMinutes(6))
}

# 利用率は配置検査と独立した推定値。GUI と -Verify で同じ 2 時点の差を使う。
function Get-EdgeBoxCounterClasses {
    $classes = @{}
    foreach ($name in @('LogicalProcessor','RootVirtualProcessor','VirtualProcessor')) {
        $c = Get-CimClass -ClassName "Win32_PerfRawData_*HyperVHypervisor$name" -ErrorAction SilentlyContinue |
            Select-Object -First 1
        $classes[$name] = $c.CimClassName
    }
    [pscustomobject]@{ Lp=$classes.LogicalProcessor; Root=$classes.RootVirtualProcessor; Vp=$classes.VirtualProcessor }
}

function Get-EdgeBoxCpuSample($Classes, [string]$VMName) {
    $sample = @{ Lp=@{}; Root=@{}; Vp=@{}; OtherVpCount=0 }
    foreach ($kind in @('Lp','Root','Vp')) {
        if (-not $Classes.$kind) { continue }
        $map = $sample[$kind]
        foreach ($row in @(Get-CimInstance -ClassName $Classes.$kind -ErrorAction SilentlyContinue)) {
            $name = [string]$row.Name
            if ($name -eq '_Total') { continue }
            if ($kind -eq 'Vp' -and -not $name.StartsWith(($VMName + ':'), [StringComparison]::OrdinalIgnoreCase)) {
                $sample.OtherVpCount++
                continue
            }
            if ($name -notmatch '(\d+)\s*$' -or $map.ContainsKey([int]$Matches[1])) {
                # 重複した番号や読めない行のある表を、部分的に正しいものとして使わない。
                $map.Clear()
                break
            }
            $map[[int]$Matches[1]] = $row
        }
    }
    [pscustomobject]$sample
}

function Get-EdgeBoxCounterDelta($A, $B, [string]$Field) {
    if ($null -eq $A.$Field -or $null -eq $B.$Field -or
        $null -eq $A.Timestamp_Sys100NS -or $null -eq $B.Timestamp_Sys100NS -or
        $B.Timestamp_Sys100NS -le $A.Timestamp_Sys100NS -or $B.$Field -lt $A.$Field) { return $null }
    $elapsed = [double]($B.Timestamp_Sys100NS - $A.Timestamp_Sys100NS)
    return [Math]::Min(100.0, 100.0 * ($B.$Field - $A.$Field) / $elapsed)
}

function Measure-EdgeBoxCpuSample($A, $B, [int[]]$HostLps, [int[]]$GuestLps, [int]$Visible = [Environment]::ProcessorCount) {
    $stat = @{}
    $root = @{}
    $vmTotal = 0.0
    $rootTotal = 0.0
    # ルート VP の有無を Windows の可視数とも照合。欠測を minroot の効果と取り違えない。
    $rootOk = $Visible -gt 0 -and $A.Root.Count -eq $Visible -and $B.Root.Count -eq $Visible
    for ($i = 0; $i -lt $Visible -and $rootOk; $i++) {
        $value = Get-EdgeBoxCounterDelta $A.Root[$i] $B.Root[$i] 'PercentGuestRunTime'
        if ($null -eq $value) { $rootOk = $false; break }
        $root[$i] = $value
        $rootTotal += $value
    }
    $vpOk = $B.Vp.Count -gt 0 -and $A.Vp.Count -eq $B.Vp.Count -and
        (-not $GuestLps.Count -or $B.Vp.Count -eq $GuestLps.Count)
    for ($i = 0; $i -lt $B.Vp.Count -and $vpOk; $i++) {
        $value = Get-EdgeBoxCounterDelta $A.Vp[$i] $B.Vp[$i] 'PercentGuestRunTime'
        if ($null -eq $value) { $vpOk = $false; break }
        $vmTotal += $value
    }
    $other = ($A.OtherVpCount -gt 0 -or $B.OtherVpCount -gt 0)
    foreach ($i in $B.Lp.Keys) {
        $total = Get-EdgeBoxCounterDelta $A.Lp[$i] $B.Lp[$i] 'PercentTotalRunTime'
        $guest = Get-EdgeBoxCounterDelta $A.Lp[$i] $B.Lp[$i] 'PercentGuestRunTime'
        if ($null -eq $total -or $null -eq $guest -or $guest -gt $total) { continue }
        # LP Guest は Windows と全 VM の合計。LP ごとに差し引き、別の LP や過去の差を配分しない。
        $win = 0.0
        $vm = 0.0
        $skew = 0.0
        if ($rootOk) {
            $win = [Math]::Min($guest, [double]$root[$i])
            if ($vpOk -and -not $other) { $vm = $guest - $win }
            if ($root.ContainsKey($i)) {
                $ra = $A.Root[$i]; $rb = $B.Root[$i]
                $start = $A.Lp[$i].Timestamp_Sys100NS; $end = $B.Lp[$i].Timestamp_Sys100NS
                if ($ra.Timestamp_Sys100NS -ge $end -or $rb.Timestamp_Sys100NS -le $start) { continue }
                # 監視の Measure-LpLoad と同じ上限。読み取り時差で説明できる残差を独立に記録。
                $before = [Math]::Max(0.0, [double]$ra.Timestamp_Sys100NS - [double]$start)
                $after = [Math]::Max(0.0, [double]$end - [double]$rb.Timestamp_Sys100NS)
                $upper = 100.0 * ([double]($rb.PercentGuestRunTime - $ra.PercentGuestRunTime) + $before + $after) / ($end - $start)
                if ($vm -gt 0 -and $guest -le $upper) { $skew = $vm; $vm = 0.0 }
            }
        }
        $stat[$i] = @{ Win=$win; Vm=$vm; Hv=($total - $guest); Skew=$skew; Unknown=($guest - $win - $vm - $skew); Total=$total }
    }
    $planned = @($HostLps) + @($GuestLps)
    $lpOk = $stat.Count -ge $Visible -and $stat.Count -eq $A.Lp.Count -and $stat.Count -eq $B.Lp.Count
    if ($planned.Count) {
        $lpOk = $lpOk -and $planned.Count -eq $stat.Count -and
            -not (Compare-Object $planned @($stat.Keys))
    }
    for ($i = 0; $i -lt $stat.Count -and $lpOk; $i++) {
        if (-not $stat.ContainsKey($i)) { $lpOk = $false }
    }
    $reason = if (-not $lpOk) { '論理 CPU の計測欠落または計画不一致' }
              elseif (-not $rootOk) { 'Windows の計測欠落またはリセット' }
              elseif ($other) { '別の登録先の稼働を検出' }
              elseif (-not $vpOk) { 'EdgeBox の計測値の欠落・リセット、またはプロセッサ数の不一致' }
              else { '' }
    [pscustomobject]@{
        Stat=$stat; Complete=($reason -eq ''); Reason=$reason
        RootExclusive=($reason -eq '' -and $HostLps.Count -eq $Visible -and
            -not (Compare-Object $HostLps @($root.Keys)))
        RootCount=$B.Root.Count; VpCount=$B.Vp.Count
        RootAverage=$(if ($rootOk) { $rootTotal / $B.Root.Count })
        VmAverage=$(if ($vpOk) { $vmTotal / $B.Vp.Count })
        RootOk=$rootOk; VpOk=$vpOk
    }
}

function Get-EdgeBoxHypervisorLpCount([int]$Visible) {
    $counters = @(Get-CimInstance -ClassName Win32_PerfRawData_HvStats_HyperVHypervisorLogicalProcessor -Property Name -ErrorAction Stop)
    $ids = @(foreach ($counter in $counters) {
        if ($counter.Name -eq '_Total') { continue }
        if ($counter.Name -notmatch '^Hv LP (\d+)$') { throw 'EdgeBox の管理機能から論理 CPU 番号を読み取れません。' }
        [int]$Matches[1]
    })
    if ($ids.Count -lt $Visible -or -not $ids.Count -or
        (Compare-Object ($ids | Sort-Object) @(0..($ids.Count-1)))) {
        throw '論理 CPU の一覧を取得できません。Windows のパフォーマンスカウンターを確認してください。'
    }
    return $ids.Count
}

function Save-EdgeBoxCpuSnapshot([string]$Path, [string]$CpuName, [object[]]$Cores) {
    if ([string]::IsNullOrWhiteSpace($CpuName) -or -not $Cores.Count) { throw 'CPU 名とコア構成を確認できません。' }
    $snapshot = [ordered]@{
        Cpu = $CpuName.Trim()
        Cores = @($Cores | ForEach-Object { [ordered]@{ Eff=[int]$_.Eff; Lps=@([int[]]$_.Lps) } })
    }
    Write-EdgeBoxCpuJson $Path $snapshot
}

function Write-EdgeBoxCpuJson([string]$Path, $Value) {
    $temporary = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temporary, ($Value | ConvertTo-Json -Depth 4), [Text.Encoding]::UTF8)
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temporary, $Path, [System.Management.Automation.Language.NullString]::Value)
        } else { [IO.File]::Move($temporary, $Path) }
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Get-EdgeBoxCpuPlanMutexSecurity {
    # 権限付きで作る手段が無い環境 (Windows PowerShell 以外) では $null を返し、従来どおりに作る。
    try {
        $signature = [type[]]@([bool], [string], [bool].MakeByRefType(), [Security.AccessControl.MutexSecurity])
        if (-not [Threading.Mutex].GetConstructor($signature)) { return $null }
        $security = [Security.AccessControl.MutexSecurity]::new()
        foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
            $security.AddAccessRule([Security.AccessControl.MutexAccessRule]::new(
                [Security.Principal.SecurityIdentifier]::new($sid),
                [Security.AccessControl.MutexRights]::FullControl,
                [Security.AccessControl.AccessControlType]::Allow))
        }
        return $security
    } catch { return $null }
}

function Test-EdgeBoxAccessDenied($ErrorRecord) {
    $inner = $ErrorRecord.Exception
    while ($inner -and -not ($inner -is [UnauthorizedAccessException])) { $inner = $inner.InnerException }
    return [bool]$inner
}

function New-EdgeBoxCpuPlanMutex([string]$Name = 'Global\EdgeBoxCpuPartitionFull') {
    # 起動タスク (SYSTEM) と管理者のサインイン処理・設定画面が同じ鍵を開けるよう、両方に権限を付けて作る。
    # 既定の権限では SYSTEM が作った鍵を管理者が開けず、待たずに「アクセス拒否」で失敗する。
    $security = Get-EdgeBoxCpuPlanMutexSecurity
    try {
        if ($security) {
            try {
                $created = $false
                return [Threading.Mutex]::new($false, $Name, [ref]$created, $security)
            } catch {
                if (Test-EdgeBoxAccessDenied $_) { throw }
                # 権限付きで作れない場合は、従来と同じ作り方に戻す
            }
        }
        return [Threading.Mutex]::new($false, $Name)
    } catch {
        # 旧版の処理が作った鍵 (管理者に権限が無い) が残っている間は、適用中として扱う
        if (Test-EdgeBoxAccessDenied $_) { throw 'CPU 計画を別の処理が適用中です。少し待ってから再実行してください。' }
        throw
    }
}

function Enter-EdgeBoxCpuPlanLock {
    $mutex = New-EdgeBoxCpuPlanMutex
    try {
        try { $acquired = $mutex.WaitOne([TimeSpan]::FromSeconds(45)) }
        catch [Threading.AbandonedMutexException] { $acquired = $true }
        if (-not $acquired) { throw 'CPU 計画を別の処理が適用中です。少し待ってから再実行してください。' }
        return $mutex
    } catch { $mutex.Dispose(); throw }
}

function Get-EdgeBoxCpuHostBootId {
    $boot = (Get-CimInstance -ClassName Win32_OperatingSystem -Property LastBootUpTime -ErrorAction Stop).LastBootUpTime
    if (-not ($boot -is [datetime])) { throw '今回の Windows 起動時刻を確認できないため Edge Box の自動起動を保留しました。' }
    return $boot.ToUniversalTime().Ticks.ToString([Globalization.CultureInfo]::InvariantCulture)
}

function Set-EdgeBoxManualCpuStop($VM) {
    $path = Join-Path $PSScriptRoot 'cpu-partition.json'
    $mutex = Enter-EdgeBoxCpuPlanLock
    try {
        if (-not (Test-Path -LiteralPath $path -ErrorAction Stop)) { return }
        $config = Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($config.Mode -notin @('runtime','full') -or -not $config.VMName) { throw 'CPU 計画にある EdgeBox の登録名と分割方式を確認できません。' }
        if ($config.Mode -ne 'full' -or $config.VMName -ne $VM.Name) { return }
        if (-not $VM.Id -or ($config.VMId -and [string]$VM.Id -ne [string]$config.VMId)) { throw '停止する EdgeBox の登録 ID が CPU 計画と一致しません。' }
        $current = @(Get-VM -Id $VM.Id -ErrorAction Stop)
        if ($current.Count -ne 1 -or $current[0].Name -ne $VM.Name -or $current[0].Id -ne $VM.Id) { throw '停止する EdgeBox の登録を確認できません。' }
        $config | Add-Member NoteProperty VMId ([string]$VM.Id) -Force
        $config | Add-Member NoteProperty ManualStopBootId (Get-EdgeBoxCpuHostBootId) -Force
        Write-EdgeBoxCpuJson $path $config
    } finally { $mutex.ReleaseMutex(); $mutex.Dispose() }
}

Export-ModuleMember -Function Get-EdgeBoxCounterClasses,Get-EdgeBoxCpuSample,Measure-EdgeBoxCpuSample
Export-ModuleMember -Function Test-EdgeBoxBootRepeat,Test-GuestCoresExclusive,Test-EdgeBoxGroupMembers,Test-EdgeBoxFullStatus,Assert-EdgeBoxCpuTool,Resolve-EdgeBoxVmGroupId,Resolve-EdgeBoxCpuGroup,Get-EdgeBoxHypervisorLpCount,Save-EdgeBoxCpuSnapshot,Write-EdgeBoxCpuJson,Enter-EdgeBoxCpuPlanLock,Get-EdgeBoxCpuHostBootId,Set-EdgeBoxManualCpuStop
