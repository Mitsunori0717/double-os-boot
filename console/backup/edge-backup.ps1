#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Init','Inspect','Preflight','Backup','List','Verify','Check','PrepareSwap','CancelSwap','Candidates','Restore','BootTest',
        'DbSetup','DbPreflight','DbBackup','DbList','DbVerify',
        'EmergencyRequest','EmergencyApply','PortableCandidates','PortableRestore','PortableBoot')]
    [string]$Action='Inspect',
    [string]$Config=(Join-Path $env:LOCALAPPDATA 'EdgeBoxCustomerBackup\config.json'),
    [string]$Repository=(Join-Path $HOME 'EdgeBox-Customer-Backups'),
    [ValidateSet('Used','Full')][string]$Mode='Used',
    [ValidatePattern('\A[0-9a-f]{64}\z')][string]$Snapshot,
    [ValidateRange(0,2147483647)][int]$DiskNumber,
    [string]$Response,
    [switch]$AllowStop,
    [ValidatePattern('\A(?:[01][0-9]|2[0-3]):[0-5][0-9]\z')][string]$ScheduledAt,
    [switch]$Monthly
)
$ErrorActionPreference='Stop'
$diskSelected=$PSBoundParameters.ContainsKey('DiskNumber')
$project=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$database=$Action -like 'Db*'
$worker=Join-Path $PSScriptRoot 'repository.py'
if ($database) { $worker=Join-Path $PSScriptRoot 'db_archive.py' }
if ($Config -notmatch '^[a-zA-Z]:\\.+\.json$' -or [IO.Path]::GetFullPath($Config) -ne $Config) {
    throw '設定ファイルにはローカルの絶対パスを指定してください。'
}
$store=Split-Path $Config -Parent
$py=(Get-Command python.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
if ($py -match '\\WindowsApps\\python.exe$') { throw 'Python 3.11 以降をインストールしてください。' }
& $py -I -B -c 'import sys;sys.exit(0 if sys.version_info >= (3,11) and sys.maxsize > 2**32 else 1)'
if ($LASTEXITCODE) { throw '64ビット版 Python 3.11 以降が必要です。' }
function Invoke-Worker([string[]]$Parameters) {
    $task=$Parameters[0]
    $lines = & $py -I -B $worker @Parameters --config $Config
    $code = $LASTEXITCODE
    if ($task -eq 'preflight' -and $code -in 0,2 -and $lines) {
        $budget = $lines | ConvertFrom-Json
        if ($budget.policy -cnotin 'Adaptive','Strict' -or $budget.required -le 0 -or $null -eq $budget.available) {
            throw '空き容量の検査結果を確認できません。'
        }
        Write-Host ('  {0}    空き {1:N2} GiB    開始に必要 {2:N2} GiB    予備 {3:N2} GiB ＋ 監視用 {4:N2} GiB' -f $budget.policy,($budget.available/1GB),($budget.required/1GB),($budget.reserve/1GB),($budget.buffer/1GB)) -ForegroundColor Cyan
        if ($database) {
            Write-Host '  DBの容量は停止後にファイル一覧から再検査します。'
        }
        if ($budget.policy -eq 'Adaptive') {
            Write-Host ('  見積もりの基準 {0:N2} GiB    保存量の目安 {1:N2} GiB    検証済みの参照世代 {2} 件' -f ($budget.source/1GB),($budget.estimate/1GB),$budget.samples)
            Write-Host '  増加量は変動します。実際の空き容量が予備と安全余裕に近づくと取得を中止します。'
        }
        if ($budget.available -lt $budget.required) {
            throw ('保存先の空きが約 {0:N2} GiB 不足しています。Edge Box の停止処理には進みません。' -f (($budget.required-$budget.available)/1GB))
        }
    }
    if ($task -eq 'capture' -and $code -ne 0 -and (Test-Path -LiteralPath "$store\progress.json")) {
        $last = Get-Content -Raw -Encoding UTF8 -LiteralPath "$store\progress.json" | ConvertFrom-Json
        if (!$env:EDGEBOX_CAPTURE_ID -or $last.captureId -ne $env:EDGEBOX_CAPTURE_ID) {
            throw '今回の取得に失敗しました。上に表示されたエラーを確認してください。'
        }
        if ($last.stage -eq 'space-aborted') {
            throw ('容量不足で取得を中止しました。空き {0:N2} GiB、必要 {1:N2} GiB。以前の世代は削除していません。' -f ($last.available/1GB),($last.required/1GB))
        }
        if ($last.stage -eq 'space-unavailable') { throw '保存先の空きを確認できないため取得を中止しました。' }
    }
    if ($code -ne 0) { throw "Edge Box バックアップ処理に失敗しました ($task)。" }
    if ($task -eq 'preflight') {
        if (!$lines) { throw '空き容量の検査結果がありません。' }
        return
    }
    return $lines
}
function ConvertTo-Argument($Value) {
    [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Value | ConvertTo-Json -Depth 12 -Compress)))
}
function Get-VerifiedImage([string]$Id) {
    if ($Id -cnotmatch '\A[0-9a-f]{64}\z') { throw '一覧で確認した64桁の保存IDを指定してください。' }
    Write-Host "全データを読み戻しています。保存ID $Id"
    $verified = Invoke-Worker @('verify','--snapshot',$Id) | ConvertFrom-Json
    if (!$verified.digest -or !$verified.header.source.DiskGuid) { throw '検証記録が不正です。' }
    Write-Host "整合性を確認しました。SHA-256 $($verified.digest)" -ForegroundColor Green
    $nics=@($verified.header.source.Networks | Where-Object { $_ })
    if ($Action -eq 'Verify') {
        Write-Host ('保存時の論理セクターサイズ  {0} バイト' -f $verified.header.source.LogicalSectorSize)
    } elseif ($nics.Count -eq 1 -and $nics[0].DynamicMacAddressEnabled -eq $false -and $nics[0].MacAddress -match '^[0-9A-F]{12}$') {
        Write-Host '保存済みの固定仮想NICが1本あります。隔離起動の際に未接続で引き継ぎます。'
    } else { Write-Warning '単一の固定仮想NICを確認できません。機器認証の条件を確認してください。' }
    $verified
}
function Initialize-Backup {
    if ($Config -ne (Join-Path $env:LOCALAPPDATA 'EdgeBoxCustomerBackup\config.json')) {
        throw '初期設定と再登録にはこの Windows ユーザーの専用設定フォルダーが必要です。'
    }
    if (-not (Test-Path -LiteralPath $store)) {
        $null=New-Item -Path $store -ItemType Directory
    }
    if ((Get-Item -LiteralPath $store).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'リンクは使用できません。' }
    if ($Action -eq 'Init' -and (Test-Path -LiteralPath $Config)) {
        throw '設定が既にあります。上書きしません。'
    }
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    & "$env:SystemRoot\System32\icacls.exe" $store '/inheritance:r' '/grant:r' ("*"+$sid+":(OI)(CI)F") '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE) { throw '復号鍵の保管先を保護できません。' }
    $file='restic_0.20.0_windows_amd64'
    if (-not (Test-Path -LiteralPath "$store\tool\$file.exe")) {
        $zip=Join-Path $store ($file+'.zip')
        $ProgressPreference='SilentlyContinue'
        [Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest "https://github.com/restic/restic/releases/download/v0.20.0/$file.zip" -OutFile $zip -UseBasicParsing
        if ((Get-FileHash -LiteralPath $zip).Hash -ne 'bba9061c3dce081701ab353ec8cb73a78be73b71a538aad560f2d1067602b7fe') {
            throw 'restic の配布ファイルのハッシュが一致しません。'
        }
        Expand-Archive -LiteralPath $zip -DestinationPath (Join-Path $store 'tool')
    }
    if ($Action -eq 'Init') {
        Invoke-Worker @('init','--repository',$Repository,'--mode',$Mode)
        Write-Warning 'この Windows ユーザーの TPM 鍵を使用します。故障に備え、保存先フォルダー全体を別媒体にも保管してください。'
    }
}

function Invoke-KeySetup {
    $created=$false
    $guard=[Threading.Mutex]::new($true,'Global\EdgeBoxPhysicalBackup',[ref]$created)
    if (!$created) { $guard.Dispose(); throw '別のバックアップ処理が実行中です。' }
    try {
        Initialize-Backup
        if ($Action -eq 'Init') { return }
        if ($Action -eq 'EmergencyRequest') {
            $result=Invoke-Worker @('request','--repository',$Repository) | ConvertFrom-Json
        } else {
            if (!$Response) { throw '提供元の応答ファイルを指定してください。' }
            $result=Invoke-Worker @('apply','--response',$Response) | ConvertFrom-Json
        }
        if ($result.repository_id -cnotmatch '\A[0-9a-f]{64}\z') { throw '保存先 ID を確認できません。' }
        Write-Host "保存先 ID  $($result.repository_id)" -ForegroundColor Cyan
        if ($Action -eq 'EmergencyRequest' -and !($result.reopened -is [bool] -and $result.reopened)) {
            if (!$result.request -or $result.target_id -cnotmatch '\A[0-9a-f]{64}\z') { throw '緊急復旧の申請情報を確認できません。' }
            Write-Host "申請ファイル  $($result.request)" -ForegroundColor Cyan
            Write-Host "この PC の TPM 公開鍵の指紋（SHA-256）  $($result.target_id)" -ForegroundColor Yellow
            Write-Host '申請ファイルだけを提供元へ渡してください。復旧先の機体と上記の指紋を、提供元の担当者が別経路で照合します。'
            Write-Host '応答を受け取ったら、この PC の同じ Windows ユーザーで「E → 2」を実行してください。'
            return
        }
        Write-Host 'この PC の TPM 鍵で保存先を開きました。復元前に、対象世代を確認してください。' -ForegroundColor Green
    } finally {
        $guard.ReleaseMutex()
        $guard.Dispose()
    }
}

function Test-BackupTime([datetime]$Now=[DateTime]::Now) {
    if ($Monthly -and (-not $ScheduledAt -or $Now.Day -ne 1)) {
        throw '月ごとのバックアップは毎月1日の指定時刻にのみ開始できます。'
    }
    if ($ScheduledAt) {
        $due=[DateTime]::ParseExact($ScheduledAt,'HH:mm',[Globalization.CultureInfo]::InvariantCulture).TimeOfDay
        $delay=($Now.TimeOfDay-$due).TotalMinutes
        if ($delay -lt 0 -or $delay -ge 5) { throw '予定時刻から5分以上経過したため中止しました。' }
    }
}
function Show-Inventory($Rows) {
    $Rows | Select-Object number,filesystem,@{N='容量 GiB';E={[Math]::Round($_.size/1GB,3)}},
        @{N='使用 GiB';E={if ($null -ne $_.used_bytes) {[Math]::Round($_.used_bytes/1GB,3)}else{'-'}}},
        @{N='省略 GiB';E={[Math]::Round($_.omitted/1GB,3)}} | Format-Table -AutoSize | Out-Host
    Write-Host ('使用量の合計 {0:N2} GiB（計測できる領域のみ）' -f (($Rows | Measure-Object used_bytes -Sum).Sum/1GB))
}

function Show-DatabaseCheck([string]$Id) {
    $options=@('verify','--snapshot',$Id)
    $record=Invoke-Worker $options | ConvertFrom-Json
    if ($record.digest -notmatch '^[0-9a-f]{64}$' -or !$record.files.event -or !$record.files.common) {
        throw 'DB退避の検証結果を確認できません。'
    }
    Write-Host ('検証成功    イベント DB {0} ファイル    コモン DB {1} ファイル    合計 {2:N2} MiB' -f $record.files.event,$record.files.common,($record.payload/1MB)) -ForegroundColor Green
    Write-Host "ファイル一覧と各内容の SHA-256  $($record.digest)"
}

function Invoke-EdgeBackup {
    if ($Action -in 'Init','EmergencyRequest','EmergencyApply') { Invoke-KeySetup; return }
    if ($Action -eq 'DbSetup') { Invoke-Worker @('setup'); return }
    if ($Action -eq 'DbVerify') { Show-DatabaseCheck $Snapshot; return }
    if ($Action -in 'List','DbList') { Invoke-Worker @('list'); return }
    if ($Action -eq 'Check') { Invoke-Worker @('check'); return }
    if ($Action -eq 'Verify') { $image=Get-VerifiedImage $Snapshot; Show-Inventory $image.header.partitions; return }
    $principal=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw '管理者として実行してください。' }
    Import-Module (Join-Path $PSScriptRoot 'vm-guard.psm1') -Force
    if ($Action -in 'PortableCandidates','PortableRestore','PortableBoot') {
        $localConfig=Get-Content -LiteralPath $Config -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($localConfig.KeyProtection -cne 'TPM2-Company-v1') {
            throw '「E → 1」で TPM 対応の保存先を登録してください。'
        }
        . (Join-Path $PSScriptRoot 'portable.ps1')
        Invoke-PortableRecovery
        return
    }
    if ($Action -in 'PrepareSwap','CancelSwap','Candidates','Restore','BootTest') {
        . (Join-Path $PSScriptRoot 'recovery.ps1')
        Invoke-Recovery
        return
    }
    Test-BackupTime
    $target=Get-BackupTarget -ProjectRoot $project
    Write-Host "Edge Box  VM $($target.VMName)  $($target.State)  ディスク $($target.DiskNumber)"
    $env:EDGEBOX_SOURCE=ConvertTo-Argument $target
    if ($Action -eq 'Inspect') {
        $rows=Invoke-Worker @('inspect') | ConvertFrom-Json
        Show-Inventory $rows
        Write-Host '稼働中の使用量は参考値です。ここでは停止や取得を行いません。'
        return
    }
    # Physical preflight also checks shared read-only access and GPT before stopping a running VM.
    Invoke-Worker @('preflight') | Out-Host
    if ($Action -in 'Preflight','DbPreflight') { return }
    if ($Action -notin 'Backup','DbBackup') { throw '処理を指定してください。' }
    if (Test-Path -LiteralPath "$store\exchange.json") { throw '交換準備中です。' }
    Test-BackupTime
    if ($database) { Write-Host 'DBの関連ファイルを検証しながら取得します。完了までウィンドウを閉じないでください。' }
    else { Write-Host "取得中の進捗は $store\progress.json に記録します。完了までウィンドウを閉じないでください。" }
    $operation = {
        param($offline)
        $env:EDGEBOX_SOURCE=ConvertTo-Argument $offline
        $env:EDGEBOX_CAPTURE_ID=[guid]::NewGuid().ToString('N')
        $id=Invoke-Worker @('capture')
        if ($id -cnotmatch '^[a-f0-9]{64}$') { throw '保存IDを確認できません。' }
        Write-Host "取得完了。保存ID $id"
        $id
    }
    $id=Invoke-BackupWindow -ProjectRoot $project -Target $target -AllowStop:$AllowStop -Operation $operation
    if ($database) {
        Show-DatabaseCheck $id
        $manifest=Get-Content -LiteralPath "$store\$id.json" -Raw -Encoding UTF8 | ConvertFrom-Json
        Write-Host ('今回の追加保存量 {0:N2} MiB' -f ($manifest.stored/1MB))
        return
    }
    $result=Get-VerifiedImage $id
    Show-Inventory $result.header.partitions
    $manifest=Get-Content -LiteralPath "$store\$id.json" -Raw -Encoding UTF8 | ConvertFrom-Json
    Write-Host ('今回の追加保存量 {0:N2} GiB' -f ($manifest.stored/1GB)) -ForegroundColor Green
}
try {
    Invoke-EdgeBackup
} catch {
    [Console]::Error.WriteLine(($_.Exception.Message+" ["+$_.InvocationInfo.ScriptLineNumber+"]"))
    exit 1
} finally {
    $env:EDGEBOX_CAPTURE_ID=$null
    $env:EDGEBOX_SOURCE=$null
    $env:EDGEBOX_SPARE=$null
    $env:EDGEBOX_WRITE_CONFIRM=$null
}
exit 0
