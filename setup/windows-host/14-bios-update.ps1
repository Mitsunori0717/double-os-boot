#requires -Version 5.1
<#
.SYNOPSIS
    BIOS (UEFI) が最新かを確認し、更新の手順を案内します。
.DESCRIPTION
    どのメーカーの PC でも動くよう、メーカー・型番・BIOS の版は実行時に読み取ります。
    BIOS の書き込みは失敗すると PC が起動しなくなるため、このスクリプトは勝手に書き込みません。
      - 自動でやること: 現在の版・日付・CPU マイクロコードの表示、Windows Update にある
        ファームウェア更新の検索、メーカー公式ツール (Dell Command | Update / HP CMSL) があれば
        最新版の照会、メーカーのサポートページを開く、BitLocker の一時停止 (確認後)。
      - 標準機種 ASUS TUF GAMING B760-PLUS WIFI D4 / B760-PLUS D4 (WiFi なし) を含む ASUS の
        マザーボードは、ASUS のサポートから最新の版を自動で照会して比べます。新しい版があれば、
        公式サイトからこの PC のマザーボード名と一致する BIOS ファイルだけを自動でダウンロードし
        (WiFi あり・なしの取り違えを防ぐ)、FAT32 の USB メモリーがあれば写し、確認 1 回で
        BIOS 画面を開く再起動をします。書き込みは ASUS 公式の EZ Flash 3 で行います。
        ASUS の BIOS ファイルは再配布できないため、リポジトリには入れません。
      - 書き込みは、メーカー公式ツールが入っている Dell / HP だけ「y」の確認後に公式ツールで行います。
        それ以外 (MSI / GIGABYTE / ASRock など) は手作業の手順を表示します。
    最後に「最新を確認した」を記録します (setup\bios-confirmed.json)。BIOS の版が変わると、
    もう一度確認が必要になります。
.EXAMPLE
    .\14-bios-update.ps1            # 対話で確認・案内
    .\14-bios-update.ps1 -Inspect   # 判定だけ (初期設定の診断用)
#>
[CmdletBinding()]
param([switch]$Inspect)
$ErrorActionPreference='Stop'
$SetupDir=Split-Path $PSScriptRoot -Parent
$ConfirmFile=Join-Path $SetupDir 'bios-confirmed.json'
# Intel 第 13・14 世代デスクトップの不安定化 (Vmin Shift) 対策に必要なマイクロコードの最低版
$IntelMinMicrocode=0x12F

function Get-BiosMicrocode {
    # 現在動いている CPU マイクロコードの版。REG_BINARY 8 バイトの上位 4 バイトが版
    try {
        $v=(Get-ItemProperty 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' -ErrorAction Stop).'Update Revision'
        if ($v -is [byte[]] -and $v.Length -ge 8) { return [BitConverter]::ToUInt32($v,4) }
    } catch {}
    $null
}
function Test-BiosRaptorLakeDesktop([string]$CpuName) {
    # i5/i7/i9-13xxx・14xxx のデスクトップ版 (末尾 H/U/P などのノート用は除く)
    $CpuName -match '(?i)i[3579]-1[34]\d{3}(?:KS|KF|K|F|T)?(?![A-Z0-9])'
}
function Get-BiosInfo {
    $bios=Get-CimInstance Win32_BIOS -ErrorAction Stop
    $cs=Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
    $board=Get-CimInstance Win32_BaseBoard -ErrorAction SilentlyContinue | Select-Object -First 1
    $cpu=Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
    $date=$null
    if ($bios.ReleaseDate) { try { $date=([datetime]$bios.ReleaseDate).ToString('yyyy-MM-dd') } catch {} }
    $maker=[string]$cs.Manufacturer
    # 自作 PC は ComputerSystem のメーカーが空や仮の値。マザーボードのメーカーで判別する
    if (-not $maker -or $maker -match '(?i)to be filled|system manufacturer|default string|o\.e\.m') { $maker=[string]$board.Manufacturer }
    [pscustomobject]@{
        Maker=$maker.Trim()
        Model=([string]$cs.Model).Trim()
        BoardMaker=([string]$board.Manufacturer).Trim()
        Board=([string]$board.Product).Trim()
        Version=([string]$bios.SMBIOSBIOSVersion).Trim()
        Date=$date
        Cpu=([string]$cpu.Name).Trim()
        Microcode=Get-BiosMicrocode
    }
}
function Get-BiosVendor([string]$Maker) {
    switch -Regex ($Maker) {
        '(?i)dell'                 { return 'Dell' }
        '(?i)hewlett|^hp'          { return 'HP' }
        '(?i)lenovo'               { return 'Lenovo' }
        '(?i)asus'                 { return 'ASUS' }
        '(?i)micro-star|msi'       { return 'MSI' }
        '(?i)gigabyte'             { return 'GIGABYTE' }
        '(?i)asrock'               { return 'ASRock' }
        '(?i)microsoft'            { return 'Microsoft' }
        default                    { return 'Other' }
    }
}
function Get-BiosMicrocodeProblem($Info) {
    if (-not (Test-BiosRaptorLakeDesktop $Info.Cpu)) { return $null }
    if ($null -eq $Info.Microcode) { return 'Intel 第 13・14 世代の CPU ですが、マイクロコードの版を読み取れません。' }
    if ($Info.Microcode -lt $IntelMinMicrocode) {
        return ('Intel 第 13・14 世代の CPU で、マイクロコードが 0x{0:X} です (不安定化対策には 0x{1:X} 以上が必要)。BIOS を更新してください。' -f $Info.Microcode,$IntelMinMicrocode)
    }
    $null
}
function Get-BiosText($Info) {
    $t="$($Info.Maker) $($Info.Model)".Trim()
    if ($Info.Board -and $Info.Board -ne $Info.Model) { $t+=" / マザーボード $($Info.BoardMaker) $($Info.Board)" }
    $t+=" / BIOS $($Info.Version)"
    if ($Info.Date) { $t+=" ($($Info.Date))" }
    if ($null -ne $Info.Microcode) { $t+=(' / マイクロコード 0x{0:X}' -f $Info.Microcode) }
    $t
}
# 初期設定の標準機種 (WiFi あり・なしで BIOS ファイルが別)
$StandardBoards=@('TUF GAMING B760-PLUS WIFI D4','TUF GAMING B760-PLUS D4')
function Get-BiosAsusSlug([string]$Board) {
    # 'TUF GAMING B760-PLUS WIFI D4' -> 'TUF-GAMING-B760-PLUS-WIFI-D4'
    (($Board -replace '[^A-Za-z0-9\-]+','-') -replace '-{2,}','-').Trim('-').ToUpperInvariant()
}
function Get-BiosAsusLatest($Info) {
    # ASUS のサポートに最新の BIOS を照会する。照会できなければ $null (手作業の確認に切り替える)
    if ((Get-BiosVendor $Info.BoardMaker) -ne 'ASUS' -or -not $Info.Board) { return $null }
    $slug=Get-BiosAsusSlug $Info.Board
    try { [Net.ServicePointManager]::SecurityProtocol=[Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
    $model=[uri]::EscapeDataString($slug)
    foreach ($url in @(
        "https://www.asus.com/support/api/product.asmx/GetPDBIOS?website=global&model=$model&cpu=",
        "https://www.asus.com/support/webapi/product/GetPDBIOS?website=global&model=$model&cpu=$model")) {
        try {
            $r=Invoke-RestMethod -Uri $url -UseBasicParsing -TimeoutSec 15 -UserAgent 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)' -ErrorAction Stop
            foreach ($group in @($r.Result.Obj)) {
                foreach ($f in @($group.Files)) {
                    $dl=[string]$f.DownloadUrl.Global
                    $file=[IO.Path]::GetFileName(([uri]$dl).AbsolutePath)
                    # 取り違え防止: ファイル名がこの PC のマザーボード名で始まるものだけ (WIFI の有無も一致)
                    if (-not $dl -or -not $f.Version -or $file -notmatch ('^(?i)'+[regex]::Escape($slug)+'-ASUS-')) { continue }
                    return [pscustomobject]@{Version=[string]$f.Version;Date=[string]$f.ReleaseDate;Title=[string]$f.Title;Url=$dl;File=$file;Slug=$slug}
                }
            }
        } catch {}
    }
    $null
}
function Compare-BiosVersion([string]$Current,[string]$Latest) {
    # 数字だけの版 (ASUS の 1820 など) は数で比べる。-1: 古い / 0: 同じ / 1: 新しい
    if ($Current -match '^\d+$' -and $Latest -match '^\d+$') { return ([int64]$Current).CompareTo([int64]$Latest) }
    if ($Current -eq $Latest) { return 0 }
    -1
}
function Get-BiosState {
    $info=Get-BiosInfo
    $text=Get-BiosText $info
    $problem=Get-BiosMicrocodeProblem $info
    if ($problem) { return [pscustomobject]@{State='NeedsWork';Detail="$problem $text"} }
    $confirmed=$null
    if (Test-Path -LiteralPath $ConfirmFile) { $confirmed=Get-Content -LiteralPath $ConfirmFile -Raw -Encoding UTF8 | ConvertFrom-Json }
    if ($confirmed -and [string]$confirmed.Version -eq $info.Version -and [string]$confirmed.Board -eq $info.Board) {
        return [pscustomobject]@{State='Done';Detail="最新であることを $($confirmed.ConfirmedAt) に確認済み。$text"}
    }
    $latest=Get-BiosAsusLatest $info
    if ($latest) {
        $c=Compare-BiosVersion $info.Version $latest.Version
        if ($c -ge 0) { return [pscustomobject]@{State='Done';Detail="ASUS の最新版 $($latest.Version) と同じです (自動照会)。$text"} }
        return [pscustomobject]@{State='NeedsWork';Detail="新しい BIOS $($latest.Version) ($($latest.Date)) があります。01-bios.cmd で更新してください。$text"}
    }
    if ($confirmed) { return [pscustomobject]@{State='NeedsWork';Detail="確認したときと BIOS の版が変わりました。もう一度確認してください。$text"} }
    [pscustomobject]@{State='NeedsWork';Detail="BIOS が最新かまだ確認していません。$text"}
}

if ($Inspect) {
    try { return (Get-BiosState) } catch { return [pscustomobject]@{State='Unknown';Detail=$_.Exception.Message} }
}

# ---- ここから対話 ----
function Read-BiosYes([string]$Question) {
    $a=Read-Host "$Question (y/n)"
    $a -match '^(?i)y'
}
function Get-BiosSupportUrl([string]$Vendor) {
    switch ($Vendor) {
        'Dell'      { 'https://www.dell.com/support/home/' }
        'HP'        { 'https://support.hp.com/drivers' }
        'Lenovo'    { 'https://pcsupport.lenovo.com/' }
        'ASUS'      { 'https://www.asus.com/support/download-center/' }
        'MSI'       { 'https://www.msi.com/support/download' }
        'GIGABYTE'  { 'https://www.gigabyte.com/Support' }
        'ASRock'    { 'https://www.asrock.com/support/index.asp' }
        'Microsoft' { 'https://support.microsoft.com/surface' }
        default     { $null }
    }
}
function Get-BiosManualSteps([string]$Vendor) {
    $flash=switch ($Vendor) {
        'ASUS'     { 'EZ Flash 3 (BIOS 画面で Del → F7 詳細モード → Tool → ASUS EZ Flash 3)' }
        'MSI'      { 'M-FLASH (BIOS 画面で Del → 左下の M-FLASH)' }
        'GIGABYTE' { 'Q-Flash (BIOS 画面で Del → Q-Flash、または End キー)' }
        'ASRock'   { 'Instant Flash (BIOS 画面で F2 → Tool → Instant Flash)' }
        default    { 'BIOS 画面の更新機能、またはメーカー配布の更新プログラム' }
    }
    @(
        '1. 開いたサポートページでマザーボード (型番は上に表示) を選び、最新の BIOS をダウンロードします。',
        '   版と日付を上の「BIOS」と比べます。同じなら更新は不要です。',
        '2. ZIP を展開し、BIOS ファイルを FAT32 の USB メモリーへコピーします (メーカーの説明に従う)。',
        "3. 再起動して $flash でファイルを選び、更新します。",
        '   更新中は電源を切らない・リセットしないでください (失敗すると起動しなくなります)。',
        '4. 更新後は BIOS の設定が初期値に戻ることがあります。次を確認してください:',
        '   - CPU の仮想化 (Intel Virtualization Technology / VT-x、SVM) と VT-d (IOMMU) を有効',
        '   - Intel 第 13・14 世代は「Intel Default Settings」(Intel の推奨電力設定) を選択',
        '   - 起動順 (Windows のディスクが先頭)',
        '5. Windows が起動したら setup\00-check-all.cmd で全体を確認し、この 01 をもう一度クリックして「最新」を記録します。'
    )
}
function Suspend-BiosBitLocker {
    try { $v=Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop } catch { return }
    if ([string]$v.ProtectionStatus -ne 'On') { return }
    Write-Host ''
    Write-Host 'BitLocker が有効です。BIOS を更新すると、次の起動で回復キー (48 桁) を求められることがあります。'
    if (Read-BiosYes 'BIOS 更新のあと 3 回の再起動まで BitLocker を一時停止しますか') {
        Suspend-BitLocker -MountPoint $env:SystemDrive -RebootCount 3 -ErrorAction Stop | Out-Null
        Write-Host '一時停止しました。3 回再起動すると自動で元に戻ります。'
    } else {
        Write-Host '一時停止しませんでした。回復キーを手元に用意してから更新してください。'
    }
}
function Find-BiosWindowsUpdate {
    # Windows Update が配信するファームウェア (メーカーが署名した UEFI カプセル) を探すだけ。入れない
    try {
        $searcher=(New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
        $r=$searcher.Search("IsInstalled=0 and Type='Driver'")
        @($r.Updates | Where-Object { [string]$_.DriverClass -match '(?i)firmware' } | ForEach-Object { [string]$_.Title })
    } catch { $null }
}
function Invoke-BiosDell {
    $cli=@("$env:ProgramFiles\Dell\CommandUpdate\dcu-cli.exe","${env:ProgramFiles(x86)}\Dell\CommandUpdate\dcu-cli.exe") | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    if (-not $cli) { Write-Host 'Dell Command | Update が入っていません。サポートページから入れると、ここで BIOS の照会と更新ができます。'; return }
    Write-Host 'Dell Command | Update で BIOS の更新を照会しています...'
    & $cli /scan -updateType=bios
    if (Read-BiosYes 'Dell の公式ツールで BIOS を更新しますか (BitLocker は自動で一時停止、再起動は手動)') {
        & $cli /applyUpdates -updateType=bios -autoSuspendBitLocker=enable -reboot=disable
        Write-Host "終了コード $LASTEXITCODE。更新が入った場合は、電源をつないだまま再起動してください。"
    }
}
function Invoke-BiosHp {
    if (-not (Get-Command Get-HPBIOSUpdates -ErrorAction SilentlyContinue)) { Write-Host 'HP Client Management Script Library (HPCMSL) が入っていません。HP Support Assistant でも更新できます。'; return }
    Write-Host 'HP の公式ツールで BIOS の更新を照会しています...'
    Get-HPBIOSUpdates -Check
    if (Read-BiosYes 'HP の公式ツールで BIOS を更新しますか (BitLocker は一時停止、再起動は手動)') {
        Get-HPBIOSUpdates -Flash -Yes -BitLocker suspend
        Write-Host '更新が入った場合は、電源をつないだまま再起動してください。'
    }
}

$info=Get-BiosInfo
$vendor=Get-BiosVendor $info.Maker
Write-Host '=== BIOS (UEFI) の確認 ==='
Write-Host ("メーカー・型番 : {0} {1}" -f $info.Maker,$info.Model)
if ($info.Board) { Write-Host ("マザーボード   : {0} {1}" -f $info.BoardMaker,$info.Board) }
Write-Host ("BIOS の版     : {0}  ({1})" -f $info.Version,$(if($info.Date){$info.Date}else{'日付不明'}))
Write-Host ("CPU           : {0}" -f $info.Cpu)
if ($null -ne $info.Microcode) { Write-Host ('マイクロコード : 0x{0:X}' -f $info.Microcode) }
$problem=Get-BiosMicrocodeProblem $info
if ($problem) { Write-Host ''; Write-Host "!!! $problem" -ForegroundColor Yellow }

$battery=Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
if ($battery -and $battery.BatteryStatus -eq 1) { Write-Host ''; Write-Host '!!! バッテリーで動いています。BIOS 更新の前に電源アダプターをつないでください。' -ForegroundColor Yellow }

Write-Host ''
Write-Host 'Windows Update にファームウェア更新があるか調べています (数分かかることがあります)...'
$wu=Find-BiosWindowsUpdate
if ($null -eq $wu) { Write-Host '  調べられませんでした (Windows Update が停止中など)。' }
elseif ($wu.Count) {
    Write-Host '  見つかりました:'; $wu | ForEach-Object { Write-Host "   - $_" }
    Write-Host '  入れるには: 設定 → Windows Update → 詳細オプション → オプションの更新プログラム。'
} else { Write-Host '  ありません (マザーボードの BIOS は Windows Update では配信されないことが多いです)。' }

$boardVendor=Get-BiosVendor $info.BoardMaker
$isStandard=$info.Board -in $StandardBoards
Write-Host ''
if ($isStandard) { Write-Host "標準機種のマザーボードです: $($info.Board)" }
elseif ($info.Board) { Write-Host "標準機種 ($($StandardBoards -join ' / ')) ではありません。この PC のマザーボードに合わせて案内します。" }
$asusLatest=$null
if ($boardVendor -eq 'ASUS') {
    Write-Host 'ASUS のサポートに最新の BIOS を照会しています...'
    $asusLatest=Get-BiosAsusLatest $info
    if (-not $asusLatest) { Write-Host '  照会できませんでした (ネット未接続、または ASUS 側の変更)。下の手順でサポートページを確認してください。' }
}
if ($asusLatest) {
    Write-Host ("  ASUS の最新版: {0}  ({1})" -f $asusLatest.Version,$asusLatest.Date)
    if ((Compare-BiosVersion $info.Version $asusLatest.Version) -ge 0) {
        Write-Host '  この PC の BIOS は最新です。更新は不要です。'
        if ($problem) { Write-Host '  ただしマイクロコードが古いままです。ASUS の BIOS 一覧に新しい版が出るまで待つか、ASUS に問い合わせてください。'; exit 0 }
        [ordered]@{Version=$info.Version;Board=$info.Board;Date=$info.Date;ConfirmedAt=(Get-Date -Format 'yyyy-MM-dd HH:mm');Source='ASUS 自動照会'} |
            ConvertTo-Json | Set-Content -LiteralPath $ConfirmFile -Encoding UTF8
        Write-Host '最新として記録しました。'
        exit 0
    }
    Write-Host "  新しい BIOS があります: $($info.Version) → $($asusLatest.Version)" -ForegroundColor Yellow
    # 1) 公式サイトから自動でダウンロード (済んでいれば再利用)。ファイル名がこの PC のマザーボード名と一致するものだけ
    $dlDir=Join-Path $SetupDir 'bios-download'
    $zip=Join-Path $dlDir $asusLatest.File
    $out=Join-Path $dlDir ([IO.Path]::GetFileNameWithoutExtension($asusLatest.File))
    New-Item -ItemType Directory -Path $dlDir -Force | Out-Null
    if (-not (Test-Path -LiteralPath $zip)) {
        Write-Host "  ASUS 公式サイトからダウンロードしています: $($asusLatest.File)"
        $tmp=$zip+'.partial'
        Invoke-WebRequest -Uri $asusLatest.Url -OutFile $tmp -UseBasicParsing -UserAgent 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)' -ErrorAction Stop
        Move-Item -LiteralPath $tmp -Destination $zip -Force
    } else { Write-Host "  ダウンロード済みのファイルを使います: $zip" }
    if (-not (Test-Path -LiteralPath $out)) { Expand-Archive -LiteralPath $zip -DestinationPath $out -Force }
    $cap=@(Get-ChildItem -LiteralPath $out -Recurse -Filter '*.CAP' -File)
    if ($cap.Count -ne 1) { Write-Host "  BIOS ファイル (.CAP) を 1 つに特定できません: $out" -ForegroundColor Red; Start-Process explorer.exe $out; exit 1 }
    $cap=$cap[0]
    Write-Host "  BIOS ファイル: $($cap.FullName)"

    # 2) FAT32 の USB メモリーがあれば .CAP を写す (EZ Flash 3 で選ぶため)
    $usb=@(Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveType -eq 'Removable' -and $_.FileSystem -eq 'FAT32' -and $_.DriveLetter })
    if ($usb.Count -eq 1) {
        $dest=($usb[0].DriveLetter+':\'+$cap.Name)
        Copy-Item -LiteralPath $cap.FullName -Destination $dest -Force -ErrorAction Stop
        Write-Host "  USB メモリー ($($usb[0].DriveLetter):) に写しました: $dest"
    } elseif ($usb.Count -gt 1) {
        Write-Host '  FAT32 の USB メモリーが複数あります。1 本だけ挿して、もう一度クリックしてください (BIOS 画面の via Internet でも更新できます)。'
    } else {
        Write-Host '  FAT32 の USB メモリーが見つかりません。挿してもう一度クリックするか、BIOS 画面の「via Internet」で更新してください。'
    }

    # 3) 書き込みは BIOS 画面の EZ Flash 3 (ASUS 公式の方法)。Windows からは書き込まない
    Write-Host ''
    Write-Host 'BIOS の書き込みは ASUS の EZ Flash 3 で行います (Windows からの書き込みは ASUS が用意しておらず、失敗すると起動しなくなるため)。'
    @(
        'BIOS 画面で: F7 (Advanced Mode) → Tool → ASUS EZ Flash 3 Utility → via Storage Device で USB の .CAP を選ぶ',
        '  (USB が無い場合は via Internet)。EZ Flash は型番の違うファイルを受け付けません。',
        '更新中は電源を切らない・リセットしない (数分かかり、自動で再起動します)。',
        '更新後は BIOS の設定が初期値に戻ります。BIOS 画面で次を確認:',
        '  - Advanced → CPU Configuration → Intel (VMX) Virtualization Technology: Enabled',
        '  - Advanced → System Agent (SA) Configuration → VT-d: Enabled',
        '  - Ai Tweaker → Intel Default Power Delivery Profile (第 13・14 世代 CPU は Intel の推奨値)',
        '  - Boot → 起動順で Windows のディスクが先頭',
        '万一起動しなくなったら: マザーボード背面の BIOS FlashBack ボタンで復旧できます (ZIP 内の BIOSRenamer で名前を変えた',
        '  ファイルを USB の最上位に置き、電源ケーブルだけつないでボタンを長押し)。',
        'Windows が起動したら setup\00-check-all.cmd で確認します。最新になっていれば 01 は「設定済み」になります。'
    ) | ForEach-Object { Write-Host "  $_" }

    # 4) 確認 1 回で: BitLocker を一時停止し、BIOS 画面を開く再起動
    $running=@()
    if (Get-Command Get-VM -ErrorAction SilentlyContinue) { try { $running=@(Get-VM -ErrorAction Stop | Where-Object State -ne 'Off') } catch {} }
    if ($running.Count) {
        Write-Host ''
        Write-Host ("Edge Box などの VM が動いています ({0})。デスクトップの「全部シャットダウン」以外では再起動しません。VM を正常終了してから、もう一度クリックしてください。" -f (($running | ForEach-Object Name) -join ', ')) -ForegroundColor Yellow
        exit 0
    }
    $battery=Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($battery -and $battery.BatteryStatus -eq 1) { Write-Host '電源アダプターをつないでから、もう一度クリックしてください。' -ForegroundColor Yellow; exit 0 }
    Write-Host ''
    if (Read-BiosYes '作業を保存しましたか。BitLocker を一時停止し、すぐに再起動して BIOS 画面を開きます') {
        try {
            $v=Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
            if ([string]$v.ProtectionStatus -eq 'On') { Suspend-BitLocker -MountPoint $env:SystemDrive -RebootCount 3 -ErrorAction Stop | Out-Null; Write-Host 'BitLocker を 3 回の再起動まで一時停止しました。' }
        } catch {}
        & shutdown.exe /r /fw /t 5 /c 'BIOS 更新のため BIOS 画面を開きます'
        if ($LASTEXITCODE -ne 0) { Write-Host '自動で BIOS 画面を開けませんでした。手動で再起動し、ASUS のロゴで Del キーを押してください。' }
    } else {
        Write-Host '再起動しませんでした。準備ができたら、もう一度この 01 をクリックしてください。'
    }
    exit 0
}
switch ($vendor) {
    'Dell' { Suspend-BiosBitLocker; Invoke-BiosDell }
    'HP'   { Invoke-BiosHp }
    default {
        Write-Host "BIOS の書き込みは、このスクリプトでは自動で行いません (失敗すると PC が起動しなくなるため)。"
        Write-Host '最新版の確認と更新は、次の手順で行ってください:'
        Get-BiosManualSteps $vendor | ForEach-Object { Write-Host "  $_" }
    }
}
$url=Get-BiosSupportUrl $vendor
if ($url) {
    Write-Host ''
    Write-Host "メーカーのサポートページ: $url"
    if (Read-BiosYes 'サポートページを開きますか') { Start-Process $url }
}
if ($vendor -notin @('Dell','HP')) { Suspend-BiosBitLocker }

Write-Host ''
Write-Host "今の BIOS: $($info.Version) $(if($info.Date){'('+$info.Date+')'})"
if ($problem) {
    Write-Host 'マイクロコードが古いため、BIOS の更新が終わるまで「最新」は記録できません。更新後にもう一度クリックしてください。'
    exit 0
}
if (Read-BiosYes 'メーカーの最新版と同じ版であることを確認しましたか (y = 最新として記録 / n = 更新してから再実行)') {
    [ordered]@{Version=$info.Version;Board=$info.Board;Date=$info.Date;ConfirmedAt=(Get-Date -Format 'yyyy-MM-dd HH:mm')} |
        ConvertTo-Json | Set-Content -LiteralPath $ConfirmFile -Encoding UTF8
    Write-Host '最新として記録しました。'
} else {
    Write-Host '記録しませんでした。BIOS を更新したら、もう一度この 01 をクリックしてください。'
}
exit 0
