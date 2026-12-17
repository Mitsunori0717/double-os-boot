#requires -Version 5.1
# R と restore.cmd が共用する復旧画面。復旧媒体にある PowerShell や Python は読み込まない。
function Invoke-FolderTool([ValidateSet('bundle_export.py','bundle_import.py')][string]$Name, [string[]]$Options) {
    $python = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (!$python -or $python.Source -like '*\WindowsApps\python.exe') {
        throw '64 ビット版 Python 3.11 以降をインストールしてください。'
    }
    & $python.Source -I -B -c 'import sys;sys.exit(0 if sys.version_info >= (3,11) and sys.maxsize > 2**32 else 1)'
    if ($LASTEXITCODE) { throw '64 ビット版 Python 3.11 以降が必要です。' }
    $result = & $python.Source -I -B (Join-Path $PSScriptRoot $Name) @Options
    if ($LASTEXITCODE -ne 0 -or !$result) { throw '処理を中止しました。上のメッセージをご確認ください。' }
    # The tools emit ASCII JSON, including escaped Unicode paths on Japanese Windows.
    $result | ConvertFrom-Json -ErrorAction Stop
}

function Select-RecoveryDirectory([string]$Prompt) {
    Write-Host $Prompt -ForegroundColor Cyan
    $choice = (Read-ConsoleInput 'フォルダーのパスを貼り付け、または Enter で参照（Q で戻る）').Trim('"')
    if ($choice -eq 'Q') { return }
    if (!$choice) {
        Add-Type -AssemblyName System.Windows.Forms
        $dialog = [Windows.Forms.FolderBrowserDialog]::new()
        try {
            $dialog.Description = $Prompt
            $dialog.ShowNewFolderButton = $false
            if ($dialog.ShowDialog() -ne 'OK') { return }
            $choice = $dialog.SelectedPath
        } finally { $dialog.Dispose() }
    }
    if ($choice -notmatch '^[a-z]:\\' -or $choice -match '["<>|*?\x00-\x1f]' -or
        !(Test-Path -LiteralPath $choice -PathType Container)) { throw 'ローカルドライブ上のフォルダーを指定してください。' }
    [IO.Path]::GetFullPath($choice)
}

function New-RecoveryFolder {
    if (!(Test-Path -LiteralPath $config -PathType Leaf)) { throw 'この PC には物理バックアップの設定がありません。' }
    Write-Host '  保存日時（現地時刻）     方式     元の SSD 容量         保存 ID の先頭' -ForegroundColor Cyan
    $rows = Invoke-FolderTool 'bundle_export.py' @('list','--config',$config)
    if (!$rows) { throw '検証済みの物理バックアップがありません。「4」で取得し「6」で検証してください。' }
    $rows = @($rows)
    for ($i = 0; $i -lt $rows.Count; $i++) {
        $row = $rows[$i]
        $time = ([DateTimeOffset]::Parse($row.utc)).ToLocalTime()
        $size = if ($row.size) { '{0:N0} B' -f $row.size } else { '検証時に確認' }
        Write-Host ('{0,2}  {1:yyyy/MM/dd HH:mm:ss}   {2,-5}  {3,19}   {4}' -f ($i+1),$time,$row.mode,$size,$row.snapshot.Substring(0,12))
    }
    $number = Read-ConsoleInput '持ち出す世代の番号（Enter で中止）'
    if (!$number) { return }
    if ($number -notmatch '^[1-9]\d{0,6}$' -or [int]$number -gt $rows.Count) { throw '一覧の番号を選んでください。' }
    $sid = $rows[([int]$number-1)].snapshot
    $parent = Select-RecoveryDirectory '復旧フォルダーを新規作成する場所を選択（NTFS）'
    if (!$parent) { return }
    $out = Join-Path $parent ('EdgeBox-Recovery-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Write-Host "  保存先  $out" -ForegroundColor Cyan
    Write-Host ('  空き {0:N2} GiB    圧縮済みの 1 世代分が必要です。差分だけの容量では足りません。' -f ([IO.DriveInfo]::new($out.Substring(0,3)).AvailableFreeSpace/1GB))
    Write-Warning '復旧コードを同梱します。フォルダーを読める人は内容を復号できます。コピー先のアクセス権にも注意してください。'
    if ((Read-ConsoleInput '復旧フォルダーを作成する場合は CREATE') -cne 'CREATE') { return }
    Write-Host '独立した保管先へコピーし、元とコピーを全量照合中です。完了するまで取り外さないでください。'
    $made = Invoke-FolderTool 'bundle_export.py' @('create','--config',$config,'--snapshot',$sid,'--folder',$out)
    if ($made.verified -ne $true -or $made.sourceSnapshot -cne $sid -or
        !(Test-Path -LiteralPath (Join-Path $out 'restore.cmd') -PathType Leaf)) { throw '作成完了を確認できません。' }
    Write-Host "照合完了    $out" -ForegroundColor Green
    Write-Host "SHA-256    $($made.digest)"
    Write-Host 'フォルダーを丸ごと新 PC に移し、VM の構築後に restore.cmd をダブルクリックします。'
}

function Start-FolderSession($Info) {
    Write-Host '復旧コードと保存先を照合しています。' -ForegroundColor Cyan
    $session = Invoke-FolderTool 'bundle_import.py' @('stage','--folder',$Info.folder,
        '--repository-id',$Info.repositoryId,'--snapshot',$Info.snapshot,'--digest',$Info.digest)
    if (!$session.config -or $session.snapshot -cne $Info.snapshot) { throw '復旧用の設定を照合できません。' }
    $session.config
}

# Standalone check. Never fall through to the restore menu, even on failure.
function Test-RecoveryFolderTarget([string]$Folder) {
    Write-Host 'Edge Box  |  復元先の確認専用（復元メニュー 2）' -ForegroundColor Cyan
    if (!$Folder) {
        $desktop=[Environment]::GetFolderPath('DesktopDirectory')
        $choices=@(Get-ChildItem -LiteralPath $desktop -Directory -Filter 'EdgeBox-Recovery-*' -ErrorAction Stop |
            Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'Verified.json') -PathType Leaf })
        if ($choices.Count -eq 1) { $Folder=$choices[0].FullName }
        else { $Folder=Select-RecoveryDirectory '確認する復旧フォルダーを選んでください。' }
    }
    if (!$Folder) { throw '確認を中止しました。' }
    $info=Invoke-FolderTool 'bundle_import.py' @('preview','--folder',$Folder)
    Write-Host ("  {0}  {1:N0} バイト" -f $info.folder,$info.size)
    $settings=Start-FolderSession $info
    Invoke-ConsoleAction 'PreparedCandidates' @('-Snapshot',$info.snapshot) $settings
}

function Open-RecoveryFolder([string]$Folder) {
    $info = Invoke-FolderTool 'bundle_import.py' @('preview','--folder',$Folder)
    Write-Host ''
    Write-Host '  Edge Box    |    新しい PC に復元' -ForegroundColor Cyan
    Write-Host "  $($info.folder)"
    Write-Host ('  作成時の検証日時 {0}    方式 {1}    元 SSD {2:N0} バイト' -f $info.verifiedLocalTime,$info.mode,$info.size)
    Write-Host "  保存 ID  $($info.snapshot)"
    Write-Host '  ここまでは記録の表示のみです。コピー後の内容は下の操作時に全量検証します。'
    Write-Host '  新 PC の 04 で、元と同じ論理セクターの空の内蔵 SSD（RAW または空の MBR）と VM を用意してください。'
    Write-Host '  VM の起動と自動起動設定は復元後に行います。元 PC と同時に運用しないでください。' -ForegroundColor Yellow
    Write-Host '  各操作の前に再検証します。復旧フォルダーは接続したままにしてください。'
    while ($true) {
        Write-Host ''
        Write-Host '  G    容量調整用の WSL 2 環境を確認（FIT・GROW）'
        Write-Host '  1    データの全量検証のみ（VM の構築前も利用可）'
        Write-Host '  2    構築済みの VM と復元先 SSD を確認' -ForegroundColor Green
        Write-Host '  3    SSD へ復元・照合（FIT で縮小・拡張、KEEP / GROW と拡張再開にも対応）' -ForegroundColor Yellow
        Write-Host '  4    復元済みの VM を LAN から切り離したまま起動'
        Write-Host '  5    正常終了後に SSD をバックアップ対象に登録し、LAN 接続を戻す'
        Write-Host '  Q    閉じる'
        $choice = Read-ConsoleInput '操作'
        if ($choice -eq 'Q') { return }
        if ($choice -eq 'G') {
            try {
                . (Join-Path $PSScriptRoot 'growth.ps1')
                Test-PreparedGrowth
            } catch { Write-Host $_.Exception.Message -ForegroundColor Red }
            continue
        }
        if ($choice -notin '1','2','3','4','5') { continue }
        try {
            $action = @{'1'='Verify';'2'='PreparedCandidates';'3'='PreparedRestore';'4'='PreparedBoot';'5'='PreparedReconnect'}[$choice]
            $options = @('-Snapshot',$info.snapshot)
            if ($choice -eq '3') {
                Write-Warning '新規復元は SSD を上書きします。先に「2」で機器とディスク番号を確認してください。'
                $disk = Read-ConsoleInput '確認済みのディスク番号（Enter で中止）'
                if (!$disk) { continue }
                if ($disk -notmatch '^(0|[1-9][0-9]{0,5})$') { throw 'ディスク番号が正しくありません。' }
                $options += @('-DiskNumber',$disk)
            }
            $settings=Start-FolderSession $info
            Invoke-ConsoleAction $action $options $settings
        } catch { Write-Host $_.Exception.Message -ForegroundColor Red }
    }
}

function Start-RecoveryFolderMenu {
    while ($true) {
        Write-Host ''
        Write-Host '  Edge Box    |    復旧フォルダー' -ForegroundColor Cyan
        Write-Host '  1    この PC のバックアップから 1 世代を書き出す'
        Write-Host '  2    フォルダーを開いて検証・復元する'
        Write-Host '  Q    戻る'
        $choice = Read-ConsoleInput '操作'
        try {
            if ($choice -eq 'Q') { return }
            if ($choice -eq '1') { New-RecoveryFolder }
            if ($choice -eq '2') {
                $path = Select-RecoveryDirectory 'Verified.json と Physical がある復旧フォルダーを選択'
                if ($path) { Open-RecoveryFolder $path }
            }
        } catch { Write-Host $_.Exception.Message -ForegroundColor Red }
    }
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
