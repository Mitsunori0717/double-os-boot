#requires -Version 5.1
# Windows owns the physical disk. WSL 2 is used only for the offline Btrfs operation.
function Invoke-GrowthWorker([string[]]$Options) {
    $binary=Get-Command python.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1
    if (!$binary -or $binary.Source -like '*\WindowsApps\python.exe') { throw '64 ビット版 Python 3.11 以降が必要です。' }
    $output=& $binary.Source -I -B (Join-Path $PSScriptRoot 'growth_host.py') @Options
    if ($LASTEXITCODE -ne 0 -or !$output) {
        throw 'WSL 2 と Linux の Python 3、btrfs-progs 6.17 以降を確認してください。ほかの WSL 環境は終了しておきます。'
    }
    $output | ConvertFrom-Json
}

function Test-PreparedGrowth {
    $script:GrowthDistro=$null
    Write-Host 'データ領域のサイズ調整に必要な Linux 環境を確認します。' -ForegroundColor Cyan
    Write-Host 'Windows に WSL 2、Linux 側に Python 3 と btrfs-progs 6.17 以降が必要です。'
    Write-Host '初期設定の例は同梱の「はじめに.txt」をご覧ください。この確認では SSD に接続しません。'
    $available=Invoke-GrowthWorker @('list')
    $names=@($available.names | Where-Object { $_ -cmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}$' })
    if (!$names.Count) { throw 'WSL の Linux が未導入です。Ubuntu 26.04 などを準備してください。' }
    for ($i=0;$i -lt $names.Count;$i++) { Write-Host ('  {0}    {1}' -f ($i+1),$names[$i]) }
    Write-Warning 'FIT はデータ領域の作業用コピーを、GROW は復元先 SSD を Linux に渡します。信頼できる環境だけを選択してください。'
    $answer=Read-Host '容量調整に使用する WSL 2 の番号（Enter で中止）'
    if ($answer -notmatch '^[1-9][0-9]{0,3}$' -or [int]$answer -gt $names.Count) { throw '環境の選択を中止しました。' }
    $name=$names[[int]$answer-1]
    $check=Invoke-GrowthWorker @('probe','--distro',$name)
    if ($check.version -notmatch '^btrfs-progs v[0-9]') { throw 'Btrfs のオフライン拡張機能を確認できません。' }
    $script:GrowthDistro=$name
    Write-Host "環境確認済み    $name    $($check.version)    オフライン拡張対応" -ForegroundColor Green
    Write-Host '縮小時は Linux の Btrfs カーネル機能とループデバイスを別途、SSD 書き込み前に確認します。'
}

function Invoke-FitPreparation($Plan,$Image) {
    if ($Plan.Larger -cne 'fit' -or $Plan.Digest -cne $Image.digest -or !$Plan.Spare.IsOffline) {
        throw '容量調整の対象を確認できません。'
    }
    Test-PreparedGrowth
    $token=[byte[]]::new(32)
    $rng=[Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($token) } finally { $rng.Dispose() }
    $sha=[Security.Cryptography.SHA256]::Create()
    try { $id=[BitConverter]::ToString($sha.ComputeHash($token)).Replace('-','').ToLowerInvariant().Substring(0,32) }
    finally { $sha.Dispose() }
    $temp=Join-Path $store ('fit-'+$id+'.tmp')
    if (Test-Path -LiteralPath $temp) { throw '作業用ファイルが既にあります。' }
    $script:FitCachePath=$temp
    $env:EDGEBOX_FIT_TOKEN=[BitConverter]::ToString($token).Replace('-','').ToLowerInvariant()
    $previous=$env:EDGEBOX_SPARE
    try {
        $env:EDGEBOX_SPARE=ConvertTo-Argument $Plan.Spare
        Write-Host 'バックアップのデータ領域を一時コピーし、容量を調整して照合します。まだ EdgeBox・SSD は変更しません。' -ForegroundColor Cyan
        $result=Invoke-Worker @('fit-prepare','--snapshot',$Plan.Snapshot,'--distro',$script:GrowthDistro) | ConvertFrom-Json
        if ($result.fitVerified -isnot [bool] -or !$result.fitVerified -or $result.targetSize -ne $Plan.Spare.Size -or
            $result.dataSize -le 0 -or !(Test-Path -LiteralPath $temp -PathType Leaf)) {
            throw '容量調整の検証結果を確認できません。'
        }
        Write-Host ('作業用コピー検証済み    VAR_FIELD  {0:N2} GB → {1:N2} GB' -f
            ($result.oldDataSize/1e9),($result.dataSize/1e9)) -ForegroundColor Green
    } finally { $env:EDGEBOX_SPARE=$previous }
}

function Invoke-PreparedGrowth($Plan,$Image,$Receipt) {
    if (!$script:GrowthDistro -or $Plan.Phase -cne 'growing' -or $Plan.Larger -cne 'grow' -or
        $Receipt.growth.verified -ne $true -or $Receipt.digest -cne $Image.digest) {
        throw '拡張対象の照合が完了していません。'
    }
    $old=$env:EDGEBOX_GROW
    try {
        $env:EDGEBOX_GROW=ConvertTo-Argument ([ordered]@{snapshot=$Plan.Snapshot;digest=$Image.digest
            growth=$Receipt.growth;spare=$Plan.Spare;diskGuid=$Image.header.source.DiskGuid})
        Write-Host 'スワップ、GPT、Btrfs を検査し、9 番のデータ領域を拡張します。画面を閉じないでください。' -ForegroundColor Cyan
        $result=Invoke-GrowthWorker @('grow','--config',$Config,'--distro',$script:GrowthDistro)
        if ($result.verified -isnot [bool] -or !$result.verified -or $result.size -ne $Receipt.growth.dataSize) {
            throw 'データ領域の拡張結果を照合できません。'
        }
        Write-Host ('VAR_FIELD の容量を照合しました。{0:N2} GB → {1:N2} GB' -f
            ($Receipt.growth.fsSize/1e9),($result.size/1e9)) -ForegroundColor Green
    } finally { $env:EDGEBOX_GROW=$old }
}
