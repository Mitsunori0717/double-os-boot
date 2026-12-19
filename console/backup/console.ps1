#requires -Version 5.1
# Edge Box の物理バックアップ。各処理の対象照合と最終確認は共通の CLI に任せる。
[CmdletBinding()]
param([string]$RecoveryFolder,[switch]$CheckOnly)
$ErrorActionPreference = 'Stop'
$env:EDGEBOX_PROGRESS = '1'
$program = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$config = Join-Path $env:LOCALAPPDATA 'EdgeBoxBackup\config.json'

function Invoke-ConsoleAction([string]$Action, [string[]]$Options = @(), [string]$Settings = $config) {
    $file = if ($Action -in 'Status','Preview','Register','Remove','Protect') { 'schedule.ps1' } else { 'edge-backup.ps1' }
    $entry = Join-Path $PSScriptRoot $file
    & $program -NoProfile -ExecutionPolicy Bypass -File $entry -Action $Action -Config $Settings @Options
    if ($LASTEXITCODE -ne 0) { throw "処理を完了できませんでした ($Action / $LASTEXITCODE)。上のメッセージをご確認ください。" }
}

function Read-ConsoleInput([string]$Prompt) {
    $value = Read-Host $Prompt
    if ($null -eq $value) { throw '入力できません。' }
    return $value.Trim()
}

function Initialize-ConsoleBackup {
    if (Test-Path -LiteralPath $config) { throw '設定済みです。変更には「C」を使ってください。' }
    $defaultRepo = Join-Path $HOME 'EdgeBox-Backups'
    Write-Host "保存先の初期値  $defaultRepo" -ForegroundColor Cyan
    Write-Host '存在するフォルダーの中に、新しく作成する保存先フォルダー名を指定します。'
    Write-Host 'PC本体の故障に備えるには外付けSSDや別の機器を選んでください。'
    $repo = Read-ConsoleInput '保存先の絶対パス（Enter で初期値）'
    if (-not $repo) { $repo = $defaultRepo }
    if ($repo -notmatch '^(?:[a-z]:\\|\\\\[^\\]+\\[^\\]+)' -or $repo -match '["<>|*?\x00-\x1f]' -or
        $repo -match '^\\\\[?.]\\') { throw 'ドライブ文字または共有名から始まる絶対パスを指定してください。' }
    Write-Host '  1    使用領域を優先。判定できない区画は全領域を保存'
    Write-Host '  2    SSDの全領域を保存'
    $mode = switch (Read-ConsoleInput '保存方式（Enter で中止）') {
        '1' { 'Used' }
        '2' { 'Full' }
    }
    if (-not $mode) { return }
    Write-Host "  $mode   $repo" -ForegroundColor Cyan
    if ((Read-ConsoleInput '初期設定を作成する場合は Y') -eq 'Y') {
        Invoke-ConsoleAction Init @('-Repository',$repo,'-Mode',$mode)
    }
}

function Read-BackupConsent {
    Write-Host '  1    すでに停止しているときだけ取得'
    Write-Host '  2    稼働中なら正常停止し、取得後に起動し直す' -ForegroundColor Yellow
    Write-Host '       停止中は収集が途切れます。Windowsは終了しないでください。' -ForegroundColor Yellow
    return (Read-ConsoleInput '停止条件（Enter で中止）')
}

function Invoke-ConsoleBackup([switch]$DatabaseOnly) {
    if ($DatabaseOnly) {
        Write-Host '事前検査の後、イベント DB とコモン DB の関連ファイルを一緒に退避します。' -ForegroundColor Cyan
        $action,$confirm = 'DbBackup','DBBACKUP'
    } else {
        $action,$confirm = 'Backup','BACKUP'
    }
    $choice = Read-BackupConsent
    if ($choice -notin '1','2') { return }
    $parameters = @()
    if ($choice -eq '2') { $parameters += '-AllowStop' }
    if ((Read-ConsoleInput "今すぐ開始する場合は $confirm") -ne $confirm) { return }
    Invoke-ConsoleAction $action $parameters
}

function Invoke-ConsoleSnapshot([string]$Action) {
    $db = $Action -in 'DbVerify','DbExport'
    $listAction = if ($db) { 'DbList' } else { 'List' }
    $entries = @(Invoke-ConsoleAction $listAction)
    $ids = @()
    foreach ($line in $entries) {
        if ($line -match ' ([a-f0-9]{64})\s*$') {
            $ids += $Matches[1]
            Write-Host ("  [{0}] {1}" -f $ids.Count,$line) -ForegroundColor Cyan
        } else { Write-Host $line }
    }
    if (!$entries.Count) {
        if ($db) { Write-Host 'DB の退避世代がありません。先にこのメニューの 2 で退避してください。'; return }
        Write-Host '一覧に世代がない場合は、先に 4 でバックアップを作成してください。'
    }
    $id = Read-ConsoleInput '対象の番号または保存ID（64桁、Enter で中止）'
    if (-not $id) { return }
    if ($id -match '^[1-9][0-9]{0,5}$' -and [int]$id -le $ids.Count) {
        $id = $ids[[int]$id - 1]
        Write-Host ("選択した世代  "+$id) -ForegroundColor Cyan
    }
    if ($id -notmatch '^[a-f0-9]{64}$') { throw '世代IDを省略せず入力してください。' }
    $parameters = @('-Snapshot',$id.ToLowerInvariant())
    if ($Action -eq 'DbExport') {
        Write-Host 'イベント DB とコモン DB の関連ファイルを暗号化せずに TAR にまとめます。' -ForegroundColor Yellow
        Write-Host 'アクセスを制限したローカルフォルダーに保存してください。実機には書き戻しません。' -ForegroundColor Yellow
        $tar = Read-ConsoleInput '新しい TAR ファイルの絶対パス（ファイル名を含む、Enter で中止）'
        if (!$tar) { return }
        if ($tar -notmatch '^[a-z]:\\[^"<>|*?:/\x00-\x1f]+$' -or $tar -match '[.\\]$' -or
            [IO.Path]::GetFullPath($tar) -cne $tar -or
            [IO.Path]::GetFileName($tar) -match '^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)') {
            throw 'ローカルの絶対パスに新しいファイル名を指定してください。'
        }
        if (!(Test-Path -LiteralPath ([IO.Path]::GetDirectoryName($tar)) -PathType Container)) {
            throw '保存先フォルダーが見つかりません。'
        }
        if (Test-Path -LiteralPath $tar) { throw '保存先に同名のファイルまたはフォルダーがあります。上書きしません。' }
        Write-Host "非暗号化 TAR の保存先  $tar" -ForegroundColor Yellow
        if ((Read-ConsoleInput '書き出す場合は DBEXPORT') -ne 'DBEXPORT') { return }
        $parameters += @('-OutputTar',$tar)
    }
    if ($Action -eq 'TransferExport') {
        Write-Host 'PCの故障に備え、別媒体に新しく作成するフォルダーを指定してください。'
        Write-Host '移行用パスフレーズは別に保管してください。英字・数字・記号を含む半角16文字以上です。'
        $path=Read-ConsoleInput '新規フォルダーの絶対パス（Enter で中止）'
        if (!$path -or (Read-ConsoleInput 'コピーと全量照合を始める場合は COPY') -cne 'COPY') { return }
        $parameters+=@('-Repository',$path)
    }
    if ($Action -eq 'PrepareSwap') {
        Write-Host '元の EdgeBox を正常停止し、自動起動を保留して元 SSD の接続登録を外します。' -ForegroundColor Yellow
        Write-Host 'ディスク交換前の中止には「B」を使えます。' -ForegroundColor Yellow
        if ((Read-ConsoleInput '交換を準備する場合は SWAP') -ne 'SWAP') { return }
    }
    if ($Action -in 'Restore','PortableRestore') {
        if ($Action -eq 'Restore') { Invoke-ConsoleAction Candidates $parameters }
        else { Write-Host '移行メニュー 3 で確認した別 PC の予備 SSD のみを指定します。' }
        Write-Host '復元先のSSDは全内容が消えます。予備SSDの容量とシリアル番号を確認してください。' -ForegroundColor Red
        $disk = Read-ConsoleInput '予備SSDのディスク番号（Enter で中止）'
        if (-not $disk) { return }
        if ($disk -notmatch '^(0|[1-9][0-9]{0,8})$') { throw 'ディスク番号が正しくありません。' }
        if ((Read-ConsoleInput "ディスク $disk への復元確認に進む場合は RESTORE") -ne 'RESTORE') { return }
        $parameters += @('-DiskNumber',$disk)
    }
    Invoke-ConsoleAction $Action $parameters
}

function Set-ConsoleSchedule([switch]$DatabaseOnly) {
    Invoke-ConsoleAction Status
    if ($DatabaseOnly) { Write-Host '新規予約の対象    イベント DB とコモン DB の関連ファイル' -ForegroundColor Cyan }
    else { Write-Host '新規予約の対象    物理 SSD' -ForegroundColor Cyan }
    Write-Host '予約は SSD と DB で共通の 1 件です。切り替える場合は、現在の予約を先に解除してください。' -ForegroundColor Yellow
    Write-Host '  1    新規登録     2    解除     3    配置先の権限を保護     Enter    戻る'
    $action = Read-ConsoleInput '定期予約'
    if ($action -eq '2') {
        if ((Read-ConsoleInput '予約を解除する場合は REMOVE') -eq 'REMOVE') { Invoke-ConsoleAction Remove }
        return
    }
    if ($action -eq '3') {
        Write-Host 'プロジェクト全体のアクセス権に影響します。他の一般ユーザーからの変更を制限する場合だけ使用します。' -ForegroundColor Yellow
        Invoke-ConsoleAction Protect
        return
    }
    if ($action -ne '1') { return }
    Write-Host '現在の管理者がサインイン中で、AC電源使用時のみ開始します。' -ForegroundColor Yellow
    Write-Host '  1 月    2 火    3 水    4 木    5 金    6 土    7 日    8 毎日    9 毎月1日'
    $days = 'Monday','Tuesday','Wednesday','Thursday','Friday','Saturday','Sunday','Daily','Monthly'
    $selection = Read-ConsoleInput '実行日（Enter で中止）'
    if ($selection -notmatch '^[1-9]$') { return }
    $at = Read-ConsoleInput '開始時刻（24時間制 HH:mm、Enter で中止）'
    if (-not $at) { return }
    if ($at -notmatch '^([01][0-9]|2[0-3]):[0-5][0-9]$') { throw '時刻は 02:00 の形式で入力してください。' }
    $choice = Read-BackupConsent
    if ($choice -notin '1','2') { return }
    $parameters = @('-Day',$days[[int]$selection-1],'-At',$at)
    if ($choice -eq '2') { $parameters += '-AllowStop' }
    if ($DatabaseOnly) { $parameters += '-DatabaseOnly' }
    Invoke-ConsoleAction Preview $parameters
    if ((Read-ConsoleInput 'この内容で登録する場合は APPLY') -eq 'APPLY') {
        Invoke-ConsoleAction Register $parameters
    }
}

function Start-DatabaseMenu {
    while ($true) {
        Write-Host ''
        Write-Host '  Edge Box    |    イベント DB・コモン DB の個別退避' -ForegroundColor Cyan
        Write-Host '  ------------------------------------------------------------' -ForegroundColor DarkGray
        Write-Host '  2 つの DB の関連ファイルを一緒に保存します。'
        Write-Host '  アプリの復元は保証されません。起動環境を含む復旧には SSD のバックアップも必要です。' -ForegroundColor Yellow
        Write-Host ''
        Write-Host '  1    読み取り用ライブラリの準備（初回）'
        Write-Host '  2    今すぐ DB を退避' -ForegroundColor Green
        Write-Host '  3    DB の世代一覧         4    1 世代を検証'
        Write-Host '  5    非暗号化 TAR に書き出し（実機への書き戻しなし）' -ForegroundColor Yellow
        Write-Host '  6    DB の定期予約を確認・登録・解除（SSD と共通の 1 件）'
        Write-Host '  Q    前のメニューに戻る'
        $choice = Read-ConsoleInput 'DB メニュー（Enter で戻る）'
        try {
            switch ($choice) {
                '1' {
                    if ((Read-ConsoleInput '読み取り用ライブラリを準備する場合は Y') -eq 'Y') {
                        Invoke-ConsoleAction DbSetup
                    }
                }
                '2' { Invoke-ConsoleBackup -DatabaseOnly }
                '3' { Invoke-ConsoleAction DbList }
                '4' { Invoke-ConsoleSnapshot DbVerify }
                '5' { Invoke-ConsoleSnapshot DbExport }
                '6' { Set-ConsoleSchedule -DatabaseOnly }
                'Q' { return }
                '' { return }
                default { continue }
            }
        } catch { Write-Host $_.Exception.Message -ForegroundColor Red }
        $null = Read-ConsoleInput 'Enter で DB メニューに戻る'
    }
}

function Start-PortableMenu {
    while ($true) {
        Write-Host ''
        Write-Host '  Edge Box    |    PC故障に備えた移行と隔離復旧' -ForegroundColor Cyan
        Write-Host '  元の PC で準備'
        Write-Host '  1    物理バックアップ1世代を別の媒体へ暗号化してコピー'
        Write-Host '  元の PC が使えないとき、新しい PC で実施'
        Write-Host '  2    移行用コピーを読み込む（未設定の PC 専用）'
        Write-Host '  3    復元先 PC と空の予備SSDを確認'
        Write-Host '  4    予備SSDへ復元・全量照合'
        Write-Host '  5    隔離して起動試験'
        Write-Host '  元の機器と同時に動かさないでください。認証の可否は試験画面で確認します。' -ForegroundColor Yellow
        Write-Host '  固定 MAC のネットワークアダプターが 1 つなら、未接続で設定を引き継ぎます。'
        $choice=Read-ConsoleInput '移行メニュー（Enter または Q で戻る）'
        if (!$choice -or $choice -eq 'Q') { return }
        try {
            switch ($choice) {
                '1' { Invoke-ConsoleSnapshot TransferExport }
                '2' {
                    if (Test-Path -LiteralPath $config) { throw '既に設定済みです。既存の鍵や設定は上書きしません。' }
                    Write-Host '移行用コピーを読み戻し、現在の Windows ユーザー専用の設定と復号鍵を作成します。'
                    Write-Host '初回は restic の取得にインターネット接続が必要です。移行媒体は試験終了まで接続してください。'
                    $path=Read-ConsoleInput '移行用フォルダーの絶対パス（Enter で中止）'
                    if ($path -and (Read-ConsoleInput '受け取る場合は IMPORT') -ceq 'IMPORT') {
                        Invoke-ConsoleAction TransferImport @('-Repository',$path)
                    }
                }
                '3' { Invoke-ConsoleSnapshot PortableCandidates }
                '4' { Invoke-ConsoleSnapshot PortableRestore }
                '5' {
                    Write-Host '元の PC が停止し、同時に使われないことを確認してください。' -ForegroundColor Yellow
                    if ((Read-ConsoleInput '起動試験に進む場合は TEST') -ceq 'TEST') { Invoke-ConsoleAction PortableBoot }
                }
                default { continue }
            }
        } catch { Write-Host $_.Exception.Message -ForegroundColor Red }
        $null=Read-ConsoleInput 'Enter で移行メニューに戻る'
    }
}

function Get-ConsoleSpacePolicy($Settings) {
    $property = $Settings.PSObject.Properties['SpacePolicy']
    if ($null -eq $property) { return 'Strict' }
    if ($property.Name -ceq 'SpacePolicy' -and $property.Value -is [string] -and
        $property.Value -cin 'Adaptive','Strict') { return $property.Value }
    return '設定値が無効です。C → 6 で変更してください。'
}

function Edit-ConsoleSettings {
    $file = Get-Item -LiteralPath $config
    if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw '通常の設定ファイルだけ編集できます。'
    }
    $original = [IO.File]::ReadAllText($config)
    $settings = $original | ConvertFrom-Json
    $fields = @(
        @('Mode','保存方式  Used / Full'),
        @('Compression','圧縮  auto / fastest / better / max'),
        @('Threads','処理スレッド数  1～16',1,16),
        @('ReserveGiB','確保する空き容量  10～4096 GiB',10,4096),
        @('MaxMinutes','取得時間の上限  5～1440分',5,1440),
        @('SpacePolicy','空き容量の確認方式  Adaptive / Strict')
    )
    Write-Host "設定ファイル  $config" -ForegroundColor Cyan
    for ($i=0; $i -lt $fields.Count; $i++) {
        $key = $fields[$i][0]
        $currentValue = if ($key -eq 'SpacePolicy') { Get-ConsoleSpacePolicy $settings } else { $settings.$key }
        if ($null -eq $currentValue) { throw "設定ファイルに $key がありません。" }
        Write-Host ('  {0}    {1,-18} {2}' -f ($i+1),$key,$currentValue)
    }
    Write-Host '  Adaptive は使用量と過去の実績から必要な空き容量を見積もります。'
    Write-Host '  物理の Strict と Full は SSD の全容量、DB の Strict はファイル容量が基準です。'
    Write-Host '  どちらもバックアップ中の空き容量を監視します。'
    $edit = Read-ConsoleInput '変更する番号（Enter で戻る）'
    if ($edit -notmatch '^[1-6]$') { return }
    $field = $fields[[int]$edit-1]
    $key = $field[0]
    $value = Read-ConsoleInput ($field[1]+'（Enter で中止）')
    if (-not $value) { return }
    if ($key -eq 'Mode') {
        if ($value -cnotin 'Used','Full') { throw 'Used または Full を指定してください。' }
    } elseif ($key -eq 'Compression') {
        if ($value -cnotin 'auto','fastest','better','max') { throw '圧縮方式が正しくありません。' }
    } elseif ($key -eq 'SpacePolicy') {
        if ($value -cnotin 'Adaptive','Strict') { throw 'Adaptive または Strict を指定してください。' }
    } else {
        if ($value -notmatch '^[0-9]{1,4}$' -or [int]$value -lt $field[2] -or [int]$value -gt $field[3]) {
            throw '指定した値が範囲外です。'
        }
        $value = [int]$value
    }
    if ((Read-ConsoleInput "$key を $value に変更する場合は SAVE") -ne 'SAVE') { return }
    if ($key -eq 'SpacePolicy') {
        $settings | Add-Member -NotePropertyName SpacePolicy -NotePropertyValue $value -Force
    } else {
        $settings.$key = $value
    }
    $temp = $config + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temp, ($settings | ConvertTo-Json -Depth 32), [Text.UTF8Encoding]::new($false))
        if ([IO.File]::ReadAllText($config) -cne $original) { throw '編集中に設定が変わりました。やり直してください。' }
        [IO.File]::Replace($temp, $config, [Management.Automation.Language.NullString]::Value)
    } finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
    Write-Host '設定を保存しました。次回の実行から適用します。' -ForegroundColor Green
}

function Show-BackupMenu {
    Write-Host ''
    Write-Host '  Edge Box    |    物理SSD バックアップ' -ForegroundColor Cyan
    Write-Host '  ------------------------------------------------------------' -ForegroundColor DarkGray
    if (Test-Path -LiteralPath $config -PathType Leaf) {
        Write-Host "  設定  $config" -ForegroundColor Gray
        $current=Get-Content -LiteralPath $config -Raw -Encoding UTF8 | ConvertFrom-Json
        Write-Host "  保存  $($current.Repository)    $($current.Mode) / $($current.Compression)" -ForegroundColor Gray
        Write-Host "  空き容量の確認方式  $(Get-ConsoleSpacePolicy $current)" -ForegroundColor Gray
        Write-Host '  復号鍵 repository.key は設定ファイルと同じ場所にあります。別媒体にも保管してください。' -ForegroundColor Yellow
    } else {
        Write-Host '  未設定    新規の保存先は「1」、復旧フォルダーを開くには「R → 2」です。' -ForegroundColor Yellow
    }
    Write-Host ''
    Write-Host '  1    初期設定              2    SSDの使用量と形式を調査'
    Write-Host '  3    事前検査              4    今すぐバックアップ' -ForegroundColor Green
    Write-Host '  5    世代一覧              6    1世代を検証'
    Write-Host '  V    保管先の全データを検証'
    Write-Host '  R    復旧フォルダーを作る・開く    構築済みの新 PC に復元' -ForegroundColor Green
    Write-Host '  P    従来の移行用コピー・EdgeBox 未構築の別 PC で隔離試験' -ForegroundColor Cyan
    Write-Host '  D    イベント DB・コモン DB の個別退避、検証、書き出し、予約' -ForegroundColor Cyan
    Write-Host ''
    Write-Host '  復旧    元のSSDと予備SSDを取り違えないようにしてください。' -ForegroundColor Yellow
    Write-Host '  7    交換準備              8    予備SSDの候補を確認'
    Write-Host '  9    予備SSDへ復元         A    隔離環境で起動試験' -ForegroundColor Yellow
    Write-Host '  B    交換前の中止と復帰'
    Write-Host ''
    Write-Host '  C    設定を表示・編集      T    定期予約の確認・登録・解除'
    Write-Host '  Q    終了'
    Write-Host ''
}

function Start-BackupMenu {
    while ($true) {
        Show-BackupMenu
        $choice = Read-ConsoleInput 'メニュー'
        try {
            if ($choice -eq 'R') { Start-RecoveryFolderMenu; continue }
            if ($choice -eq 'P') { Start-PortableMenu; continue }
            if ($choice -eq 'D') { Start-DatabaseMenu; continue }
            switch ($choice) {
                '1' { Initialize-ConsoleBackup }
                '2' { Invoke-ConsoleAction Inspect }
                '3' { Invoke-ConsoleAction Preflight }
                '4' { Invoke-ConsoleBackup }
                '5' { Invoke-ConsoleAction List }
                '6' { Invoke-ConsoleSnapshot Verify }
                'V' {
                    Write-Host '保管先の全データを読み戻すため、時間がかかります。' -ForegroundColor Yellow
                    if ((Read-ConsoleInput '検証する場合は Y') -eq 'Y') { Invoke-ConsoleAction Check }
                }
                '7' { Invoke-ConsoleSnapshot PrepareSwap }
                '8' { Invoke-ConsoleSnapshot Candidates }
                '9' { Invoke-ConsoleSnapshot Restore }
                'A' {
                    Write-Host '復元したSSDを隔離環境で起動します。起動中はSSDに書き込みが発生します。' -ForegroundColor Yellow
                    if ((Read-ConsoleInput '起動試験に進む場合は TEST') -eq 'TEST') { Invoke-ConsoleAction BootTest }
                }
                'B' {
                    Write-Host '元SSDの識別情報を確認し、元の EdgeBox へ接続を戻します。' -ForegroundColor Yellow
                    if ((Read-ConsoleInput '交換準備を中止する場合は CANCEL') -eq 'CANCEL') { Invoke-ConsoleAction CancelSwap }
                }
                'C' { Edit-ConsoleSettings }
                'T' { Set-ConsoleSchedule }
                'Q' { return }
                default { continue }
            }
        } catch { Write-Host $_.Exception.Message -ForegroundColor Red }
        $null = Read-ConsoleInput 'Enter でメニューに戻る'
    }
}

. (Join-Path $PSScriptRoot 'folder.ps1')
if ($CheckOnly) {
    $code=0
    try { Test-RecoveryFolderTarget $RecoveryFolder }
    catch {
        Write-Host $_.Exception.Message -ForegroundColor Red
        $code=1
    }
    $null=Read-ConsoleInput '確認専用の画面です。Enter で閉じる'
    exit $code
}
if ($RecoveryFolder) {
    try { Open-RecoveryFolder $RecoveryFolder }
    catch {
        Write-Host $_.Exception.Message -ForegroundColor Red
        $null = Read-ConsoleInput 'Enter で閉じる'
        exit 1
    }
} else {
    Start-BackupMenu
}
