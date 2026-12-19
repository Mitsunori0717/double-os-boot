#requires -Version 5.1
[CmdletBinding()]
param([string]$CheckAddress)

$ErrorActionPreference='Stop'
$defaultAddress='192.168.0.205'
$addressFile=Join-Path $env:LOCALAPPDATA 'EdgeBox\fsbp-ip.txt'

function Get-FsAddress([string]$Value) {
    $value=$Value.Trim()
    $parsed=$null
    if ($value -cnotmatch '^[0-9]{1,3}(\.[0-9]{1,3}){3}\z' -or
        ![Net.IPAddress]::TryParse($value,[ref]$parsed) -or $parsed.ToString() -cne $value -or
        $parsed.GetAddressBytes()[0] -in 0,127 -or $parsed.GetAddressBytes()[0] -ge 224) {
        throw 'IPv4 を半角の数字とドットで入力してください。例  192.168.0.205'
    }
    return $value
}

function Read-FsAddress([string]$Path) {
    if (!(Test-Path -LiteralPath $Path)) { return $defaultAddress }
    return Get-FsAddress ([IO.File]::ReadAllText($Path))
}

function Save-FsAddress([string]$Path,[string]$Value) {
    $address=Get-FsAddress $Value
    $null=[IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    $tmp=$Path+'.'+[guid]::NewGuid().ToString('N')
    try {
        [IO.File]::WriteAllText($tmp,$address)
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp,$Path,[NullString]::Value) }
        else { [IO.File]::Move($tmp,$Path) }
    } finally {
        if ([IO.File]::Exists($tmp)) { Remove-Item -LiteralPath $tmp }
    }
    return $address
}

function Confirm-FsConnection([string]$Value,$Vm,$Nics) {
    $address=Get-FsAddress $Value
    if ($Vm.State -ne 'Running') { throw 'Edge Box の起動後に確認してください。' }
    if (@($Nics).Count -ne 1) { throw 'EdgeBox の LAN アダプターを 1 つに特定できません。' }
    $nic=@($Nics)[0]
    $ips=@($nic.IPAddresses | Where-Object { $_ -match '^[0-9.]+$' })
    $actual=if ($ips.Count) { $ips -join ', ' } else { '未取得（起動から数分後に再確認してください）' }
    if (!$nic.Connected -or !$nic.SwitchName) {
        throw "EdgeBox の LAN は未接続です。隔離中はブラウザーを開きません。`n報告された IPv4　$actual"
    }
    if ($address -notin $ips) { throw "接続先を確認してください。`nEdge Box が報告した IPv4　$actual" }
}

if ($MyInvocation.InvocationName -eq '.') { return }
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
$title='Edge Box  |  FsBP 管理画面'

# 管理者権限を使う子プロセスでは VM の状態だけを照合する。
if ($PSBoundParameters.ContainsKey('CheckAddress')) {
    try {
        $settings=Join-Path $PSScriptRoot '..\windows-cpu-partition\cpu-partition.json'
        $config=$null
        if (Test-Path -LiteralPath $settings) {
            $config=Get-Content -LiteralPath $settings -Raw -Encoding UTF8 | ConvertFrom-Json
        }
        if ($config.VMId) {
            $vm=Get-VM -Id ([guid]$config.VMId) -ErrorAction Stop
        } else {
            $vm=Get-VM -Name EdgeBox -ErrorAction Stop
        }
        if (@($vm).Count -ne 1) { throw 'Edge Box を 1 台に特定できません。' }
        Confirm-FsConnection $CheckAddress $vm @(Get-VMNetworkAdapter -VM $vm -ErrorAction Stop)
        exit 0
    } catch {
        [void][Windows.Forms.MessageBox]::Show($_.Exception.Message,$title,'OK','Warning')
        exit 1
    }
}

$checkScript=$PSCommandPath
$form=[Windows.Forms.Form]::new()
$form.Text=$title
$form.Font=[Drawing.Font]::new('Yu Gothic UI',10)
$form.AutoScaleMode='Dpi'
$form.ClientSize=[Drawing.Size]::new(520,274)
$form.FormBorderStyle='FixedDialog'
$form.StartPosition='CenterScreen'
$form.MaximizeBox=$false

function Add-FsControl($Type,$Text,$X,$Y,$W,$H) {
    $control=New-Object ("System.Windows.Forms."+$Type)
    $control.Text=$Text
    $control.SetBounds($X,$Y,$W,$H)
    $form.Controls.Add($control)
    return $control
}

$null=Add-FsControl Label '管理画面の接続先 IPv4' 20 16 480 25
$field=Add-FsControl TextBox '' 20 45 238 30
$save=Add-FsControl Button '保存' 268 42 80 32
$reset=Add-FsControl Button '既定値に戻す' 356 42 144 32
$status=Add-FsControl Label '' 20 86 480 46
$null=Add-FsControl Label 'この Windows ユーザー用に接続先を保存します。FsBP 本体の IP や LAN は変更しません。管理画面を開くときだけ、管理者権限で EdgeBox の LAN 接続と IP の一致を確認します。' 20 134 480 76
$open=Add-FsControl Button '管理画面を開く' 190 221 188 36
$close=Add-FsControl Button '閉じる' 388 221 112 36
$close.DialogResult='Cancel'
$form.CancelButton=$close
function Show-FsAddress([string]$Address) {
    $field.Text=$Address
    $status.Text="現在の接続先　https://$Address/"
    $open.Enabled=$true
}
$field.add_TextChanged({ $open.Enabled=$false; $status.Text='変更を反映するには「保存」を押してください。' })
$save.add_Click({
    try { Show-FsAddress (Save-FsAddress $addressFile $field.Text) }
    catch { $status.Text=$_.Exception.Message }
})
$reset.add_Click({ $field.Text=$defaultAddress; $save.PerformClick() })
$open.add_Click({
    try {
        $address=Get-FsAddress $field.Text
        if ($address -cne (Read-FsAddress $addressFile)) { throw '設定が変更されました。開き直してください。' }
        $argsLine='-NoProfile -STA -ExecutionPolicy Bypass -File "'+$checkScript+'" -CheckAddress '+$address
        $check=Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList $argsLine -Verb RunAs -WindowStyle Hidden -PassThru -Wait
        if ($check.ExitCode -eq 0) { Start-Process -FilePath "https://$address/" }
    } catch { $status.Text=$_.Exception.Message }
})
try { Show-FsAddress (Read-FsAddress $addressFile) }
catch { $open.Enabled=$false; $status.Text='保存済み IP を読めません。入力して保存するか、既定値に戻してください。' }
try { [void]$form.ShowDialog() } finally { $form.Dispose() }
