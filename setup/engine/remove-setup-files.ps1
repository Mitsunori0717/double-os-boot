<#
.SYNOPSIS
    初期設定が終わったお客様 PC から、システムを変更する部分と開発用ファイルを消します。

.DESCRIPTION
    消すのは setup\engine\initial-setup-files.txt と dev-files.txt に載っているもの (初期設定フォルダー setup 全体、
    更新ツール、開発用ファイル) と、使われなくなった前の版のフォルダー (最上位の windows-host / windows-cpu-partition) です。
    customer-files.txt に載っているもの (console フォルダー: CORE SPLIT コンソールと Edge Box を動かす部品) と、
    PC ごとに作られた設定・ログ (cpu-partition.json、display-config.json、tools\CpuGroups.exe など) は消しません。

    あわせて、消すファイルを実行先にしているタスク (例: EdgeBox-Settings-Console、EdgeBox-Launcher) と、
    そのタスクやファイルを指すデスクトップのアイコン (例: 『設定』『Edge Box 起動』) を外します。
    自動再起動禁止の維持タスク (EdgeBox-WindowsUpdate-Lock) は
    C:\Program Files\EdgeBox-WindowsUpdate-Lock\ のコピーを使うため、影響を受けません。

    引数なしで実行すると、消す予定の一覧を表示するだけで何も変えません。
    実際に消すときは管理者の PowerShell で -Execute を付けます。

.EXAMPLE
    setup\99-remove-setup.cmd をダブルクリック    # 消す予定を表示し、確認してから消す
    .\remove-setup-files.ps1             # 消す予定を表示するだけ
    .\remove-setup-files.ps1 -Execute    # 実際に消す (管理者で実行)
#>
[CmdletBinding()]
param(
    # 一式を置いたフォルダー (既定: setup\engine の 2 つ上 = setup と console の親)
    [string]$Root = (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)),
    [switch]$Execute,
    # 99-remove-setup.cmd から呼ばれたとき: 一覧を見せてから「はい」で消す
    [switch]$Interactive
)
$ErrorActionPreference = 'Stop'
$Root = [IO.Path]::GetFullPath($Root).TrimEnd('\')

function Read-List([string]$Name) {
    $path = Join-Path $PSScriptRoot $Name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "$Name が見つかりません。setup フォルダーごと置いてください。" }
    @(Get-Content -LiteralPath $path -Encoding UTF8 | ForEach-Object { $_.Trim() } |
      Where-Object { $_ -and -not $_.StartsWith('#') })
}
function Get-FullPath([string]$Entry) { Join-Path $Root ($Entry.TrimEnd('/') -replace '/', '\') }

$keep   = Read-List 'customer-files.txt'
$remove = @(Read-List 'initial-setup-files.txt') + @(Read-List 'dev-files.txt')

# --- 前提の確認: お客様用の部品が全部そろっていなければ何も消さない ---
$missing = @($keep | Where-Object { -not (Test-Path -LiteralPath (Get-FullPath $_)) })
if ($missing.Count) {
    Write-Host 'お客様 PC に残すはずのファイルが足りないため、中止しました:' -ForegroundColor Red
    $missing | ForEach-Object { Write-Host "  $_" }
    if ($Interactive) { Read-Host 'Enter で閉じます' | Out-Null }
    exit 1
}
if (Get-ScheduledTask -TaskName 'EdgeBox-Setup-Resume' -ErrorAction SilentlyContinue) {
    Write-Host '一括セットアップの再開タスクが残っています (初期設定が終わっていません)。' -ForegroundColor Red
    Write-Host 'setup-all.cmd を最後まで完了させてから実行してください。'
    if ($Interactive) { Read-Host 'Enter で閉じます' | Out-Null }
    exit 1
}

# --- 消すファイル・フォルダー ---
$keepFull = @($keep | ForEach-Object { Get-FullPath $_ })
$targets = New-Object System.Collections.Generic.List[string]
foreach ($e in $remove) {
    $p = Get-FullPath $e
    if (-not (Test-Path -LiteralPath $p)) { continue }
    # 念のため: 残す対象と重なるものは消さない
    $overlap = @($keepFull | Where-Object { $_ -eq $p -or $_.StartsWith($p + '\', [StringComparison]::OrdinalIgnoreCase) })
    if ($overlap.Count) { Write-Host "残す対象を含むため消しません: $e" -ForegroundColor Yellow; continue }
    $targets.Add($p)
}
# GitHub の取得用トークン (リポジトリには無いが、お客様 PC には絶対に残さない)
$token = Join-Path $Root 'update-token.txt'
if (Test-Path -LiteralPath $token) { $targets.Add($token) }
# 前の版で最上位にあった開発用のフォルダー・ファイル (今は dev\ にまとめてある)
foreach ($old in @('docs','installer','storage-recovery','tests','tools','ui-preview','windows-app-manager','CHANGELOG.md','VALIDATION.md','release.json','package-files.txt','setup-all.cmd','start.cmd','deploy')) {
    $p = Join-Path $Root $old
    if (Test-Path -LiteralPath $p) { $targets.Add($p) }
}
# 前の版のフォルダー配置 (最上位の windows-host / windows-cpu-partition)。設定は初期設定の手順で console へ引き継ぎ済み。
# まだタスクが旧フォルダーを実行先にしているなら消さない (付け替え前に消すと Edge Box が起動しなくなる)。
$legacyKeep = @()
foreach ($old in @('windows-host', 'windows-cpu-partition')) {
    $p = Join-Path $Root $old
    if (-not (Test-Path -LiteralPath $p -PathType Container)) { continue }
    $users = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
        $t = $_; @($t.Actions | Where-Object { ([string]$_.Execute + ' ' + [string]$_.Arguments).IndexOf($p + '\', [StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count })
    if ($users.Count) { $legacyKeep += "$old (使っているタスク: $(($users | ForEach-Object TaskName) -join ', '))" } else { $targets.Add($p) }
}

function Test-Removed([string]$Text) {
    if (-not $Text) { return $false }
    foreach ($t in $targets) { if ($Text.IndexOf($t, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true } }
    return $false
}

# --- 消すファイルを実行先にしているタスク ---
$tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
    $t = $_; @($t.Actions | Where-Object { (Test-Removed $_.Execute) -or (Test-Removed $_.Arguments) -or (Test-Removed $_.WorkingDirectory) }).Count })
$taskNames = @($tasks | ForEach-Object { $_.TaskName })

# --- それらを指すデスクトップのアイコン ---
$shell = $null
$links = @()
foreach ($d in @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('CommonDesktopDirectory')) | Select-Object -Unique) {
    if (-not $d -or -not (Test-Path -LiteralPath $d)) { continue }
    foreach ($f in Get-ChildItem -LiteralPath $d -Filter *.lnk -File -ErrorAction SilentlyContinue) {
        if (-not $shell) { $shell = New-Object -ComObject WScript.Shell }
        $l = $shell.CreateShortcut($f.FullName)
        $byTask = @($taskNames | Where-Object { $l.Arguments -match ('/tn\s+"?' + [regex]::Escape($_) + '"?(\s|$)') }).Count
        if ($byTask -or (Test-Removed $l.TargetPath) -or (Test-Removed $l.Arguments)) { $links += $f.FullName }
    }
}

Write-Host "対象フォルダー: $Root"
Write-Host ''
Write-Host "消すファイル・フォルダー ($($targets.Count) 件):" -ForegroundColor Cyan
$targets | ForEach-Object { Write-Host ('  ' + $_.Substring($Root.Length + 1)) }
Write-Host "外すタスク ($($tasks.Count) 件):" -ForegroundColor Cyan
$tasks | ForEach-Object { Write-Host ('  ' + $_.TaskPath + $_.TaskName) }
Write-Host "消すデスクトップのアイコン ($($links.Count) 件):" -ForegroundColor Cyan
$links | ForEach-Object { Write-Host ('  ' + $_) }
Write-Host ''
if ($legacyKeep.Count) {
    Write-Host '前の版のフォルダーは、まだ使われているため残します (setup\00-check-all.cmd が示す手順をクリックすると付け替わります):' -ForegroundColor Yellow
    $legacyKeep | ForEach-Object { Write-Host ('  ' + $_) }
    Write-Host ''
}
Write-Host '※ setup フォルダーの中のログ (setup\logs) も一緒に消えます。必要なら先に別の場所へ写してください。' -ForegroundColor Yellow
if ($Interactive -and -not $Execute) {
    $answer = Read-Host '上の内容で消しますか？ (はい = y / やめる = Enter)'
    if ($answer -match '^(y|yes|はい)$') { $Execute = [switch]$true } else { Write-Host '何も変更せずに終了しました。'; Read-Host 'Enter で閉じます' | Out-Null; exit 0 }
}

if (-not $Execute) {
    Write-Host '確認だけで終了しました (何も変更していません)。消すときは -Execute を付けて管理者で実行してください。' -ForegroundColor Yellow
    exit 0
}
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) { Write-Host '-Execute は管理者の PowerShell で実行してください。' -ForegroundColor Red; if ($Interactive) { Read-Host 'Enter で閉じます' | Out-Null }; exit 1 }

$failed = 0
foreach ($t in $tasks) {
    try { Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction Stop }
    catch { $failed++; Write-Host "タスクを外せませんでした: $($t.TaskName)  $($_.Exception.Message)" -ForegroundColor Red }
}
foreach ($l in $links) {
    try { Remove-Item -LiteralPath $l -Force -ErrorAction Stop }
    catch { $failed++; Write-Host "アイコンを消せませんでした: $l  $($_.Exception.Message)" -ForegroundColor Red }
}
# setup フォルダー (このスクリプト自身を含む) は最後に消す
$self = Join-Path $Root 'setup'
foreach ($p in @($targets | Where-Object { $_ -ne $self }) + @($targets | Where-Object { $_ -eq $self })) {
    try { Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction Stop }
    catch { $failed++; Write-Host "消せませんでした: $p  $($_.Exception.Message)" -ForegroundColor Red }
}
if ($failed) { Write-Host "$failed 件を処理できませんでした。上の表示を確認してください。" -ForegroundColor Red; if ($Interactive) { Read-Host 'Enter で閉じます' | Out-Null }; exit 1 }
Write-Host '初期設定用のファイルを消しました。お客様 PC には console フォルダー (CORE SPLIT コンソールと Edge Box の部品) だけが残っています。' -ForegroundColor Green
if ($Interactive) { Read-Host 'Enter で閉じます' | Out-Null }
exit 0
