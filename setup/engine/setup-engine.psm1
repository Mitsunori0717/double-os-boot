#requires -Version 5.1
# 判定と実行を分離する。進捗の記録を「設定済み」の根拠にしない。
# setup\engine\ にある。設定・ログ・進捗は setup\ に置き、Root は一式の最上位 (setup と console の親)。
$script:SetupDir = Split-Path $PSScriptRoot -Parent
$script:Root = Split-Path $script:SetupDir -Parent
$script:TaskName = 'EdgeBox-Setup-Resume'
$script:RunDir = $null
$script:Settings = @{}
$script:ResumeMode = $false
$script:HyperVFeatures = @('Microsoft-Hyper-V-All','Microsoft-Hyper-V-Management-PowerShell')
$script:HyperVRestart = $null
$script:SettingsLoadError = ''

function Get-SetupSteps {
    @(
        @{ Id='14'; Name='BIOS を最新にする'; Order='01'; Batch='01-bios.cmd'; Depends=@(); Help='ASUS (標準機種 TUF GAMING B760-PLUS) は最新版を自動で照会・ダウンロードし、BIOS 画面の EZ Flash 3 で書き込みます。ほかのメーカーはサポートページで確認。更新後は BIOS で VT-x と VT-d が有効か確認し、00-check-all.cmd を実行してください。' },
        @{ Id='02'; Name='EdgeBox の動作環境'; Order='03'; Batch='03-hyperv.cmd'; Depends=@(); Help='再起動待ちの場合は作業を保存して Windows を再起動し、手順 03 を再実行します。解消しない場合は Windows のエディション、BIOS の VT-x、EdgeBox の管理機能を確認してください。' },
        @{ Id='05'; Name='Edge Box の作成・接続'; Order='04'; Batch='04-edgebox-vm.cmd'; Depends=@('02'); Help='Edge Box の物理ディスクとライン側 LAN を確認。候補が複数なら表示された番号を選択。別の登録先で使用中の接続は自動で外しません。' },
        @{ Id='06'; Name='自動サインイン'; Order='05'; Batch='05-auto-logon.cmd'; Depends=@(); Help='Windows のアカウントとパスワード（PIN ではありません）を確認し、このバッチを再実行。パスワードはログや JSON に保存しません。' },
        @{ Id='09'; Name='自動起動・左画面表示'; Order='06'; Batch='06-autostart.cmd'; Depends=@('02','05'); Help='04 の Edge Box 作成を完了してください。タスクの実行先・ユーザー・CPU 起動タスクとの整合をこのバッチで修復します。' },
        @{ Id='10'; Name='CPU の完全分離'; Order='07'; Batch='07-cpu-partition.cmd'; Depends=@('02','05'); Help='再起動待ちなら PC を再起動。tools\\CpuGroups.exe と cpu-partition-log.txt を確認。コア不足・構成不明なら「CPU割り当て」で計画を選んで適用後、再実行してください。' },
        @{ Id='11'; Name='操作アイコン'; Order='08'; Batch='08-shortcuts.cmd'; Depends=@('02'); Help='一式の配置先とログオン中のユーザーを確認。この番号を再実行すると不足・古いリンクを修復します。' },
        @{ Id='12'; Name='Windows Update の自動再起動抑止'; Order='02'; Batch='02-windows-update-lock.cmd'; Depends=@(); Help='管理者権限と組織の更新ポリシーを確認。詳細は windows-update-lock.log。手動更新は 12-windows-update.ps1 -UpdateNow。' },
        @{ Id='13'; Name='通知・スリープの抑止'; Order='09'; Batch='09-quiet-windows.cmd'; Depends=@(); Help='組織のポリシーと電源設定を確認。13-quiet-windows.ps1 -Status でも確認できます。' }
    )
}
function Get-SetupBatchLabel($Step, [switch]$FullPath) {
    # 03・04 は画面に手順番号を表示し、results.json の実行先には実ファイル名を残す。
    if ($Step.Order -in @('03','04')) { return "手順 $($Step.Order)" }
    if ($FullPath) { return (Join-Path $script:SetupDir $Step.Batch) }
    return $Step.Batch
}
function New-SetupState([string]$State, [string]$Detail) {
    [pscustomobject]@{ State=$State; Detail=$Detail }
}
function Get-SetupRequiredFiles([string]$Step='All') {
    $files=@{
        '14'=@('setup\windows-host\14-bios-update.ps1')
        '02'=@()
        '05'=@('setup\windows-host\01-create-field-vm.ps1','console\windows-host\vm-create-safety.psm1')
        '06'=@('setup\windows-host\06-auto-logon.ps1')
        '09'=@('console\windows-host\03-field-display-kiosk.ps1','setup\windows-host\build-startup-cover.ps1','setup\windows-host\startup-cover.cs','console\windows-host\cpu-boot.psm1','console\windows-host\vm-shutdown.psm1','console\windows-host\session-shutdown.cs')
        '10'=@('console\windows-cpu-partition\cpu-partition.ps1','console\windows-cpu-partition\cpu-tool.psm1','setup\engine\cpu-topology.cs')
        '11'=@('setup\windows-host\00-field-launcher.ps1','setup\windows-host\01-create-field-vm.ps1','console\windows-host\02-start-field-vm.ps1','console\windows-host\03-field-display-kiosk.ps1','setup\windows-host\build-startup-cover.ps1','setup\windows-host\startup-cover.cs','setup\windows-host\08-settings-console.ps1','console\windows-host\05-shutdown-all.ps1','console\windows-host\vm-shutdown.psm1','console\windows-host\10-restart-edgebox.ps1','console\windows-host\11-io-passthrough.ps1','console\windows-cpu-partition\cpu-console.ps1','console\windows-cpu-partition\cpu-monitor.ps1','console\windows-cpu-partition\cpu-partition.ps1','console\windows-cpu-partition\cpu-apps.ps1','console\windows-cpu-partition\cpu-ui-theme.ps1')
        '12'=@('setup\windows-host\12-windows-update.ps1','setup\windows-host\host-restart-policy.psm1','setup\windows-host\service-restart-policy.psm1','setup\windows-host\service-restart-policy.cs')
        '13'=@('setup\windows-host\13-quiet-windows.ps1','setup\windows-host\host-restart-policy.psm1')
    }
    $required=@('setup\engine\setup-all.ps1','setup\engine\setup-engine.psm1','setup\engine\run-child.ps1')
    foreach ($id in $files.Keys) { if ($Step -eq 'All' -or $Step -eq $id) { $required+=@($files[$id]) } }
    if ($Step -eq 'All' -or $Step -eq '11') { $required+=@('console\windows-host\vm-create-safety.psm1','console\windows-host\cpu-boot.psm1','console\windows-cpu-partition\cpu-tool.psm1') }
    $required | Sort-Object -Unique
}
function Get-SetupMissingFiles([string]$Step='All') {
    foreach ($relative in @(Get-SetupRequiredFiles $Step)) {
        if (-not (Test-Path -LiteralPath (Join-Path $script:Root $relative) -PathType Leaf)) { $relative }
    }
}
function Test-SetupAdmin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Read-SetupJson([string]$Path) {
    if (Test-Path -LiteralPath $Path) { Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop }
}
function Get-SetupBootId { (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime.ToUniversalTime().ToString('o') }
function Get-SetupTask([string]$Name) {
    # 一覧取得の権限エラーを「タスクなし」と誤判定しない。
    @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskName -eq $Name -and $_.TaskPath -eq '\' }) | Select-Object -First 1
}
function Test-SetupTask([string]$Name, [string]$Script, [string]$Argument = '', [switch]$Logon, [switch]$Boot, [string]$ExactAction = '') {
    $t = Get-SetupTask $Name
    if (-not $t -or -not $t.Settings.Enabled -or [string]$t.Principal.RunLevel -notin @('Highest','1')) { return $false }
    $scriptPath=Join-Path $script:Root $Script
    $fileValue='"'+[regex]::Escape($scriptPath)+'"'
    if ($scriptPath -notmatch '\s') { $fileValue+='|'+[regex]::Escape($scriptPath) }
    $filePattern='(?i)(?:^|\s)-File\s+(?:'+$fileValue+')(?=\s|$)'
    $allowedExecutables=@('powershell.exe',(Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'),(Join-Path $PSHOME 'powershell.exe'))
    $a = @($t.Actions | Where-Object {
        [Environment]::ExpandEnvironmentVariables([string]$_.Execute) -in $allowedExecutables -and
        [string]$_.Arguments -match $filePattern -and
        (-not $Argument -or [string]$_.Arguments -match ('(?i)(?:^|\s)'+[regex]::Escape($Argument)+'(?=\s|$)'))
    })
    if (-not $a.Count) { return $false }
    if ($ExactAction -and (@($t.Actions).Count -ne 1 -or [string]$a[0].Arguments -ne $ExactAction)) { return $false }
    if ($Boot) {
        if ($Name -eq 'CpuPartition-Boot') {
            Import-Module (Join-Path $script:Root 'console\windows-cpu-partition\cpu-tool.psm1') -ErrorAction Stop
            if (-not (Test-EdgeBoxBootRepeat $t)) { return $false }
        }
        $enabledBoot = @($t.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskBootTrigger' -and $_.Enabled })
        if (-not $enabledBoot.Count -or $t.Principal.UserId -notin @('SYSTEM','NT AUTHORITY\SYSTEM','S-1-5-18') -or
            @($t.Actions).Count -ne 1 -or $a[0].Arguments -match '(?i)(?:^|\s)-PrepareOnly(?:\s|$)') { return $false }
    }
    if ($Logon) {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $tr = @($t.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' -and $_.Enabled })
        $matching = @($tr | Where-Object {
            $u = [string]$_.UserId
            $u -eq $sid -or $u -eq $env:USERNAME -or $u -eq "$env:USERDOMAIN\$env:USERNAME"
        })
        if (-not $matching.Count) { return $false }
    }
    return $true
}
function Get-SetupVM {
    $all = @(Get-VM -ErrorAction Stop)
    if ($script:SettingsLoadError) { throw $script:SettingsLoadError }
    if ($script:Settings.VMName) {
        $matches=@($all | Where-Object Name -eq $script:Settings.VMName)
        if ($matches.Count -gt 1) { throw '同名の登録が複数あり、対象を特定できません。' }
        if ($script:Settings.VMId -and ($matches.Count -ne 1 -or [string]$matches[0].Id -ne [string]$script:Settings.VMId)) {
            throw '選択した EdgeBox の登録 ID が一致しないか、登録が見つかりません。別の登録には切り替えません。'
        }
        if ($matches.Count) {
            if (-not $script:Settings.VMId) { $script:Settings.VMId=[string]$matches[0].Id }
            return $matches[0]
        }
        return
    }
    if ($script:Settings.VMId) { throw 'EdgeBox の登録 ID に対応する登録名がありません。settings.json を確認してください。' }
    $named = @($all | Where-Object Name -eq 'EdgeBox')
    $found = @($all | Where-Object { @(Get-VMHardDiskDrive -VMName $_.Name -ErrorAction Stop | Where-Object { $null -ne $_.DiskNumber }).Count -gt 0 })
    if ($named.Count -or $found.Count) { throw '既存の登録は自動で選択しません。対象を確認し、setup\settings.json に EdgeBox の登録名を指定してください。' }
}
function Assert-SetupDiskIdentity($Disk) {
    if (-not $Disk -or [string]::IsNullOrWhiteSpace([string]$Disk.UniqueId)) { throw 'ディスクの一意 ID を確認できません。自動設定を保留します。' }
    if ($script:Settings.DiskUniqueId -and [string]$Disk.UniqueId -ne [string]$script:Settings.DiskUniqueId) {
        throw '接続ディスクの一意 ID が選択済み DiskUniqueId と一致しません。ディスクを自動変更しません。'
    }
}
function Test-SetupMountedPartition($Partition) {
    if ($Partition.DriveLetter) { return $true }
    foreach ($path in @($Partition.AccessPaths)) {
        if ($path -and [string]$path -notmatch '^\\\\\?\\Volume\{[^}]+\}\\$') { return $true }
    }
    return $false
}
function ConvertTo-SetupNicGuid([string]$Value) {
    $parsed=[guid]::Empty
    if (-not [guid]::TryParse($Value,[ref]$parsed)) { throw '物理 LAN の GUID を確認できません。' }
    $parsed.ToString('D')
}
function Assert-SetupSwitchIdentity($Switch) {
    if ($script:Settings.SwitchId -and [string]$Switch.Id -ne [string]$script:Settings.SwitchId) {
        throw '接続先の外部スイッチが選択済み SwitchId と一致しません。接続先を自動変更しません。'
    }
    if ($script:Settings.NetAdapterGuid) {
        $guids=@($Switch.NetAdapterInterfaceGuid) + @($Switch.NetAdapterInterfaceGuids)
        $expected=ConvertTo-SetupNicGuid ([string]$script:Settings.NetAdapterGuid)
        $matches=@($guids | Where-Object { $_ -and (ConvertTo-SetupNicGuid ([string]$_)) -eq $expected })
        if (-not $matches.Count) { throw '外部スイッチの物理 LAN が選択済み NetAdapterGuid と一致することを確認できません。' }
    }
}
function Get-SetupCpuConfig { Read-SetupJson (Join-Path $script:Root 'console\windows-cpu-partition\cpu-partition.json') }
function Get-SetupBcd {
    $out = & bcdedit.exe /enum '{current}' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw 'BCD を読めません。管理者として再実行してください。' }
    $n=0; $s=''
    if ($out -match '(?m)^\s*hypervisorrootproc\s+(\S+)') { $n=[Convert]::ToInt32($Matches[1], $(if ($Matches[1] -match '^0x') {16} else {10})) }
    if ($out -match '(?m)^\s*hypervisorschedulertype\s+(\S+)') { $s=$Matches[1].ToLowerInvariant() }
    [pscustomobject]@{ RootProc=$n; Scheduler=$s }
}
function Get-SetupScheduler {
    $ev = Get-WinEvent -FilterHashtable @{ProviderName='Microsoft-Windows-Hyper-V-Hypervisor';Id=2} -MaxEvents 1 -ErrorAction Stop
    $boot = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime
    if ($ev.TimeCreated -lt $boot.AddSeconds(-5)) { throw '今回の Windows 起動時の CPU 制御方式を確認できません。' }
    switch ([int]$ev.Properties[0].Value) { 1 {'classic'} 2 {'classic'} 3 {'core'} 4 {'root'} default {'unknown'} }
}
function Get-SetupCpuGroupOutput([string]$Exe, [string[]]$Arguments) {
    Assert-EdgeBoxCpuTool $Exe
    $output=& $Exe @Arguments 2>&1 | Out-String
    [pscustomobject]@{Output=$output;ExitCode=$LASTEXITCODE}
}
function Get-SetupCpuState {
    $cfg = Get-SetupCpuConfig
    if (-not $cfg -or $cfg.Mode -ne 'full') { return (New-SetupState NeedsWork '完全分離が未設定です。既存の割り当てがあれば引き継ぎます。') }
    $vm = Get-SetupVM
    if (-not $vm -or $cfg.VMName -ne $vm.Name) { return (New-SetupState NeedsWork 'CPU 計画の登録名と実際の対象が一致していません。') }
    if ($cfg.VMId -and [guid]$cfg.VMId -ne [guid]$vm.Id) { throw 'CPU 計画と選択した EdgeBox の登録 ID が異なります。対象を確認してください。' }
    if (-not $cfg.VMId -or $cfg.ManageVmStart -ne $true -or [string]$vm.AutomaticStartAction -ne 'Nothing') {
        return (New-SetupState NeedsWork 'CPU の固定後に EdgeBox が起動するよう、対象と起動方法を登録します。')
    }
    $hostLps = @($cfg.HostLps | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ } | Sort-Object)
    $guestLps = @($cfg.GuestLps | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ } | Sort-Object)
    if (-not $hostLps.Count -or -not $guestLps.Count -or ($hostLps -join ',') -ne ((0..($hostLps.Count-1)) -join ',') -or
        $guestLps[0] -lt $hostLps.Count -or @($guestLps | Select-Object -Unique).Count -ne $guestLps.Count) {
        throw 'CPU 計画の Windows・Edge Box 用の論理 CPU 番号を確認してください。'
    }
    $bootTask = Test-SetupTask 'CpuPartition-Boot' 'console\windows-cpu-partition\cpu-partition.ps1' '-BootApply' -Boot
    $bcd = Get-SetupBcd
    $expected = if ($cfg.Scheduler) { [string]$cfg.Scheduler } else { 'core' }
    if ($bcd.RootProc -ne $hostLps.Count -or $bcd.Scheduler -ne $expected -or -not $bootTask) {
        return (New-SetupState NeedsWork 'BCD または CPU 起動タスクが計画と一致していません。')
    }
    $sched = Get-SetupScheduler
    $schedOk = $expected -in 'core','classic' -and ($sched -eq $expected -or ($expected -eq 'core' -and $sched -eq 'classic'))
    if ([Environment]::ProcessorCount -ne $bcd.RootProc -or -not $schedOk) {
        return (New-SetupState RebootRequired 'BCD は設定済みですが、現在の CPU 数・スケジューラに反映されていません。')
    }
    $st = Read-SetupJson (Join-Path $script:Root 'console\windows-cpu-partition\cpu-full-status.json')
    $boot = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime
    # 古い Bound=true を信用しない。現在の起動の状態と CPU グループを読み取りで照合する。
    $exe = Join-Path $script:Root 'console\windows-cpu-partition\tools\CpuGroups.exe'
    if (-not (Test-Path -LiteralPath $exe)) { return (New-SetupState NeedsWork 'CpuGroups.exe がありません。') }
    Import-Module (Join-Path $script:Root 'console\windows-cpu-partition\cpu-tool.psm1') -ErrorAction Stop
    $groupId='b0edb0ed-c01e-4a11-8000-0000000000e1'
    $fresh = Test-EdgeBoxFullStatus $st $cfg ($boot.ToUniversalTime().Ticks.ToString([Globalization.CultureInfo]::InvariantCulture))
    $topology=Get-SetupCpuGroupOutput $exe @('GetCpuTopology')
    if ($topology.ExitCode -ne 0 -or -not (Test-GuestCoresExclusive $topology.Output $hostLps $guestLps)) {
        throw 'ゲスト用の物理コアと RootVpIndex を確認できません。'
    }
    if (@(Get-VM -ErrorAction Stop | Where-Object { $_.Id -ne $vm.Id -and [string]$_.State -notin 'Off','Saved' }).Count) {
        throw '別の登録先が稼働中か、状態を確認できません。専用機の構成を確認してください。'
    }
    $membership=Get-SetupCpuGroupOutput $exe @('GetVmGroup',('/VmName:'+$vm.Name))
    if ($membership.ExitCode -ne 0) { throw 'CPU グループへの所属を照会できません。' }
    $group=Resolve-EdgeBoxVmGroupId $membership.Output ([guid]$vm.Id)
    if ($group -ne $groupId -or -not $fresh) {
        return (New-SetupState NeedsWork '今回の起動で EdgeBox が CPU グループに固定されたことを確認できません。')
    }
    $groups=Get-SetupCpuGroupOutput $exe @('GetGroups')
    if ($groups.ExitCode -ne 0) { throw 'CPU グループの論理 CPU 番号を照会できません。' }
    $members=Get-SetupCpuGroupOutput $exe @('GetGroupVms',('/GroupId:'+$groupId))
    if ($members.ExitCode -ne 0 -or -not (Test-EdgeBoxGroupMembers $members.Output $groupId $vm.Id $true)) {
        throw 'EdgeBox が CPU グループを専有していることを確認できません。'
    }
    $affinity=Resolve-EdgeBoxCpuGroup $groups.Output ([guid]$groupId) $guestLps
    if (-not $affinity.Exists -or ($affinity.Lps -join ',') -ne ($guestLps -join ',') -or
        [int](Get-VMProcessor -VM $vm -ErrorAction Stop).Count -ne $guestLps.Count) {
        return (New-SetupState NeedsWork 'CPU グループの論理 CPU 番号または EdgeBox のプロセッサ数が計画と異なります。')
    }
    New-SetupState Done 'Windows の CPU 制限、EdgeBox に割り当てた論理 CPU 番号、起動順を確認しました。'
}
function Get-SetupShortcutVMName {
    $vm=Get-SetupVM
    $name=if ($vm) { $vm.Name } elseif ($script:Settings.VMName) { $script:Settings.VMName } else { 'EdgeBox' }
    # 一部のアイコンだけが登録される前に、全タスクで使える名前を確かめる。
    if ([string]::IsNullOrWhiteSpace($name) -or $name -match '["\r\n]|\\$' -or [Management.Automation.WildcardPattern]::ContainsWildcardCharacters($name)) {
        throw 'EdgeBox の正確な登録名を指定してください。'
    }
    return $name
}
function Test-SetupLinkElevation([string]$Path) {
    # WScript.Shell から見えない Shell Link の RunAsUser フラグ。
    $bytes=[IO.File]::ReadAllBytes($Path)
    return ($bytes.Length -lt 0x4c -or ($bytes[0x15] -band 0x20) -ne 0)
}
function Test-SetupLink($Shell,[string]$Path,[string]$Target,[string]$Arguments,[string]$Directory,[string]$Hotkey,[int]$Style) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    try {
        if (Test-SetupLinkElevation $Path) { return $false }
        $link=$Shell.CreateShortcut($Path)
    } catch { return $false }
    # WScript.Shell は Ctrl+Alt+E を Alt+Ctrl+E の順で返す場合がある。
    $key=[string]$link.Hotkey -replace '^Alt\+Ctrl\+','Ctrl+Alt+'
    return ($link.TargetPath -eq $Target -and $link.Arguments -eq $Arguments -and
            $link.WorkingDirectory -eq $Directory -and $key -eq $Hotkey -and $link.WindowStyle -eq $Style)
}
function Get-SetupShortcutState([string]$VMName,$Shell,[string]$Desktop,[string]$Programs,[string]$Startup) {
    $system=Join-Path $env:SystemRoot 'System32'
    $keyPath=Join-Path $Startup 'Edge Box 画面キー.lnk'
    $separateKey=Test-Path -LiteralPath $keyPath -PathType Leaf
    if ($separateKey) {
        $dir=Join-Path $script:Root 'console\windows-host'
        $exe=Join-Path $system 'WindowsPowerShell\v1.0\powershell.exe'
        $keyArgs='-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "'+(Join-Path $dir '10-restart-edgebox.ps1')+'" -ConsoleHotkey'
        if (-not (Test-SetupLink $Shell $keyPath $exe $keyArgs $dir '' 1)) {
            return (New-SetupState NeedsWork 'スタートアップの「Edge Box 画面キー」のリンク先または引数を修復します。')
        }
    }
    $defs=@(
        @{Task='EdgeBox-Launcher'; Script='setup\windows-host\00-field-launcher.ps1'; Link='Edge Box 起動.lnk'},
        @{Task='EdgeBox-Settings-Console'; Script='setup\windows-host\08-settings-console.ps1'; Link='設定.lnk'},
        @{Task='EdgeBox-Shutdown-All'; Script='console\windows-host\05-shutdown-all.ps1'; Link='全部シャットダウン.lnk'},
        @{Task='EdgeBox-Restart'; Script='console\windows-host\10-restart-edgebox.ps1'; Link='Edge Box 再起動.lnk'; Vbs='launch-restart.vbs'},
        @{Task='EdgeBox-Console'; Script='console\windows-host\10-restart-edgebox.ps1'; Link='Edge Box 画面.lnk'; Vbs='launch-console-view.vbs'; Mode=' -ShowOnly'; Key='Ctrl+Alt+E'},
        @{Task='EdgeBox-Hide'; Script='console\windows-host\10-restart-edgebox.ps1'; Link='Edge Box 非表示.lnk'; Vbs='launch-console-hide.vbs'; Mode=' -HideOnly'; Key='Ctrl+Alt+H'},
        @{Task='CpuPartition-Console'; Script='console\windows-cpu-partition\cpu-console.ps1'; Link='CPU割り当て.lnk'; Vbs='launch-console.vbs'},
        @{Task='CpuPartition-Monitor'; Script='console\windows-cpu-partition\cpu-monitor.ps1'; Link='Edge Box 監視.lnk'; Vbs='launch-monitor.vbs'}
    )
    foreach ($d in $defs) {
        # 表示・非表示・再起動は同じスクリプト。引数の不足、取り違え、余分な操作も検出する。
        $file=Join-Path $script:Root $d.Script
        $dir=Split-Path $file -Parent
        $action='-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "'+$file+'"'
        if ($d.Task -eq 'EdgeBox-Launcher') { $action='-NoProfile -ExecutionPolicy Bypass -File "'+$file+'" -NoConfirm' }
        $action+=' -VMName '+(ConvertTo-SetupArgument $VMName)+$d.Mode
        if (-not (Test-SetupTask $d.Task $d.Script -ExactAction $action)) {
            return (New-SetupState NeedsWork ('タスクが不足しているか、実行内容または登録先が異なります。'+$d.Task))
        }
        if ($d.Vbs) {
            $vbs=Join-Path $dir $d.Vbs
            $expected='CreateObject("WScript.Shell").Run "schtasks.exe /run /tn ""'+$d.Task+'""", 0, False'
            if (-not (Test-Path -LiteralPath $vbs -PathType Leaf)) { return (New-SetupState NeedsWork ('起動ファイル不足: '+$d.Vbs)) }
            $commands=@(Get-Content -LiteralPath $vbs -Encoding Default -ErrorAction Stop | Where-Object { $_ -notmatch "^\s*('|$)" })
            if ($commands.Count -ne 1 -or $commands[0].Trim() -ne $expected) {
                return (New-SetupState NeedsWork ('起動ファイルの実行行が不正です: '+$d.Vbs))
            }
            $target=Join-Path $system 'wscript.exe'
            $params='"'+$vbs+'"'
            $style=1
            if (-not (Test-SetupLink $Shell (Join-Path $Programs $d.Link) $target $params $dir '' $style)) {
                return (New-SetupState NeedsWork ('スタートメニューのアイコンを修復します: '+$d.Link))
            }
        } else {
            $target=Join-Path $system 'schtasks.exe'
            $params='/run /tn "'+$d.Task+'"'
            $style=7
        }
        $key=if ($separateKey) { '' } else { [string]$d.Key }
        if (-not (Test-SetupLink $Shell (Join-Path $Desktop $d.Link) $target $params $dir $key $style)) {
            return (New-SetupState NeedsWork ('デスクトップのアイコンまたはキー割り当てを修復します: '+$d.Link))
        }
    }
    New-SetupState Done '操作アイコン、起動ファイル、キー割り当てと実行タスクを確認しました。'
}
function Get-SetupStepState([string]$Id) {
    try {
        if (-not (Test-SetupAdmin)) { return (New-SetupState Unknown '管理者権限がないため確認できません。未設定とは判定しません。') }
        if ($script:SettingsLoadError -and $Id -in @('05','09','10','11')) { return (New-SetupState Unknown $script:SettingsLoadError) }
        switch ($Id) {
            '02' {
                # DISM can already report Enabled before the module is available.
                if ($script:HyperVRestart) {
                    return (New-SetupState RebootRequired "EdgeBox の動作環境を有効にするには、Windows の再起動が必要です。")
                }
                foreach ($name in $script:HyperVFeatures) {
                    $f=Get-WindowsOptionalFeature -Online -FeatureName $name -ErrorAction Stop
                    $featureLabel = if ($name -eq $script:HyperVFeatures[0]) { 'EdgeBox の実行機能' } else { 'EdgeBox の管理機能' }
                    if ([string]$f.State -match 'Pending') { return (New-SetupState RebootRequired "${featureLabel}の変更を反映するため再起動が必要です。") }
                    if ([string]$f.State -ne 'Enabled') { return (New-SetupState NeedsWork "${featureLabel}の状態は $($f.State) です。") }
                }
                if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) { return (New-SetupState NeedsWork 'EdgeBox の管理機能は有効ですが、管理コマンドを読み込めません。') }
                if (-not (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).HypervisorPresent) { return (New-SetupState RebootRequired 'EdgeBox の実行機能が起動していません。BIOS の VT-x と Windows の起動設定を確認してください。') }
                if ((Get-Service vmms -ErrorAction Stop).Status -ne 'Running') { return (New-SetupState NeedsWork 'EdgeBox の管理サービスが停止しています。') }
                $null = @(Get-VM -ErrorAction Stop)
                return (New-SetupState Done 'EdgeBox の実行機能と管理サービスが利用できます。')
            }
            '05' {
                $vm = Get-SetupVM
                if (-not $vm) {
                    if (-not $script:Settings.DiskUniqueId -and -not @(Get-SetupDiskCandidates).Count) {
                        return (New-SetupState Waiting 'Edge Box (FsBP) 用の 2 台目のストレージが見つかりません。空のストレージで構いません。つないでから、この手順をもう一度クリックしてください。')
                    }
                    return (New-SetupState NeedsWork 'EdgeBox が登録されていません。')
                }
                $d = @(Get-VMHardDiskDrive -VMName $vm.Name -ErrorAction Stop | Where-Object { $null -ne $_.DiskNumber })
                if ($d.Count -ne 1) { return (New-SetupState NeedsWork '物理ディスクが未接続、または複数接続されています。') }
                $disk = Get-Disk -Number $d[0].DiskNumber -ErrorAction Stop
                Assert-SetupDiskIdentity $disk
                if ($disk.IsBoot -or $disk.IsSystem -or -not $disk.IsOffline) { return (New-SetupState NeedsWork '対象ディスクが Windows と共有されているか、オフラインではありません。') }
                $net = @(Get-VMNetworkAdapter -VMName $vm.Name -ErrorAction Stop | Where-Object { $_.SwitchName })
                $ext = @($net | ForEach-Object { Get-VMSwitch -Name $_.SwitchName -ErrorAction Stop } | Where-Object SwitchType -eq External)
                if (-not $ext.Count) { return (New-SetupState NeedsWork 'ライン側の外部スイッチへ未接続です。') }
                if ($script:Settings.SwitchId -or $script:Settings.NetAdapterGuid) {
                    if ($ext.Count -ne 1) { throw '外部 LAN 接続が複数あり、選択済み接続先を一意に確認できません。' }
                    Assert-SetupSwitchIdentity $ext[0]
                }
                if ([string](Get-VMFirmware -VMName $vm.Name -ErrorAction Stop).SecureBoot -ne 'Off' -or [string]$vm.AutomaticStopAction -ne 'ShutDown' -or [string]$vm.CheckpointType -ne 'Disabled') {
                    return (New-SetupState NeedsWork 'セキュアブート・チェックポイント・正常終了の設定に不足があります。')
                }
                $script:Settings.DiskUniqueId=[string]$disk.UniqueId
                if ($ext.Count -eq 1) { $script:Settings.SwitchId=[string]$ext[0].Id }
                return (New-SetupState Done ("登録 '$($vm.Name)' の物理ディスクと外部 LAN、正常終了設定を確認しました。" + (Get-SetupFsbpText $disk)))
            }
            '06' {
                $w = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' -ErrorAction Stop
                if ($w.AutoAdminLogon -eq '1' -and $w.DefaultUserName) { return (New-SetupState Done '自動サインインの登録あり。実際のサインイン成功は次回起動時に確認してください。') }
                return (New-SetupState NeedsWork '自動サインインは未登録です。初回だけパスワード入力が必要です。')
            }
            '09' {
                $vm=Get-SetupVM; $cfg=Get-SetupCpuConfig
                # サインイン時は画面を出さず裏で起動する (-Background)。旧版の起動中画面のタスクは残さない
                $main=(Test-SetupTask 'EdgeBox-Display-Kiosk' 'console\windows-host\03-field-display-kiosk.ps1' ("-VMName `""+$vm.Name+'"') -Logon) -and
                      (Test-SetupTask 'EdgeBox-Display-Kiosk' 'console\windows-host\03-field-display-kiosk.ps1' '-Background' -Logon)
                $noSplash=-not (Get-SetupTask 'EdgeBox-Display-Kiosk-Splash')
                $cpuOwnsStart = $vm -and $cfg -and $cfg.Mode -eq 'full' -and $cfg.VMName -eq $vm.Name
                if ($main -and $noSplash -and $cpuOwnsStart) { return (New-SetupState Done 'サインイン時の裏起動を確認しました。完全分離時の EdgeBox の起動方法は手順 07 で確認します。') }
                if ($main -and $noSplash -and $vm -and [string]$vm.AutomaticStartAction -eq 'Start') { return (New-SetupState Done 'サインイン時の裏起動と EdgeBox の自動起動を確認しました。') }
                return (New-SetupState NeedsWork 'サインイン時の裏起動タスクと EdgeBox の起動設定を修復します。')
            }
            '10' { return (Get-SetupCpuState) }
            '11' {
                $shell=New-Object -ComObject WScript.Shell
                return (Get-SetupShortcutState (Get-SetupShortcutVMName) $shell ([Environment]::GetFolderPath('Desktop')) ([Environment]::GetFolderPath('Programs')) ([Environment]::GetFolderPath('Startup')))
            }
            '14' {
                $b=& (Join-Path $script:Root 'setup\windows-host\14-bios-update.ps1') -Inspect
                if ($b.State -notin @('Done','NeedsWork','Unknown') -or -not $b.Detail) { throw 'BIOS の状態を確認できません。' }
                return (New-SetupState $b.State $b.Detail)
            }
            '12' {
                $lock=& (Join-Path $script:Root 'setup\windows-host\12-windows-update.ps1') -Inspect
                if ($lock.State -notin @('Done','NeedsWork','Unknown') -or -not $lock.Detail) { throw 'Windows Update の抑止状態を確認できません。' }
                return (New-SetupState $lock.State $lock.Detail)
            }
            '13' {
                Import-Module (Join-Path $script:Root 'setup\windows-host\host-restart-policy.psm1') -ErrorAction Stop
                if (-not (Test-EdgeBoxCrashRestartBlocked)) { return (New-SetupState NeedsWork 'システム障害時の自動再起動禁止が未設定です。') }
                $a=Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement' -ErrorAction SilentlyContinue
                $b=Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\PushNotifications' -ErrorAction SilentlyContinue
                $power=& powercfg.exe /getactivescheme 2>&1 | Out-String
                if ($LASTEXITCODE -ne 0) { throw '電源プランを照会できません。' }
                if ($a.ScoobeSystemSettingEnabled -eq 0 -and $b.ToastEnabled -eq 0 -and $power.Contains('Edge Box 常時稼働')) { return (New-SetupState Done '通知抑止と常時稼働用の電源プランを確認しました。') }
                return (New-SetupState NeedsWork '通知・スリープ抑止の設定が不足しています。')
            }
        }
    } catch { return (New-SetupState Unknown $_.Exception.Message) }
}
function Write-SetupLog([string]$Message) {
    Write-Host $Message
    if ($script:RunDir) { Add-Content -LiteralPath (Join-Path $script:RunDir 'summary.txt') -Value $Message -Encoding UTF8 }
}
function Save-SetupSettings {
    $script:Settings | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $script:SetupDir 'settings.json') -Encoding UTF8
}
function Select-SetupItem([array]$Items, [string]$Label) {
    if ($Items.Count -eq 1) { return $Items[0] }
    if ($script:ResumeMode -or -not [Environment]::UserInteractive) { throw "$Label の選択が必要です。手順 04 を手動で実行してください。" }
    for ($i=0;$i -lt $Items.Count;$i++) { Write-Host ("[$i] " + $Items[$i].Label) }
    $answer=Read-Host "$Label の番号（空欄は保留）"
    $n=0
    if (-not [int]::TryParse($answer,[ref]$n) -or $n -lt 0 -or $n -ge $Items.Count) { throw "$Label を選択できませんでした。" }
    $Items[$n]
}
# パーティションが 1 つも無い空のディスク (FsBP 未インストール) では Get-Partition が
# 「見つからない」エラーを出すため、空の一覧として扱う。それ以外のエラーはそのまま伝える。
function Get-SetupPartitions([int]$DiskNumber) {
    try { @(Get-Partition -DiskNumber $DiskNumber -ErrorAction Stop) }
    catch { if ($_.CategoryInfo.Category -eq 'ObjectNotFound') { @() } else { throw } }
}
# Edge Box (FsBP) 用の 2 台目のストレージの候補。FsBP が未インストールの空のディスクも候補にする
# (あとで FsBP をインストールすれば、そのまま Edge Box として起動する)。
function Get-SetupDiskCandidates($Disks, $SystemDiskNumbers) {
    if ($null -eq $Disks) { $Disks=@(Get-Disk -ErrorAction Stop) }
    if ($null -eq $SystemDiskNumbers) { $SystemDiskNumbers=@(Get-Partition -DriveLetter $env:SystemDrive.Substring(0,1) -ErrorAction Stop | Select-Object -ExpandProperty DiskNumber) }
    @($Disks | Where-Object { $_.Number -notin $SystemDiskNumbers -and -not $_.IsBoot -and -not $_.IsSystem -and [string]$_.BusType -notin @('USB','File Backed Virtual') } | ForEach-Object {
        $mounted=@(Get-SetupPartitions $_.Number | Where-Object { Test-SetupMountedPartition $_ })
        if (-not $mounted.Count) { [pscustomobject]@{Disk=$_;Label=("ディスク {0}: {1} ({2:N0} GB)" -f $_.Number,$_.FriendlyName,($_.Size/1GB))} }
    })
}
# 区画の有無は表示用。復元可否の判定は restore.cmd の 2 で行う。
function Get-SetupFsbpText($Disk) {
    try {
        $style=[string]$Disk.PartitionStyle
        $parts=@(Get-SetupPartitions $Disk.Number)
        if (@($parts | Where-Object { [string]$_.Type -ne 'Reserved' }).Count) {
            return 'パーティションあり。Edge Box の起動可否は未確認です。復元先には使用できません。'
        }
        if ($style -notin 'RAW','MBR' -or $parts.Count -or $Disk.NumberOfPartitions -ne 0) {
            return '復元に使える空の SSD と確認できません。初期化や消去をせず、専用 SSD の構成を確認してください。'
        }
        return "FsBP: 未インストール（$style、区画 0 件）。移行時は EdgeBox を起動せず、SSD はオフラインのまま、復旧フォルダーの restore.cmd → 2 で確認します。"
    } catch { return 'FsBP: 確認できません' }
}
function Resolve-SetupDisk($VM) {
    $disks=@(Get-Disk -ErrorAction Stop)
    $sys=@(Get-Partition -DriveLetter $env:SystemDrive.Substring(0,1) -ErrorAction Stop | Select-Object -ExpandProperty DiskNumber)
    $attached=@(); if ($VM) { $attached=@(Get-VMHardDiskDrive -VMName $VM.Name -ErrorAction Stop | Where-Object { $null -ne $_.DiskNumber }) }
    if ($attached.Count -gt 1) { throw '物理ディスクが複数接続されています。EdgeBox の登録に接続されたディスクを確認してください。' }
    $disk=$null
    if ($attached.Count -eq 1) {
        $matching=@($disks | Where-Object Number -eq $attached[0].DiskNumber)
        if ($matching.Count -ne 1) { throw '接続済み物理ディスクを一意に確認できません。' }
        $disk=$matching[0]
    }
    elseif ($script:Settings.DiskUniqueId) {
        $matching=@($disks | Where-Object UniqueId -eq $script:Settings.DiskUniqueId)
        if ($matching.Count -ne 1) { throw '選択済みディスクを一意に確認できません。接続を確認してください（別ディスクへ自動変更しません）。' }
        $disk=$matching[0]
    } else {
        $choices=@(Get-SetupDiskCandidates $disks $sys)
        if (-not $choices.Count) { throw 'Windows 用・USB・ドライブ文字のあるディスクを除くと候補がありません。Edge Box のディスクを確認してください。' }
        $disk=(Select-SetupItem $choices 'Edge Box の物理ディスク').Disk
    }
    Assert-SetupDiskIdentity $disk
    if (@($disks | Where-Object UniqueId -eq $disk.UniqueId).Count -ne 1) { throw 'ディスクの一意 ID が重複しています。自動設定を保留します。' }
    if ($disk.IsBoot -or $disk.IsSystem -or $disk.Number -in $sys) { throw 'Windows の起動用ディスクは利用できません。' }
    if (@(Get-SetupPartitions $disk.Number | Where-Object { Test-SetupMountedPartition $_ }).Count) {
        throw '対象ディスクにドライブ文字またはフォルダーのマウントがあります。使用中のディスクを自動でオフラインにしません。'
    }
    foreach ($other in @(Get-VM -ErrorAction Stop | Where-Object { -not $VM -or $_.Id -ne $VM.Id })) {
        if (@(Get-VMHardDiskDrive -VMName $other.Name -ErrorAction Stop | Where-Object DiskNumber -eq $disk.Number).Count) { throw "ディスクは別の登録先 '$($other.Name)' に接続済みです。接続を外さずに処理を保留します。" }
    }
    $script:Settings.DiskUniqueId=[string]$disk.UniqueId; Save-SetupSettings
    $disk
}
function Resolve-SetupSwitch {
    $sw=@(Get-VMSwitch -SwitchType External -ErrorAction Stop)
    if ($script:Settings.SwitchId) {
        $matching=@($sw | Where-Object { [string]$_.Id -eq $script:Settings.SwitchId })
        if ($matching.Count -ne 1) { throw '選択済み外部スイッチを一意に確認できません。settings.json の SwitchId を確認してください。' }
        Assert-SetupSwitchIdentity $matching[0]
        return @{SwitchName=$matching[0].Name}
    }
    $eligible=$sw
    if ($script:Settings.NetAdapterGuid) {
        $expectedNic=ConvertTo-SetupNicGuid ([string]$script:Settings.NetAdapterGuid)
        $eligible=@($sw | Where-Object {
            $guidValues=@($_.NetAdapterInterfaceGuid) + @($_.NetAdapterInterfaceGuids)
            @($guidValues | Where-Object { $_ -and (ConvertTo-SetupNicGuid ([string]$_)) -eq $expectedNic }).Count -gt 0
        })
    }
    if ($eligible.Count) {
        $chosen=(Select-SetupItem @($eligible | ForEach-Object { [pscustomobject]@{Switch=$_;Label=$_.Name} }) '外部スイッチ').Switch
        Assert-SetupSwitchIdentity $chosen
        $script:Settings.SwitchId=[string]$chosen.Id; Save-SetupSettings
        return @{SwitchName=$chosen.Name}
    }
    $nics=@(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object Status -eq Up)
    if ($script:Settings.NetAdapterGuid) {
        $expectedNic=ConvertTo-SetupNicGuid ([string]$script:Settings.NetAdapterGuid)
        $nic=$nics | Where-Object { (ConvertTo-SetupNicGuid ([string]$_.InterfaceGuid)) -eq $expectedNic }
        if (-not $nic) { throw '選択済み LAN ポートが未接続です。接続を確認してください。' }
    } else {
        if (-not $nics.Count) { throw '接続中の物理 LAN がありません。ライン側ケーブルを接続してください。' }
        $nic=(Select-SetupItem @($nics | ForEach-Object { [pscustomobject]@{Nic=$_;Label=("{0}: {1} / MAC {2}" -f $_.Name,$_.InterfaceDescription,$_.MacAddress)} }) 'ライン側 LAN').Nic
        $script:Settings.NetAdapterGuid=[string]$nic.InterfaceGuid; Save-SetupSettings
    }
    @{NetAdapterName=$nic.Name}
}
function Invoke-SetupChild([string]$RelativePath, [string[]]$Arguments=@(), [switch]$Interactive) {
    $file=Join-Path $script:Root $RelativePath
    if (-not (Test-Path -LiteralPath $file)) { throw "必要なファイルがありません: $RelativePath" }
    $ps=Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    # スイッチ/名前付き引数は -File 形式で渡す。空白や引用符は Windows の引数規則に従う。
    $argsLine='-NoProfile -ExecutionPolicy Bypass -File '+(ConvertTo-SetupArgument $file)
    foreach ($a in $Arguments) { $argsLine+=' '+(ConvertTo-SetupArgument $a) }
    $log=Join-Path $script:RunDir ($script:ActiveStep+'-'+[IO.Path]::GetFileNameWithoutExtension($file)+'.txt')
    if ($Interactive) {
        Add-Content -LiteralPath $log -Encoding UTF8 -Value 'パスワード入力を含む対話画面。入力内容は記録しません。'
        $p=Start-Process $ps -ArgumentList $argsLine -NoNewWindow -PassThru -Wait
    } else {
        $errLog=$log+'.stderr.txt'
        $parameters=@{}
        $switches=@('Setup','Install','NoConfirm','Apply','AutoGetTools')
        for($i=0;$i -lt $Arguments.Count;$i++) {
            $name=$Arguments[$i].TrimStart('-')
            if ($name -in $switches) { $parameters[$name]=$true }
            else {
                $i++
                if($i -ge $Arguments.Count){throw ('引数の値がありません: '+$name)}
                $parameters[$name]=$Arguments[$i]
            }
        }
        $request=@{Script=$file;Parameters=$parameters} | ConvertTo-Json -Compress -Depth 5
        $encoded=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($request))
        $runner=Join-Path $PSScriptRoot 'run-child.ps1'
        $line='-NoProfile -NonInteractive -ExecutionPolicy Bypass -File '+(ConvertTo-SetupArgument $runner)+' -Request '+$encoded
        $p=Start-Process $ps -ArgumentList $line -WindowStyle Hidden -PassThru -RedirectStandardOutput $log -RedirectStandardError $errLog
        $null=$p.Handle   # Windows PowerShell 5.1: 終了前にハンドルを確保し ExitCode を保持する
        if (-not $p.WaitForExit(900000)) { $p.Kill(); throw "15 分以内に終了しませんでした。詳細: $log" }
    }
    if ($p.ExitCode -ne 0) {
        $detail=''
        if(-not $Interactive){$detail=(@(Get-Content -LiteralPath $log,$errLog -Encoding UTF8 -ErrorAction SilentlyContinue | Select-Object -Last 12) -join ' ')}
        throw "子スクリプト終了コード $($p.ExitCode)。$detail 詳細: $log"
    }
}
function ConvertTo-SetupArgument([string]$Value) {
    # CommandLineToArgvW: 引用符の直前と末尾のバックスラッシュだけを倍にする。
    '"'+[regex]::Replace([regex]::Replace($Value,'(\\*)"','$1$1\"'),'(\\+)$','$1$1')+'"'
}
function Invoke-SetupStep([string]$Id) {
    switch ($Id) {
        '02' {
            foreach ($name in $script:HyperVFeatures) {
                $f=Get-WindowsOptionalFeature -Online -FeatureName $name -ErrorAction Stop
                if ([string]$f.State -match 'Pending') { $script:HyperVRestart=$name; return }
                if ([string]$f.State -eq 'Enabled') { continue }
                $enabled=Enable-WindowsOptionalFeature -Online -FeatureName $name -All -NoRestart -ErrorAction Stop
                if ($enabled.RestartNeeded) { $script:HyperVRestart=$name; return }
            }
            if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) {
                Import-Module Hyper-V -ErrorAction Stop
            }
            if (Get-Service vmms -ErrorAction SilentlyContinue) { Start-Service vmms -ErrorAction Stop }
        }
        '05' {
            Import-Module (Join-Path $script:Root 'console\windows-host\vm-create-safety.psm1') -Force -ErrorAction Stop
            $vm=Get-SetupVM; $disk=Resolve-SetupDisk $vm
            $disk=Get-EdgeBoxCreateDisk -DiskNumber $disk.Number -ExpectedUniqueId ([string]$disk.UniqueId) -ExpectedSize ([UInt64]$disk.Size) -ExpectedSerialNumber ([string]$disk.SerialNumber) -AllowedVmId ([string]$vm.Id)
            $selectedDisk=[pscustomobject]@{UniqueId=[string]$disk.UniqueId;Size=[UInt64]$disk.Size;SerialNumber=[string]$disk.SerialNumber}
            $script:Settings.VMName=if ($vm) {$vm.Name} elseif ($script:Settings.VMName) {$script:Settings.VMName} else {'EdgeBox'}
            if ($vm) { $script:Settings.VMId=[string]$vm.Id }
            Save-SetupSettings
            if (-not $vm) {
                $sw=Resolve-SetupSwitch
                $total=(Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory/1GB
                if ($total -lt 16) { throw 'Edge Box 8 GB と Windows 8 GB のため、16 GB 以上のメモリが必要です。' }
                $args=@('-DiskNumber',[string]$disk.Number,'-VMName',$script:Settings.VMName,'-ExpectedUniqueId',$selectedDisk.UniqueId,'-ExpectedSize',[string]$selectedDisk.Size,'-NoConfirm')
                if ($selectedDisk.SerialNumber) { $args+=@('-ExpectedSerialNumber',$selectedDisk.SerialNumber) }
                if ($script:Settings.SwitchId) { $args+=@('-ExpectedSwitchId',[string]$script:Settings.SwitchId) }
                if ($script:Settings.NetAdapterGuid) { $args+=@('-ExpectedNetAdapterGuid',[string]$script:Settings.NetAdapterGuid) }
                foreach ($k in $sw.Keys) { $args+=@(('-'+$k),[string]$sw[$k]) }
                Invoke-SetupChild 'setup\windows-host\01-create-field-vm.ps1' $args
                $created=Get-SetupVM
                if (-not $created) { throw '作成した EdgeBox の登録を確認できません。' }
                $script:Settings.VMId=[string]$created.Id; Save-SetupSettings
            } else {
                if ([string]$vm.State -ne 'Off') { throw 'EdgeBox が稼働中で構成が未完了です。正常終了後、この番号を再実行してください。' }
                $d=@(Get-VMHardDiskDrive -VMName $vm.Name -ErrorAction Stop | Where-Object { $null -ne $_.DiskNumber })
                $nets=@(Get-VMNetworkAdapter -VMName $vm.Name -ErrorAction Stop)
                $external=@($nets | Where-Object SwitchName | ForEach-Object {Get-VMSwitch -Name $_.SwitchName -ErrorAction Stop} | Where-Object SwitchType -eq External)
                if ($external.Count -gt 1) { throw '外部 LAN 接続が複数あります。対象を確認してください。' }
                if ($external.Count) { Assert-SetupSwitchIdentity $external[0] }
                $disk=Get-EdgeBoxCreateDisk -DiskNumber $disk.Number -ExpectedUniqueId $selectedDisk.UniqueId -ExpectedSize $selectedDisk.Size -ExpectedSerialNumber $selectedDisk.SerialNumber -AllowedVmId ([string]$vm.Id)
                if (-not $disk.IsOffline) { Set-Disk -Number $disk.Number -IsOffline $true -ErrorAction Stop }
                if (-not $d.Count) { Add-VMHardDiskDrive -VMName $vm.Name -DiskNumber $disk.Number -ErrorAction Stop }
                $boot=@(Get-VMHardDiskDrive -VMName $vm.Name -ErrorAction Stop | Where-Object { $null -ne $_.DiskNumber })[0]
                Set-VMFirmware -VMName $vm.Name -EnableSecureBoot Off -FirstBootDevice $boot -ErrorAction Stop
                Set-VM -Name $vm.Name -CheckpointType Disabled -AutomaticStopAction ShutDown -ErrorAction Stop
                if (-not $external.Count) {
                    $sw=Resolve-SetupSwitch
                    if ($sw.NetAdapterName) { $new=New-VMSwitch -Name 'EdgeBox-External' -NetAdapterName $sw.NetAdapterName -AllowManagementOS $true -ErrorAction Stop; $sw=@{SwitchName=$new.Name} }
                    if (-not $nets.Count) { Add-VMNetworkAdapter -VMName $vm.Name -SwitchName $sw.SwitchName -ErrorAction Stop }
                    else { $nets[0] | Connect-VMNetworkAdapter -SwitchName $sw.SwitchName -ErrorAction Stop }
                }
            }
        }
        '06' {
            if ($script:ResumeMode) { throw 'パスワード入力が必要です。05-auto-logon.cmd を手動で実行してください。' }
            Invoke-SetupChild 'setup\windows-host\06-auto-logon.ps1' @('-NoConfirm') -Interactive
        }
        '09' {
            $vm=Get-SetupVM
            Invoke-SetupChild 'console\windows-host\03-field-display-kiosk.ps1' @('-VMName',$vm.Name,'-Install')
        }
        '10' {
            $vm=Get-SetupVM; $cfg=Get-SetupCpuConfig
            $plan=Get-SetupCpuPlan $cfg
            $args=@('-Apply','-Mode','full','-VMName',$vm.Name,'-NoConfirm','-AutoGetTools','-HostLps',($plan.HostLps -join ','),'-GuestLps',($plan.GuestLps -join ','))
            if ($cfg -and $cfg.Mode -eq 'full' -and $cfg.Scheduler) { $args+=@('-Scheduler',[string]$cfg.Scheduler) }
            Invoke-SetupChild 'console\windows-cpu-partition\cpu-partition.ps1' $args
        }
        '11' {
            $name=Get-SetupShortcutVMName
            $errors=@()
            foreach ($s in @('setup\windows-host\00-field-launcher.ps1','setup\windows-host\08-settings-console.ps1','console\windows-host\05-shutdown-all.ps1','console\windows-host\10-restart-edgebox.ps1','console\windows-cpu-partition\cpu-console.ps1')) {
                try { Invoke-SetupChild $s @('-Setup','-VMName',$name) } catch { $errors+=$_.Exception.Message }
            }
            if ($errors.Count) { throw ($errors -join '; ') }
        }
        '14' {
            if ($script:ResumeMode) { throw 'BIOS の確認は対話が必要です。01-bios.cmd を手動で実行してください。' }
            Invoke-SetupChild 'setup\windows-host\14-bios-update.ps1' @() -Interactive
        }
        '12' { Invoke-SetupChild 'setup\windows-host\12-windows-update.ps1' }
        '13' { Invoke-SetupChild 'setup\windows-host\13-quiet-windows.ps1' }
    }
}
function Get-SetupCpuTopology {
    # minroot の解除が次回起動用に予約されている場合も、実際に見える LP を Hyper-V 全体と照合する。
    $visible=[Environment]::ProcessorCount
    if ((Get-EdgeBoxHypervisorLpCount $visible) -ne $visible) { return }
    if (-not ('EdgeBoxSetupTopology' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'cpu-topology.cs') }
    $cores=@([EdgeBoxSetupTopology]::GetCores())
    $lps=@($cores | ForEach-Object { $_.Lps } | Sort-Object)
    if ($visible -gt 64 -or $lps.Count -ne $visible -or (Compare-Object $lps @(0..($visible-1)))) {
        throw '全コアと論理 CPU 番号の対応を確認できません。'
    }
    $cores | Select-Object @{Name='Eff';Expression={$_.Efficiency}},Lps
}
function Get-SetupCpuPlan($Config) {
    $plan=$null
    if ($Config -and $null -ne $Config.HostLps -and @($Config.HostLps).Count -and $null -ne $Config.GuestLps -and @($Config.GuestLps).Count) {
        $plan=$Config
    } elseif ($script:Settings.HostLps -and $script:Settings.GuestLps) {
        $plan=[pscustomobject]@{HostLps=$script:Settings.HostLps;GuestLps=$script:Settings.GuestLps}
    }
    Import-Module (Join-Path $script:Root 'console\windows-cpu-partition\cpu-tool.psm1') -ErrorAction Stop
    try { $cores=@(Get-SetupCpuTopology) }
    catch {
        if (-not $plan) { throw }
        Write-SetupLog ('CPU の全コア構成を保存できません。指定済みの計画を使用します。' + $_.Exception.Message)
        return $plan
    }
    if ($cores.Count) {
        $cpuName=(Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1).Name
        $snapshot=Join-Path $script:Root 'console\windows-cpu-partition\cpu-topology.json'
        Save-EdgeBoxCpuSnapshot -Path $snapshot -CpuName $cpuName -Cores $cores
    }
    if ($plan) { return $plan }
    if (-not $cores.Count -or (Get-SetupBcd).RootProc -gt 0) { throw 'CPU 制限中で保存済み計画がないため、全コアを確実に把握できません。「CPU割り当て」で計画を指定してください。' }
    $all=@($cores | ForEach-Object { $_.Lps } | Sort-Object)
    $eff=@($cores | Select-Object -ExpandProperty Eff -Unique)
    if ($eff.Count -gt 1) {
        $low=($eff | Measure-Object -Minimum).Minimum
        $guest=@($cores | Where-Object Eff -eq $low)   # 既定: E コアすべてを Edge Box (FsBP) に、P コアは Windows に
    } else { $guest=@($cores | Sort-Object { $_.Lps[0] } -Descending | Select-Object -First ([int][Math]::Floor($cores.Count/2))) }
    $g=@($guest | ForEach-Object { $_.Lps } | Sort-Object)
    $h=@($all | Where-Object { $_ -notin $g })
    if ($g.Count -lt 8 -or $h.Count -lt 4 -or (Compare-Object $h @(0..($h.Count-1)))) { throw '既定の完全分離には Edge Box 8 論理 CPU 以上、Windows 4 論理 CPU 以上が必要です。「CPU割り当て」で機種に適した計画を指定してください。' }
    [pscustomobject]@{HostLps=$h;GuestLps=$g}
}
function Invoke-SetupOne($Definition, [switch]$Status) {
    $script:ActiveStep=$Definition.Id
    $s=Get-SetupStepState $Definition.Id
    if (-not $Status -and $s.State -ne 'Done') {
        foreach ($dep in $Definition.Depends) {
            $d=Get-SetupStepState $dep
            if ($d.State -ne 'Done') {
                $dd=Get-SetupSteps | Where-Object Id -eq $dep
                return (New-SetupState Blocked ("先に $(Get-SetupBatchLabel $dd) ($($dd.Name)) が必要: " + $d.Detail))
            }
        }
    }
    if (-not $Status -and $s.State -eq 'NeedsWork') {
        try {
            Invoke-SetupStep $Definition.Id
            $s=Get-SetupStepState $Definition.Id
            if ($s.State -notin @('Done','RebootRequired')) { $s=New-SetupState Failed ('実行後の確認に失敗: '+$s.Detail) }
        } catch { $s=New-SetupState Failed $_.Exception.Message }
    }
    $s
}
function Register-SetupResume([string]$Step) {
    $file=Join-Path $PSScriptRoot 'setup-all.ps1'
    $arguments='-NoProfile -ExecutionPolicy Bypass -File '+(ConvertTo-SetupArgument $file)+' -Step '+$Step+' -Resume -NoConfirm'
    $action=New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -Argument $arguments
    $user=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $principal=New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
    $trigger=New-ScheduledTaskTrigger -AtLogOn -User $user
    $trigger.Delay='PT20S'
    $settings=New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 2) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $script:TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
}
# 旧配置 (最上位の windows-host / windows-cpu-partition) から、PC ごとの設定・ログ・取得ツールを新しい場所へ写す。
# 写すだけで旧フォルダーは消さない (旧タスクは付け替えるまで旧フォルダーのスクリプトで動き続ける)。
# 戻り値: 写したファイル (WhatIf なら写す予定のファイル) の一覧
function Invoke-SetupLegacyMigration([switch]$WhatIf) {
    $done=@()
    $setupOwned=@('quiet-windows-backup.json','windows-update-lock.log','field-disk.conf','field-disk.identity.json')
    foreach ($old in @('windows-cpu-partition','windows-host')) {
        $oldDir=Join-Path $script:Root $old
        if (-not (Test-Path -LiteralPath $oldDir -PathType Container)) { continue }
        foreach ($f in @(Get-ChildItem -LiteralPath $oldDir -File -Recurse -ErrorAction Stop)) {
            $rel=$f.FullName.Substring($oldDir.Length).TrimStart('\','/')
            if ($rel -match '^(tests|startup-cover)[\\/]' -or $f.Name -eq '.gitignore' -or $f.Name -like '*.bak') { continue }
            if ($f.Extension -in @('.ps1','.psm1','.cs','.cmd','.md','.vbs','.ico','.png','.ttf') -and $rel -notmatch '^tools[\\/]') { continue }
            if ($f.Name -eq 'OFL.txt') { continue }
            $base=if ($old -eq 'windows-host' -and $f.Name -in $setupOwned) { 'setup' } else { 'console' }
            $dest=Join-Path (Join-Path (Join-Path $script:Root $base) $old) $rel
            if (Test-Path -LiteralPath $dest) { continue }
            if (-not $WhatIf) {
                New-Item -ItemType Directory -Path (Split-Path $dest -Parent) -Force | Out-Null
                Copy-Item -LiteralPath $f.FullName -Destination $dest -ErrorAction Stop
            }
            $done+=$dest.Substring($script:Root.Length).TrimStart('\','/')
        }
    }
    $done
}
# 旧フォルダーを実行先にしているタスク名 (付け替えが済むまで旧フォルダーを消してはいけない)
function Get-SetupLegacyTasks {
    $dirs=@('windows-cpu-partition','windows-host') | ForEach-Object { Join-Path $script:Root $_ } | Where-Object { Test-Path -LiteralPath $_ -PathType Container }
    if (-not $dirs) { return @() }
    @(Get-ScheduledTask -ErrorAction Stop | Where-Object {
        $t=$_; @($t.Actions | Where-Object { $a=[string]$_.Arguments+' '+[string]$_.Execute; @($dirs | Where-Object { $a.IndexOf($_+'\',[StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count }).Count
    } | ForEach-Object TaskName)
}
function Get-SetupPrerequisites {
    # 全体診断 (00-check-all.cmd) 用。手順の前に必要な PC の条件を読むだけで、何も変更しない。
    $rows=@()
    function Add-Row([string]$Name,$Ok,[string]$Detail,[string]$Remedy) {
        [pscustomobject]@{Name=$Name;Ok=$Ok;Detail=$Detail;Remedy=$Remedy}
    }
    $rows+=Add-Row '管理者権限' (Test-SetupAdmin) $(if (Test-SetupAdmin) {'管理者で確認しています。'} else {'管理者ではありません。'}) '00-check-all.cmd をダブルクリックし、UAC で「はい」を選んでください。'
    try {
        $os=Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $okEd=[string]$os.Caption -match 'Pro|Enterprise|Education'
        $rows+=Add-Row 'Windows のエディション' $okEd ([string]$os.Caption + ' (ビルド ' + [string]$os.BuildNumber + ')') 'Windows Home は EdgeBox の動作要件を満たしていません。Windows 11 Pro / Enterprise / Education にしてください。'
    } catch { $rows+=Add-Row 'Windows のエディション' $null $_.Exception.Message '' }
    try {
        $cs=Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        $cpu=@(Get-CimInstance Win32_Processor -ErrorAction Stop) | Select-Object -First 1
        if ($cs.HypervisorPresent) { $rows+=Add-Row 'BIOS の CPU 設定 (VT-x)' $true 'EdgeBox に必要な CPU 機能が動作中です。' '' }
        elseif ($cpu.VirtualizationFirmwareEnabled) { $rows+=Add-Row 'BIOS の CPU 設定 (VT-x)' $true 'BIOS で有効です。' '' }
        else { $rows+=Add-Row 'BIOS の CPU 設定 (VT-x)' $false 'BIOS で VT-x が無効です。' 'BIOS (UEFI) 設定で VT-x を有効にしてください。' }
    } catch { $rows+=Add-Row 'BIOS の CPU 設定 (VT-x)' $null $_.Exception.Message '' }
    $missing=@(Get-SetupMissingFiles 'All')
    $rows+=Add-Row '配布ファイル' ($missing.Count -eq 0) $(if ($missing.Count) {'不足: ' + ($missing -join ', ')} else {'初期設定に必要なファイルがそろっています。'}) 'ZIP 全体を同じフォルダーへ展開し直してください (setup・windows-host・windows-cpu-partition を分けない)。'
    try {
        $nics=@(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object Status -eq Up)
        $rows+=Add-Row 'LAN (ライン側)' ($nics.Count -gt 0) $(if ($nics.Count) {'接続中: ' + (($nics | ForEach-Object Name) -join ', ')} else {'接続中の物理 LAN がありません。'}) 'Edge Box 用の LAN ケーブルをつないでください。'
    } catch { $rows+=Add-Row 'LAN (ライン側)' $null $_.Exception.Message '' }
    try {
        $pending=@(Invoke-SetupLegacyMigration -WhatIf)
        if ($pending.Count) { $rows+=Add-Row '旧配置からの引き継ぎ' $false ("前の版の設定 $($pending.Count) 件が新しいフォルダーにまだありません。") '01〜09 のどれかをクリックすると自動で引き継ぎます (旧フォルダーは消しません)。' }
    } catch { $rows+=Add-Row '旧配置からの引き継ぎ' $null $_.Exception.Message '' }
    try {
        $resume=Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
        if ($resume) { $rows+=Add-Row '再起動待ち' $false '一括セットアップが再起動のあとに続きを行う予定です。' '作業を保存し、Edge Box を正常終了してから Windows を再起動してください。' }
    } catch {}
    $rows
}
function Invoke-EdgeBoxSetup {
    [CmdletBinding()]
    param([string]$Step='All',[switch]$Status,[switch]$Check,[switch]$NoConfirm,[switch]$RestartIfNeeded,[switch]$Resume,[switch]$NoPause)
    # -Check は全体診断: -Status と同じく何も変更せず、前提条件・次にクリックするバッチを表示し、setup\logs に記録する。
    if ($Check) { $Status=[switch]$true; $Step='All' }
    # 旧版の再開タスクが渡す -RestartIfNeeded は互換用に受け取り、再起動は要求しない。
    $script:HyperVRestart=$null
    $script:RunDir=$null; $script:ResumeMode=[bool]$Resume; $script:Settings=@{}; $script:SettingsLoadError=''
    $saved=$null
    try {
        $saved=Read-SetupJson (Join-Path $script:SetupDir 'settings.json')
        if ($null -ne $saved -and $saved -isnot [pscustomobject]) { throw 'JSON オブジェクトが必要です。' }
        foreach ($key in @('VMName','VMId','DiskUniqueId','SwitchId','NetAdapterGuid')) {
            if ($saved -and $null -ne $saved.$key -and ($saved.$key -isnot [string] -or [string]::IsNullOrWhiteSpace($saved.$key))) {
                $label = switch ($key) { 'VMName' { 'EdgeBox の登録名' } 'VMId' { 'EdgeBox の登録 ID' } default { $key } }
                throw "$label は空でない文字列で指定してください。"
            }
        }
    }
    catch { $saved=$null; $script:SettingsLoadError='settings.json を読めません: '+$_.Exception.Message+'。内容を修正するか退避して、手順 04 を再実行してください。' }
    if ($saved) { foreach ($p in $saved.PSObject.Properties) { $script:Settings[$p.Name]=$p.Value } }
    $steps=@(Get-SetupSteps | Where-Object { $Step -eq 'All' -or $_.Id -eq $Step })
    if ($Step -eq 'All') { $steps=@($steps | Sort-Object { $_.Order }) }
    if (-not $steps.Count) { throw "不明な手順番号です: $Step" }
    if ($Check) {
        $script:RunDir=Join-Path $script:SetupDir ('logs\'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-check-'+[guid]::NewGuid().ToString('N').Substring(0,6))
        New-Item -ItemType Directory -Path $script:RunDir -Force | Out-Null
        Write-SetupLog ('===== 全体診断 ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' / ' + $env:COMPUTERNAME + ' =====')
        Write-SetupLog '--- PC の前提条件 ---'
        $pre=@(Get-SetupPrerequisites)
        foreach ($r in $pre) {
            $mark=if ($r.Ok -eq $true) {'OK  '} elseif ($r.Ok -eq $false) {'NG  '} else {'??  '}
            Write-SetupLog ("$mark$($r.Name): $($r.Detail)")
            if ($r.Ok -ne $true -and $r.Remedy) { Write-SetupLog ("      対処法: $($r.Remedy)") }
        }
        $pre | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $script:RunDir 'prerequisites.json') -Encoding UTF8
        Write-SetupLog ''
        Write-SetupLog '--- 手順 (01 から順にクリック) ---'
    }
    $missing=@(Get-SetupMissingFiles $Step)
    if ($missing.Count) {
        Write-SetupLog ('必要な配布ファイルがありません。設定変更前に停止します: '+($missing -join ', '))
        if ($Check) { Write-SetupLog ('ログ: ' + $script:RunDir) }
        if ($Status) { return 2 }
        return 1
    }
    if (-not $Status -and -not (Test-SetupAdmin)) { throw '管理者として setup-all.cmd または番号別バッチを実行してください。' }
    if ($Resume -and $Step -ne 'All') { Write-Host '番号別実行は自動再開しません。該当バッチを手動で再実行してください。'; return 1 }
    $lock=$null
    try {
        if (-not $Status) {
            # 同じ一式を一括/番号別から同時に変更しない。クラッシュ時は OS がハンドルを解放する。
            try { $lock=[IO.File]::Open((Join-Path $script:SetupDir 'setup.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None) }
            catch { throw '別のセットアップが実行中です。終了してから再実行してください。' }
            $script:RunDir=Join-Path $script:SetupDir ('logs\'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+[guid]::NewGuid().ToString('N').Substring(0,6))
            New-Item -ItemType Directory -Path $script:RunDir -Force | Out-Null
            try {
                $moved=@(Invoke-SetupLegacyMigration)
                if ($moved.Count) { Write-SetupLog ('前の版のフォルダー配置から設定を引き継ぎました: ' + ($moved -join ', ')) }
            } catch { Write-SetupLog ('前の版の設定を引き継げませんでした: ' + $_.Exception.Message) }
            $statePath=Join-Path $script:SetupDir 'resume-state.json'
            $previous=$null
            if ($Step -eq 'All') {
                try {
                    $previous=Read-SetupJson $statePath
                    if ($Resume -and -not $previous) { throw '再開情報がありません。' }
                    if ($previous -and ($previous -isnot [pscustomobject] -or -not $previous.BootId -or -not @($previous.Pending).Count)) { throw '再開情報の形式が不正です。' }
                } catch {
                    Write-SetupLog ('resume-state.json を確認できないため設定変更前に停止します: '+$_.Exception.Message+'。このファイルを確認し、一括セットアップを手動で再実行してください。')
                    Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false -ErrorAction SilentlyContinue
                    return 1
                }
            }
            if (-not $NoConfirm -and -not $Resume) {
                if ($Step -eq 'All') {
                    Write-Host '未完了の設定を適用します。ディスクと LAN は候補を確認し、パスワードは必要な場合に入力します。'
                    Write-Host 'BIOS の確認、EdgeBox の動作環境と登録、自動サインイン、CPU 分離、アイコン、自動更新・通知・スリープの抑止を設定します。'
                } else {
                    Write-Host ("手順 {0} の「{1}」だけを確認し、不足する設定を適用します。" -f $steps[0].Order,$steps[0].Name)
                }
                Write-Host '再起動が必要な場合は記録して待機します。保守時間に手動で再起動してください。'
                [void](Read-Host 'Enter キーで開始（中止は Ctrl+C）')
            }
        }
        $labels=@{Done='設定済み';Waiting='待ち';NeedsWork='未設定・修復必要';Unknown='確認不能';Blocked='前提未達';Failed='失敗';RebootRequired='再起動待ち'}
        $rows=@()
        foreach ($def in $steps) {
            $s=Invoke-SetupOne $def -Status:$Status
            if (-not $Status -and $def.Id -eq '05' -and $s.State -eq 'Done' -and $script:Settings.VMId) { Save-SetupSettings }
            Write-SetupLog ("[$($def.Order)] $($def.Name): $($labels[$s.State])`r`n  原因・状態: $($s.Detail)")
            if ($s.State -ne 'Done') { Write-SetupLog ("  対処法: $($def.Help)`r`n  再実行: " + (Get-SetupBatchLabel $def -FullPath)) }
            $rows+=[pscustomobject]@{Number=$def.Id;Order=$def.Order;Batch=$def.Batch;Name=$def.Name;State=$s.State;Cause=$s.Detail;Remedy=$def.Help;RetryBatch=(Join-Path $script:SetupDir $def.Batch)}
        }
        if ($Status) {
            $todo=@($rows | Where-Object State -ne Done)
            if ($Check) {
                $rows | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $script:RunDir 'results.json') -Encoding UTF8
                Write-SetupLog ''
                if ($todo.Count) {
                    Write-SetupLog '--- まだ終わっていない手順 (クリックし忘れ・やり直しが必要) ---'
                    foreach ($r in $todo) { Write-SetupLog ("  $(Get-SetupBatchLabel $r)  ($($r.Name): $($labels[$r.State]))") }
                    $next=$todo | Select-Object -First 1
                    Write-SetupLog ''
                    if (@($pre | Where-Object { $_.Ok -eq $false -and $_.Name -notin @('再起動待ち','旧配置からの引き継ぎ') }).Count) {
                        Write-SetupLog '>>> 先に、上の「PC の前提条件」で NG の項目を対処法どおりに直してください。そのあと 00-check-all.cmd をもう一度クリック。'
                    } elseif ($next.State -eq 'RebootRequired' -or @($pre | Where-Object Name -eq '再起動待ち').Count) {
                        Write-SetupLog ">>> 次にすること: 作業を保存して Windows を再起動し、サインイン後に $(Get-SetupBatchLabel $next) をクリック"
                    } elseif ($next.State -eq 'Unknown' -and -not (Test-SetupAdmin)) {
                        Write-SetupLog '>>> 次にすること: 00-check-all.cmd をもう一度クリックし、UAC で「はい」を選ぶ (管理者でないと確認できません)'
                    } elseif ($next.State -eq 'Waiting') {
                        Write-SetupLog ">>> 次にすること: $($next.Cause)  →  $(Get-SetupBatchLabel $next) をクリック"
                    } else {
                        Write-SetupLog ">>> 次にクリック: $(Get-SetupBatchLabel $next)   (終わったら 00-check-all.cmd でもう一度確認)"
                    }
                } else { Write-SetupLog '>>> すべての手順が終わっています。環境は完成しています。' }
                foreach ($old in @('windows-cpu-partition','windows-host')) {
                    if (Test-Path -LiteralPath (Join-Path $script:Root $old) -PathType Container) {
                        $legacy=@(); try { $legacy=@(Get-SetupLegacyTasks) } catch {}
                        if ($legacy.Count) { Write-SetupLog ("前の版のフォルダー $old を使っているタスクがあります: " + ($legacy -join ', ') + '。上の未完了の手順をクリックすると付け替わります。それまで旧フォルダーは消さないでください。') }
                        else { Write-SetupLog ("前の版のフォルダー $old はもう使われていません。消して構いません (99-remove-setup.cmd でも消せます)。") }
                    }
                }
                $vmNow=$null; try { $vmNow=Get-SetupVM } catch {}
                if ($vmNow) {
                    try {
                        $dd=@(Get-VMHardDiskDrive -VMName $vmNow.Name -ErrorAction Stop | Where-Object { $null -ne $_.DiskNumber })
                        if ($dd.Count -eq 1) { Write-SetupLog ((Get-SetupFsbpText (Get-Disk -Number $dd[0].DiskNumber -ErrorAction Stop))) }
                    } catch {}
                }
                Write-SetupLog ('ログ: ' + $script:RunDir)
            }
            if ($todo.Count) { return 2 }; return 0
        }
        $rows | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $script:RunDir 'results.json') -Encoding UTF8
        Write-SetupLog ('ログ: '+$script:RunDir)
        $pending=@($rows | Where-Object State -eq RebootRequired)
        if ($Step -ne 'All') {
            if ($pending.Count) { Write-SetupLog '番号別実行は自動再開・再起動を登録しません。通常の再起動後、この番号を手動で再実行してください。'; return 3010 }
            if (@($rows | Where-Object State -ne Done).Count) { return 1 }
            return 0
        }
        if ($pending.Count) {
            $boot=Get-SetupBootId
            $samePending=@($pending | Where-Object { $previous -and $_.Number -in $previous.Pending -and $previous.BootId -ne $boot })
            if ($samePending.Count) {
                Write-SetupLog '手動再起動後も反映されない設定が残りました。自動再開を終了します。該当番号のログを確認してください。'
                foreach ($row in $pending) { $row.State='Failed'; $row.Cause='再起動後も設定が反映されません。'+$row.Cause }
                $rows | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $script:RunDir 'results.json') -Encoding UTF8
                Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false -ErrorAction SilentlyContinue
                return 1
            }
            try { Register-SetupResume $Step }
            catch {
                Write-SetupLog ('再開タスクを登録できません: '+$_.Exception.Message+'。再起動後に setup-all.cmd を再実行してください。')
                return 1
            }
            $resumeState=@{BootId=$boot;Pending=@($pending | ForEach-Object Number);AutoReboots=0}
            $resumeState | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8
            Write-SetupLog '再起動後、このユーザーのサインイン時に管理者タスクで再判定します。パスワードが未設定なら最初のサインインは手動です。'
            Write-SetupLog '収集を終えた保守時間に、Edge Box を正常終了してから Windows を手動で再起動してください。'
            return 3010
        }
        Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $statePath) { Remove-Item -LiteralPath $statePath -Force }
        if (@($rows | Where-Object State -ne Done).Count) { return 1 }
        Write-SetupLog 'すべての対象設定を確認できました。'
        return 0
    } finally { if ($lock) { $lock.Dispose() }; $script:RunDir=$null }
}
Export-ModuleMember -Function Invoke-EdgeBoxSetup
