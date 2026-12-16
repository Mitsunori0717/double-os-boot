<#
.SYNOPSIS
    Edge Box をワンクリックで再起動 / 左画面に表示します。

.DESCRIPTION
    『Edge Box 再起動』 : 正常シャットダウン → 起動 → 電源 ON のときと同じ画面表示
                        (設定どおり: 左 = コンソール / 右 = 管理画面)。
                        強制電源断は行いません (収集中のデータやファイルシステムを壊しうるため)。
    『Edge Box 画面』   : 左画面にコンソールを最大化 (設定が全画面なら全画面) で表示します。
                        自動では閉じません。Edge Box が止まっていれば起動してから表示します。
                        キー: Ctrl+Alt+E。全画面は ESC で解除できます。
    『Edge Box 非表示』 : Edge Box の画面を閉じます (Edge Box は動いたまま)。キー: Ctrl+Alt+H。
    サインイン時は既定で裏起動します。最小化の設定を有効にすると、『Edge Box 画面』は通常の接続窓を復元します。

.EXAMPLE
    .\10-restart-edgebox.ps1            # 再起動 (確認あり)
    .\10-restart-edgebox.ps1 -ShowOnly  # 左画面に表示するだけ
    .\10-restart-edgebox.ps1 -HideOnly  # 画面を閉じるだけ (Edge Box は止めない)
    .\10-restart-edgebox.ps1 -Setup     # デスクトップとスタートメニューに 3 つのアイコンを作成
    .\10-restart-edgebox.ps1 -InstallConsoleHotkey # アイコンのキーが効かない PC で、現在のユーザーに Ctrl+Alt+E を登録

.NOTES
    表示と再起動には管理者権限が必要です。キーの登録と待ち受けは一般ユーザーで行います。
#>
[CmdletBinding()]
param(
    [string]$VMName = "EdgeBox",
    [switch]$ShowOnly,
    [switch]$HideOnly,
    [switch]$InstallConsoleHotkey,
    [switch]$ConsoleHotkey,
    [switch]$Setup,
    [switch]$NoConfirm
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($VMName) -or [Management.Automation.WildcardPattern]::ContainsWildcardCharacters($VMName)) {
    throw '対象 VM の正確な登録名を指定してください。'
}

$Script03 = Join-Path $PSScriptRoot "03-field-display-kiosk.ps1"

Import-Module (Join-Path $PSScriptRoot 'cpu-boot.psm1') -ErrorAction Stop

function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Show-Msg([string]$Text, [string]$Title, [string]$Icon = "Information") {
    Add-Type -AssemblyName System.Windows.Forms
    $ic = [System.Windows.Forms.MessageBoxIcon]::Information
    if ($Icon -eq "Warning") { $ic = [System.Windows.Forms.MessageBoxIcon]::Warning }
    [System.Windows.Forms.MessageBox]::Show($Text, $Title, [System.Windows.Forms.MessageBoxButtons]::OK, $ic) | Out-Null
}
function Confirm-Msg([string]$Text, [string]$Title) {
    Add-Type -AssemblyName System.Windows.Forms
    $r = [System.Windows.Forms.MessageBox]::Show($Text, $Title,
        [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    return ($r -eq [System.Windows.Forms.DialogResult]::Yes)
}

function Get-DisplayShortcutTask {
    $task = Get-ScheduledTask -TaskName EdgeBox-Console -TaskPath '\' -ErrorAction Stop
    if ($task.Actions.Count -ne 1 -or
        $task.Actions.Execute -notin 'powershell.exe', (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -or
        $task.Actions.Arguments -notmatch '(?:^|\s)-File\s+"[^"]+\\10-restart-edgebox\.ps1"\s+(?:-VMName\s+"[^"]+"\s+)?-ShowOnly\s*$') {
        throw '表示専用の EdgeBox-Console タスクを確認できません。'
    }
    return $task
}

# Explorer の .lnk からホットキーを起動できない環境だけで使用する。
# キーボードフックは使わず、Windows が Ctrl+Alt+E に対して送る WM_HOTKEY を待つ。
if ($ConsoleHotkey) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class EdgeBoxDisplayKey {
    const int Id = 1;
    [StructLayout(LayoutKind.Sequential)]
    struct MSG { public IntPtr hwnd; public uint message; public UIntPtr wParam; public IntPtr lParam; public uint time; public int x, y; public uint reserved; }
    [DllImport("user32.dll", SetLastError=true)] static extern bool RegisterHotKey(IntPtr hwnd, int id, uint modifiers, uint key);
    [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr hwnd, int id);
    [DllImport("user32.dll")] static extern int GetMessage(out MSG msg, IntPtr hwnd, uint min, uint max);
    public static bool Register() { return RegisterHotKey(IntPtr.Zero, Id, 0x4003, 0x45); } // NOREPEAT | CONTROL | ALT, E
    public static bool Wait() {
        MSG msg;
        while (GetMessage(out msg, IntPtr.Zero, 0x312, 0x312) > 0) {
            if (msg.wParam.ToUInt32() == Id && msg.lParam.ToInt64() == 0x450003) return true;
        }
        return false;
    }
    public static void Release() { UnregisterHotKey(IntPtr.Zero, Id); }
}
'@
    # .lnk から割り当てを外した直後は Explorer がまだキーを解放していないことがある。
    for ($i = 0; $i -lt 10; $i++) {
        if ([EdgeBoxDisplayKey]::Register()) { break }
        Start-Sleep -Milliseconds 250
    }
    if ($i -eq 10) { Write-Error 'Ctrl+Alt+E はすでに使用中です。'; exit 1 }
    try {
        while ([EdgeBoxDisplayKey]::Wait()) {
            try { Get-DisplayShortcutTask | Start-ScheduledTask -ErrorAction Stop }
            catch { Write-Warning $_.Exception.Message }
        }
    } finally { [EdgeBoxDisplayKey]::Release() }
    exit 0
}

function Install-ConsoleHotkey($Shell, [string]$Path) {
    $keyLink = $Shell.CreateShortcut($Path)
    $keyLink.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $keyLink.Arguments = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -ConsoleHotkey'
    $keyLink.WorkingDirectory = $PSScriptRoot
    $keyLink.Description = 'Ctrl+Alt+E で Edge Box の接続画面を表示'
    $keyLink.Save()
}

if ($Setup -or $InstallConsoleHotkey) {
    $keyPath = Join-Path ([Environment]::GetFolderPath('Startup')) 'Edge Box 画面キー.lnk'
}
if ($InstallConsoleHotkey) {
    $shell = New-Object -ComObject WScript.Shell
    Get-DisplayShortcutTask | Out-Null
    foreach ($dir in @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('Programs'))) {
        $linkPath = Join-Path $dir 'Edge Box 画面.lnk'
        if (Test-Path -LiteralPath $linkPath) {
            $link = $shell.CreateShortcut($linkPath)
            if ($link.Hotkey -in 'Alt+Ctrl+E','Ctrl+Alt+E') { $link.Hotkey = ''; $link.Save() }
        }
    }
    Install-ConsoleHotkey $shell $keyPath
    Start-Process -FilePath $keyPath
    exit 0
}

# ============================================================ -Setup: アイコンを作る

if ($Setup) {
    if (-not (Test-Admin)) { Write-Error "管理者権限で実行してください。"; exit 1 }
    $shell = New-Object -ComObject WScript.Shell
    $separateKey = Test-Path -LiteralPath $keyPath
    if ($separateKey) { Install-ConsoleHotkey $shell $keyPath }
    $defs = @(
        @{ Task = "EdgeBox-Restart"; Args = "";          Vbs = "launch-restart.vbs"
           Lnk = "Edge Box 再起動"; Desc = "Edge Box を正常に再起動して画面を表示 (強制電源断はしない)"; Icon = "shell32.dll,27"; Hotkey = "" },
        @{ Task = "EdgeBox-Console"; Args = "-ShowOnly"; Vbs = "launch-console-view.vbs"
           Lnk = "Edge Box 画面";   Desc = "左画面に Edge Box の画面を表示 (Ctrl+Alt+E。全画面は ESC で解除)"; Icon = "shell32.dll,15"; Hotkey = "CTRL+ALT+E" },
        @{ Task = "EdgeBox-Hide";    Args = "-HideOnly"; Vbs = "launch-console-hide.vbs"
           Lnk = "Edge Box 非表示"; Desc = "Edge Box の画面を閉じる (Ctrl+Alt+H。Edge Box は動いたまま)"; Icon = "shell32.dll,131"; Hotkey = "CTRL+ALT+H" }
    )
    foreach ($d in $defs) {
        if ($separateKey -and $d.Task -eq 'EdgeBox-Console') { $d.Hotkey = '' }
        # UAC 確認なしで実行できるよう、管理者権限付きタスク + wscript 経由のショートカット (黒い窓を出さない)
        $arg = ("-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSCommandPath`" -VMName `"$VMName`" " + $d.Args).Trim()
        $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $arg
        # 時間制限なし + 多重起動可。表示処理は見張り役などの常駐プロセスを残すため、タスクは「実行中」のまま
        # になる。時間制限があると 1 時間後にタスクごと (常駐プロセスも) 止められ、多重起動不可だと
        # 「実行中」の間はアイコンを押しても何も起きない (以前の設定で『Edge Box 再起動』が効かなくなっていた原因)
        $ts = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -MultipleInstances Parallel -ExecutionTimeLimit (New-TimeSpan -Seconds 0)
        Register-ScheduledTask -TaskName $d.Task -Action $action -Settings $ts -RunLevel Highest -Force | Out-Null
        $taskName = $d.Task
        $vbs = Join-Path $PSScriptRoot $d.Vbs
        Set-Content -Path $vbs -Encoding Default -Value @(
            "' $($d.Lnk) — 起動用ラッパー (黒い窓を出さない)",
            "CreateObject(""WScript.Shell"").Run ""schtasks.exe /run /tn """"$taskName"""""", 0, False")
        # 旧名 (EdgeBox ...) のアイコンは消して、新しい名前で作り直す
        $oldLnk = $d.Lnk -replace '^Edge Box', 'EdgeBox'
        foreach ($dir in @([Environment]::GetFolderPath("Desktop"), [Environment]::GetFolderPath("Programs"))) {
            Remove-Item (Join-Path $dir ($oldLnk + ".lnk")) -Force -ErrorAction SilentlyContinue
        }
        foreach ($lnkPath in @((Join-Path ([Environment]::GetFolderPath("Desktop"))  ($d.Lnk + ".lnk")),
                               (Join-Path ([Environment]::GetFolderPath("Programs")) ($d.Lnk + ".lnk")))) {
            $lnk = $shell.CreateShortcut($lnkPath)
            $lnk.TargetPath       = Join-Path $env:SystemRoot "System32\wscript.exe"
            $lnk.Arguments        = "`"$vbs`""
            $lnk.WorkingDirectory = $PSScriptRoot
            $lnk.IconLocation     = $d.Icon
            $lnk.Description      = $d.Desc
            # キー割り当てはデスクトップのアイコンだけに付ける (同じキーを 2 つのアイコンに付けると効かなくなる)
            $lnk.Hotkey = if ($d.Hotkey -and $lnkPath.StartsWith([Environment]::GetFolderPath("Desktop"), [StringComparison]::OrdinalIgnoreCase)) { $d.Hotkey } else { "" }
            $lnk.Save()
        }
        Write-Host ("『{0}』をデスクトップとスタートメニューに登録しました。" -f $d.Lnk) -ForegroundColor Green
    }
    exit 0
}

# ============================================================ 実行

if (-not (Test-Admin)) {
    Show-Msg "管理者権限が必要です。デスクトップの『Edge Box 再起動』『Edge Box 画面』アイコンから実行してください (自動で管理者になります)。" "Edge Box" "Warning"
    exit 1
}
$vm = Get-VM -Name $VMName -ErrorAction SilentlyContinue
if (-not $vm) { Show-Msg "登録 '$VMName' が見つかりません。" "Edge Box" "Warning"; exit 1 }
if (-not (Test-Path $Script03)) { Show-Msg "03-field-display-kiosk.ps1 が見つかりません。配布 ZIP 全体を新しいフォルダーへ展開し直してください。" "Edge Box" "Warning"; exit 1 }

# --- 『Edge Box 非表示』: 画面を閉じるだけ (Edge Box は動いたまま) ---
if ($HideOnly) {
    & $Script03 -VMName $VMName -HideDisplay
    exit 0
}

# --- 『Edge Box 画面』: 左画面にコンソールを表示するだけ ---
if ($ShowOnly) {
    if ([string]$vm.State -notin 'Running','Starting') {
        try { & $Script03 -VMName $VMName -ApplyResolution | Out-Null } catch { }   # 『設定』の解像度を停止中に反映
        $s11 = Join-Path $PSScriptRoot "11-io-passthrough.ps1"   # 予約された設定 (メモリの固定など) を停止中に反映
        if (Test-Path $s11) { try { & $s11 -VMName $VMName -ApplyPending | Out-Null } catch { } }
        Invoke-EdgeBoxCpuPreparation -VMName $VMName | Out-Null   # full モードなら CPU グループに固定してから起動
        try { Start-VM -VM $vm -ErrorAction Stop } catch {
            Show-Msg "Edge Box を起動できませんでした:`n$($_.Exception.Message)" "Edge Box 画面" "Warning"; exit 1
        }
    }
    # タスクバーの接続を復元、または設定に従って左画面に表示。自動では閉じない
    & $Script03 -VMName $VMName -LeftUrl console -RightUrl "" -NoSplash -KeepConsole
    exit 0
}

# --- 『Edge Box 再起動』 ---
if (-not $NoConfirm) {
    $ok = Confirm-Msg ("Edge Box ('$VMName') を再起動します。`n`n" +
        "収集が数分止まります。`n正常にシャットダウンできない場合は、何もせずに中止します。`n`nよろしいですか?") "Edge Box 再起動"
    if (-not $ok) { exit 0 }
}
Import-Module (Join-Path $PSScriptRoot 'vm-shutdown.psm1') -ErrorAction Stop
try {
    Wait-EdgeBoxShutdown -VMName $VMName -ExpectedVmId $vm.Id -TimeoutSec 180 -NextAction '停止を確認すると Edge Box を起動し直します。'
    $current = Get-VM -Id $vm.Id -ErrorAction Stop
    if ($current.Name -ne $VMName -or $current.State -ne 'Off') { throw '停止した VM の登録情報または状態が変わりました。' }
} catch {
    Show-Msg $_.Exception.Message "Edge Box 再起動" "Warning"
    exit 1
}
try { & $Script03 -VMName $VMName -ApplyResolution | Out-Null } catch { }   # 『設定』の解像度を停止中に反映
$s11 = Join-Path $PSScriptRoot "11-io-passthrough.ps1"   # 予約された設定 (メモリの固定など) を停止中に反映
if (Test-Path $s11) { try { & $s11 -VMName $VMName -ApplyPending | Out-Null } catch { } }
Invoke-EdgeBoxCpuPreparation -VMName $VMName | Out-Null   # full モードなら、停止中のいまのうちに CPU グループへ固定してから起動
try { Start-VM -VM $vm -ErrorAction Stop } catch {
    Show-Msg "Edge Box を起動できませんでした:`n$($_.Exception.Message)`n`n.\02-start-field-vm.ps1 -Repair で原因を確認できます。" "Edge Box 再起動" "Warning"
    exit 1
}
# 起動後の画面は、電源 ON のときと同じ流れで出す (設定どおり: 左=コンソール / 右=管理画面)
& $Script03 -VMName $VMName -NoSplash
exit 0
