#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Init','Inspect','Preflight','Backup','List','Verify','Check','PrepareSwap','CancelSwap','Candidates','Restore','BootTest')]
    [string]$Action='Inspect',
    [string]$Config=(Join-Path $env:LOCALAPPDATA 'EdgeBoxBackup\config.json'),
    [string]$Repository=(Join-Path $HOME 'EdgeBox-Backups'),
    [ValidateSet('Used','Full')][string]$Mode='Used',
    [ValidatePattern('\A[0-9a-f]{64}\z')][string]$Snapshot,
    [ValidateRange(0,2147483647)][int]$DiskNumber,
    [switch]$AllowStop,
    [ValidatePattern('\A(?:[01][0-9]|2[0-3]):[0-5][0-9]\z')][string]$ScheduledAt
)
$ErrorActionPreference='Stop'
$diskSelected=$PSBoundParameters.ContainsKey('DiskNumber')
$project=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$worker=Join-Path $PSScriptRoot 'repository.py'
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
    if ($LASTEXITCODE -ne 0) { throw "Edge Box バックアップ処理に失敗しました ($task)。" }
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
    Invoke-Worker @('init','--repository',$Repository,'--mode',$Mode)
    Write-Warning "復号鍵 $store\repository.key と設定をPC外の安全な場所にも保管してください。"
}
function Test-BackupTime {
    if ($ScheduledAt) {
        $due=[DateTime]::ParseExact($ScheduledAt,'HH:mm',[Globalization.CultureInfo]::InvariantCulture)
        $delay=([DateTime]::Now-$due).TotalMinutes
        if ($delay -lt 0 -or $delay -ge 5) { throw '予定時刻から5分以上経過したため中止しました。' }
    }
}
function Show-Inventory($Rows) {
    $Rows | Select-Object number,filesystem,@{N='容量 GiB';E={[Math]::Round($_.size/1GB,3)}},
        @{N='使用 GiB';E={if ($null -ne $_.used_bytes) {[Math]::Round($_.used_bytes/1GB,3)}else{'-'}}},
        @{N='省略 GiB';E={[Math]::Round($_.omitted/1GB,3)}} | Format-Table -AutoSize | Out-Host
    Write-Host ('使用量の合計 {0:N2} GiB（計測できる領域のみ）' -f (($Rows | Measure-Object used_bytes -Sum).Sum/1GB))
}

function Invoke-EdgeBackup {
    if ($Action -eq 'Init') { Initialize-Backup; return }
    if ($Action -eq 'List') { Invoke-Worker @('list'); return }
    if ($Action -eq 'Check') { Invoke-Worker @('check'); return }
    if ($Action -eq 'Verify') { $image=Get-VerifiedImage $Snapshot; Show-Inventory $image.header.partitions; return }
    $principal=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw '管理者として実行してください。' }
    Import-Module (Join-Path $PSScriptRoot 'vm-guard.psm1') -Force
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
    if ($Action -eq 'Backup' -and $target.State -eq 'Running') {
        # Check read-only raw access and GPT before any interruption.
        $null=Invoke-Worker @('inspect')
    }
    Invoke-Worker @('preflight') | Out-Host
    if ($Action -eq 'Preflight') { return }
    if ($Action -ne 'Backup') { throw '処理を指定してください。' }
    if (Test-Path -LiteralPath "$store\exchange.json") { throw '交換準備中です。' }
    Test-BackupTime
    Write-Host "取得中の進捗は $store\progress.json に記録します。完了までウィンドウを閉じないでください。"
    $operation = {
        param($offline)
        $env:EDGEBOX_SOURCE=ConvertTo-Argument $offline
        $id=Invoke-Worker @('capture')
        if ($id -cnotmatch '^[a-f0-9]{64}$') { throw '保存IDを確認できません。' }
        Write-Host "取得完了。保存ID $id"
        $id
    }
    $id=Invoke-BackupWindow -ProjectRoot $project -Target $target -AllowStop:$AllowStop -Operation $operation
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
    $env:EDGEBOX_SOURCE=$null
    $env:EDGEBOX_SPARE=$null
    $env:EDGEBOX_WRITE_CONFIRM=$null
}
exit 0
