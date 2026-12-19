#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Init','Inspect','Preflight','Backup','List','Verify','Check','PrepareSwap','CancelSwap','Candidates','Restore','BootTest',
        'DbSetup','DbPreflight','DbBackup','DbList','DbVerify','DbExport',
        'TransferExport','TransferImport','PortableCandidates','PortableRestore','PortableBoot',
        'PreparedCandidates','PreparedRestore','PreparedBoot','PreparedReconnect')]
    [string]$Action='Inspect',
    [string]$Config=(Join-Path $env:LOCALAPPDATA 'EdgeBoxBackup\config.json'),
    [string]$Repository=(Join-Path $HOME 'EdgeBox-Backups'),
    [ValidateSet('Used','Full')][string]$Mode='Used',
    [ValidatePattern('\A[0-9a-f]{64}\z')][string]$Snapshot,
    [ValidateRange(0,2147483647)][int]$DiskNumber,
    [string]$OutputTar,
    [switch]$AllowStop,
    [ValidatePattern('\A(?:[01][0-9]|2[0-3]):[0-5][0-9]\z')][string]$ScheduledAt,
    [switch]$Monthly
)
$ErrorActionPreference='Stop'
$diskSelected=$PSBoundParameters.ContainsKey('DiskNumber')
$script:FitCachePath=$null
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
function Test-PreparedBoundary($Disk) {
    if ($Action -notin 'PreparedCandidates','PreparedRestore' -or
        !$Disk.IsOffline -or !$Disk.Ready -or !$localConfig.FolderImage.snapshot) {
        throw '手順 04 の専用 SSD を確認できません。'
    }
    $previous=$env:EDGEBOX_SPARE
    try {
        $env:EDGEBOX_SPARE=ConvertTo-Argument $Disk
        if (!$Disk.PSObject.Properties['MbrSignature']) {
            $result=Invoke-Worker @('check-raw','--snapshot',$localConfig.FolderImage.snapshot) | ConvertFrom-Json
            if ($result.emptyRaw -isnot [bool] -or !$result.emptyRaw -or $null -eq $result.number -or
                $result.number -ne $Disk.Number) { throw '未初期化 SSD の確認結果が一致しません。' }
            Write-Host '未初期化 SSD の先頭・末尾を読み取り確認しました。' -ForegroundColor Green
            return
        }
        $result=Invoke-Worker @('check-mbr','--snapshot',$localConfig.FolderImage.snapshot) | ConvertFrom-Json
        if ($result.emptyMbr -isnot [bool] -or !$result.emptyMbr -or $null -eq $result.number -or
            $result.number -ne $Disk.Number -or $result.signature -ne $Disk.MbrSignature -or
            $result.code -isnot [string] -or $result.code -cnotin 'zero','windows' -or
            ($Disk.PSObject.Properties['MbrCode'] -and $Disk.MbrCode -cne $result.code)) {
            throw 'MBR の確認結果が一致しません。'
        }
        if (!$Disk.PSObject.Properties['MbrCode']) { $Disk | Add-Member -NotePropertyName MbrCode -NotePropertyValue $result.code }
        if ($result.code -ceq 'windows') { Write-Host 'Windows 標準の MBR 起動コード 440 バイトと完全一致しました。' }
        Write-Host '空の MBR の署名と SSD の先頭・末尾を読み取り確認しました。' -ForegroundColor Green
    } finally { $env:EDGEBOX_SPARE=$previous }
}
function Get-VerifiedImage([string]$Id) {
    if ($Id -cnotmatch '\A[0-9a-f]{64}\z') { throw '一覧で確認した64桁の保存IDを指定してください。' }
    Write-Host "全データを読み戻しています。保存ID $Id"
    $verified = Invoke-Worker @('verify','--snapshot',$Id) | ConvertFrom-Json
    if (!$verified.digest -or !$verified.header.source.DiskGuid) { throw '検証記録が不正です。' }
    Write-Host "整合性を確認しました。SHA-256 $($verified.digest)" -ForegroundColor Green
    $nics=@($verified.header.source.Networks | Where-Object { $_ })
    if ($Action -eq 'PreparedReconnect') {
        Write-Host '元の PC を停止したまま、隔離試験後の新しい EdgeBox と接続先を確認します。'
    } elseif ($Action -like 'Prepared*') {
        Write-Host '新しい PC で構築した EdgeBox のネットワークアダプターを使います。復元・起動試験では LAN に接続しません。'
    } elseif ($Action -eq 'Verify') {
        Write-Host ('保存時の論理セクターサイズ  {0} バイト' -f $verified.header.source.LogicalSectorSize)
    } elseif ($nics.Count -eq 1 -and $nics[0].DynamicMacAddressEnabled -eq $false -and $nics[0].MacAddress -match '^[0-9A-F]{12}$') {
        Write-Host '固定 MAC のネットワークアダプターが 1 つ保存されています。隔離起動の際に未接続で引き継ぎます。'
    } else { Write-Warning '固定 MAC のネットワークアダプターが 1 つだけあることを確認できません。機器認証の条件を確認してください。' }
    $verified
}
function Initialize-Backup {
    if (-not (Test-Path -LiteralPath $store)) {
        $null=New-Item -Path $store -ItemType Directory
    }
    if ((Get-Item -LiteralPath $store).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'リンクは使用できません。' }
    if ((Test-Path -LiteralPath $Config) -or (Test-Path -LiteralPath (Join-Path $store 'repository.key'))) {
        throw '設定または復号鍵が既にあります。上書きしません。'
    }
    if ((Split-Path $store -Leaf) -ne 'EdgeBoxBackup') { throw '初期化先には専用の EdgeBoxBackup フォルダーを使用してください。' }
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
    if ($Action -eq 'TransferImport') { return }
    Invoke-Worker @('init','--repository',$Repository,'--mode',$Mode)
    Write-Warning "復号鍵 $store\repository.key と設定をPC外の安全な場所にも保管してください。"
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

function Assert-PrivateTarPath {
    if ($OutputTar -notmatch '^[a-z]:\\[^:"<>|*?/\x00-\x1f]+\.tar$' -or
        [IO.Path]::GetFullPath($OutputTar) -cne $OutputTar -or (Test-Path -LiteralPath $OutputTar) -or
        [IO.DriveInfo]::new($OutputTar.Substring(0,3)).DriveType -ne 'Fixed') {
        throw 'ローカルの固定ディスク上で未使用の .tar ファイル名を指定してください。'
    }
    $dir=Get-Item -LiteralPath (Split-Path $OutputTar -Parent) -Force
    $who=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $acl=Get-Acl -LiteralPath $dir.FullName
    $trusted=@('S-1-5-18','S-1-5-32-544',$who)
    if (!$dir.PSIsContainer -or $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted) {
        throw '書き出し先の所有者を確認してください。'
    }
    foreach ($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -notin $trusted -and
            ($rule.InheritanceFlags -band [Security.AccessControl.InheritanceFlags]::ObjectInherit)) {
            throw 'TAR の書き出し先は自分・管理者・SYSTEM のみに制限したフォルダーを指定してください。'
        }
    }
    while ($dir) {
        if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'リンクは使用できません。' }
        $dir=$dir.Parent
    }
}
function Show-DatabaseCheck([string]$Id) {
    $options=@('verify','--snapshot',$Id)
    if ($Action -eq 'DbExport') {
        Assert-PrivateTarPath
        $options=@('export','--snapshot',$Id,'--output',$OutputTar)
    }
    $record=Invoke-Worker $options | ConvertFrom-Json
    if ($record.digest -notmatch '^[0-9a-f]{64}$' -or !$record.files.event -or !$record.files.common) {
        throw 'DB退避の検証結果を確認できません。'
    }
    Write-Host ('検証成功    イベント DB {0} ファイル    コモン DB {1} ファイル    合計 {2:N2} MiB' -f $record.files.event,$record.files.common,($record.payload/1MB)) -ForegroundColor Green
    Write-Host "ファイル一覧と各内容の SHA-256  $($record.digest)"
    if ($Action -eq 'DbExport') { Write-Host "非暗号化 TAR を保存しました。$OutputTar" }
}

function Invoke-EdgeBackup {
    if ($Action -in 'TransferExport','TransferImport') {
        $params=@('export','--snapshot',$Snapshot)
        if ($Action -eq 'TransferImport') {
            Initialize-Backup
            $params=@('import')
        }
        $script:worker=Join-Path $PSScriptRoot 'transfer.py'
        $result=Invoke-Worker ($params+@('--repository',$Repository)) | ConvertFrom-Json
        if ($result.snapshot -notmatch '^[0-9a-f]{64}$' -or !$result.digest) { throw '移行結果を確認できません。' }
        Write-Host "移行用データの照合完了。保存ID $($result.snapshot)" -ForegroundColor Green
        Write-Host "SHA-256  $($result.digest)"
        return
    }
    if ($Action -eq 'DbSetup') { Invoke-Worker @('setup'); return }
    if ($Action -in 'DbVerify','DbExport') { Show-DatabaseCheck $Snapshot; return }
    if ($Action -eq 'Init') { Initialize-Backup; return }
    if ($Action -in 'List','DbList') { Invoke-Worker @('list'); return }
    if ($Action -eq 'Check') { Invoke-Worker @('check'); return }
    if ($Action -eq 'Verify') { $image=Get-VerifiedImage $Snapshot; Show-Inventory $image.header.partitions; return }
    $principal=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw '管理者として実行してください。' }
    Import-Module (Join-Path $PSScriptRoot 'vm-guard.psm1') -Force
    if ($Action -in 'PreparedCandidates','PreparedRestore','PreparedBoot','PreparedReconnect') {
        . (Join-Path $PSScriptRoot 'portable.ps1')
        $localConfig=Get-Content -LiteralPath $Config -Raw -Encoding UTF8 | ConvertFrom-Json
        if (!$localConfig.FolderImage -or $localConfig.RepositoryId -cnotmatch '\A[0-9a-f]{64}\z' -or
            $store -ne (Join-Path $env:LOCALAPPDATA ('EdgeBoxFolderRestore\'+$localConfig.RepositoryId)) -or
            ($Snapshot -and $localConfig.FolderImage.snapshot -cne $Snapshot)) {
            throw '構築済みの EdgeBox への復元は、復旧フォルダーを開いて実行してください。'
        }
        . (Join-Path $PSScriptRoot 'growth.ps1')
        . (Join-Path $PSScriptRoot 'prepared.ps1')
        Invoke-PreparedRecovery
        return
    }
    if ($Action -in 'PortableCandidates','PortableRestore','PortableBoot') {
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
    Write-Host "EdgeBox  登録名 $($target.VMName)  $($target.State)  ディスク $($target.DiskNumber)"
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
    $env:EDGEBOX_FIT_TOKEN=$null
    if ($script:FitCachePath) {
        try { [IO.File]::Delete($script:FitCachePath) }
        catch { Write-Warning "暗号化済みの作業用ファイルが残っています。$script:FitCachePath" }
    }
    $env:EDGEBOX_CAPTURE_ID=$null
    $env:EDGEBOX_SOURCE=$null
    $env:EDGEBOX_SPARE=$null
    $env:EDGEBOX_WRITE_CONFIRM=$null
}
exit 0
