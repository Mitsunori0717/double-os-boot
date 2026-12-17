#requires -Version 5.1
<#
.SYNOPSIS
    Edge Box の物理バックアップまたは DB 限定バックアップを予約します。既定はプレビューです。
.EXAMPLE
    .\schedule.ps1 -Config C:\Protected\backup.json -Day Sunday -At 02:00 -AllowStop
.EXAMPLE
    .\schedule.ps1 -Action Register -Config C:\Protected\backup.json -Day Daily -At 01:15
.EXAMPLE
    .\schedule.ps1 -Action Preview -Config C:\Protected\backup.json -Day Monthly -At 02:00 -AllowStop
.EXAMPLE
    .\schedule.ps1 -Action Register -Config C:\Protected\backup.json -Day Daily -At 02:30 -DatabaseOnly -AllowStop
.EXAMPLE
    .\schedule.ps1 -Action Protect -Config "$env:LOCALAPPDATA\EdgeBoxCustomerBackup\config.json"
.NOTES
    現在の管理者がサインイン中、AC 電源使用時に開始します。実行中にサインアウトしないでください。
    予約枠は共通で一つです。-DatabaseOnly で DB 限定を選択します。どちらの方式も停止の許可は -AllowStop で指定します。
    変更は -Action Remove の後で再登録します。実行ファイルや設定は信頼できる人だけが書ける場所に置きます。
#>
[CmdletBinding()]
param(
    [ValidateSet('Preview','Register','Status','Remove','Protect')][string]$Action='Preview',
    [string]$Config='',
    [ValidatePattern('\A(?:[01][0-9]|2[0-3]):[0-5][0-9]\z')][string]$At='02:00',
    [ValidateSet('Daily','Monthly','Sunday','Monday','Tuesday','Wednesday','Thursday','Friday','Saturday')]
    [string]$Day='Sunday',
    [switch]$AllowStop,
    [switch]$DatabaseOnly
)
$ErrorActionPreference='Stop'
$taskName='EdgeBox-CustomerPhysicalBackup'
$marker='EdgeBox-CustomerPhysicalBackup/v1 '
$program=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$entry=Join-Path $PSScriptRoot 'edge-backup.ps1'

function Get-BackupOperator {
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
    $principal=[Security.Principal.WindowsPrincipal]::new($identity)
    if (-not [Environment]::UserInteractive -or $identity.IsSystem -or
        -not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw '現在の管理者でサインインし、管理者の PowerShell で実行してください。'
    }
    $identity.Name
}

function Assert-LocalBackupPath([string]$Path) {
    # タスクスケジューラの環境変数展開や代替ストリームも拒否する。
    if ($Path -notmatch '\A[A-Za-z]:\\[^:"%<>|*?/\x00-\x1f]+\z' -or
        [IO.Path]::GetFullPath($Path) -cne $Path) {
        throw 'ドライブ文字から始まるローカルの絶対パスを指定してください。% や相対指定は使えません。'
    }
}

function Assert-ProtectedBackupFile([string]$Path) {
    Assert-LocalBackupPath $Path
    if ([IO.DriveInfo]::new($Path.Substring(0,3)).DriveType -ne 'Fixed') {
        throw '設定と実行ファイルは固定ディスクに配置してください。'
    }
    $item=Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer) { throw "ファイルを指定してください。$Path" }
    $rights=[Security.AccessControl.FileSystemRights]'Write,Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership'
    while ($item) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "予約にはリンクを含まないパスを指定してください。$Path"
        }
        # ファイルとその親の書き換え、さらに上位からの差し替えを検査する。
        $acl=Get-Acl -LiteralPath $item.FullName
        foreach ($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
            if ($rule.AccessControlType -eq 'Allow' -and
                $rule.IdentityReference.Value -in @('S-1-1-0','S-1-5-11','S-1-5-32-545') -and
                -not ($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -and
                ($rule.FileSystemRights -band $rights)) {
                throw ("定期バックアップは未登録です。一般ユーザーが変更できる場所です。「$($item.FullName)」" +
                    ' 管理者権限で自動実行するため、現在の配置で実行ファイル・設定と親フォルダーの変更権限を管理者、SYSTEM、実行ユーザーに限定してから再登録してください。' +
                    ' この処理でアクセス権や CPU 設定は変更していません。')
            }
        }
        if ($item.PSIsContainer) {
            $rights=[Security.AccessControl.FileSystemRights]'Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership'
            $item=$item.Parent
        } else { $item=$item.Directory }
    }
}

function Get-ProjectAccess([string]$Root,[string]$Sid,[switch]$Verify) {
    # この配置で確認した継承のみを許容する。追加の許可・拒否を勝手に消さない。
    $standard='D:AI(A;OICIID;FA;;;BA)(A;OICIID;FA;;;SY)(A;OICIID;0x1200a9;;;BU)(A;ID;0x1301bf;;;AU)(A;OICIIOID;SDGXGWGR;;;AU)'
    $file='D:AI(A;ID;FA;;;BA)(A;ID;FA;;;SY)(A;ID;0x1200a9;;;BU)(A;ID;0x1301bf;;;AU)'
    $trusted=@('S-1-5-32-544','S-1-5-18',$Sid)
    $pending=[Collections.Stack]::new()
    $pending.Push((Get-Item -LiteralPath $Root -Force -ErrorAction Stop))
    $found=$false
    while ($pending.Count) {
        $item=$pending.Pop()
        $path=$item.FullName
        if ($item.LinkType -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "リンクを検出したため中止しました。$path"
        }
        $acl=Get-Acl -LiteralPath $path -ErrorAction Stop
        $owner=$acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
        if ($owner -notin $trusted) { throw "所有者が管理者、SYSTEM、実行ユーザー以外です。$path" }
        $sddl=$acl.GetSecurityDescriptorSddlForm([Security.AccessControl.AccessControlSections]::Access)
        if ($path -eq $Root) {
            if (-not $item.PSIsContainer) { throw "フォルダーではありません。$path" }
            $before=[pscustomobject]@{Path=$path;Owner=$owner;Dacl=$sddl}
        }
        if ($Verify) {
            if ($path -eq $Root -and -not $acl.AreAccessRulesProtected) { throw 'ルートの継承停止を確認できません。' }
            foreach ($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
                if ($rule.AccessControlType -ne 'Allow' -or ($rule.IdentityReference.Value -notin $trusted -and
                    ($rule.IdentityReference.Value -ne 'S-1-5-32-545' -or [int]$rule.FileSystemRights -ne 0x1200a9))) {
                    throw "権限の継承を確認できません。$path"
                }
            }
        } else {
            $expected=if ($item.PSIsContainer) { $standard } else { $file }
            # 起動時の CPU 計画保存により SYSTEM と管理者の明示 ACE が残る。このファイルだけ許容する。
            $cpuGrant=($path -in @("$Root\windows-cpu-partition\cpu-partition.json",
                                    "$Root\console\windows-cpu-partition\cpu-partition.json") -and
                ($sddl -creplace '^D:AI(?:\(A;;FA;;;(?:BA|SY)\)){1,2}', 'D:AI') -ceq $file)
            if ($sddl -cne $expected -and -not $cpuGrant) {
                throw "標準の継承権限と異なります。個別設定は自動変更できません。$path"
            }
        }
        if ($item.PSIsContainer) {
            foreach ($child in (Get-ChildItem -LiteralPath $path -Force -ErrorAction Stop)) { $pending.Push($child) }
        } elseif ($path -eq "$Root\console\backup\edge-backup.ps1") { $found=$true }
    }
    if (-not $found -or -not $before) { throw 'Edge Box のバックアップ実行ファイルを確認できません。' }
    $before
}

function Save-ProjectAccess([string]$Destination,$Original) {
    $json=$Original | ConvertTo-Json -Compress
    $bytes=[Text.Encoding]::UTF8.GetBytes($json)
    $stream=[IO.File]::Open($Destination,'CreateNew','Write','None')
    try {
        $stream.Write($bytes,0,$bytes.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
    if ([IO.File]::ReadAllText($Destination) -cne $json) { throw '変更前のアクセス権の保存を検証できません。' }
}

function Protect-BackupProject([string]$UserId) {
    $root='C:\double-os-boot'
    if ($entry -ne "$root\console\backup\edge-backup.ps1") { throw "保護の対象は $root の標準配置に限定しています。" }
    Assert-LocalBackupPath $Config
    $store=[IO.Path]::GetDirectoryName($Config)
    if ([IO.Path]::GetExtension($Config) -ne '.json' -or [IO.Path]::GetFileName($store) -ne 'EdgeBoxCustomerBackup' -or
        $Config.StartsWith("$root\",[StringComparison]::OrdinalIgnoreCase)) {
        throw 'プロジェクト外で初期化した EdgeBoxCustomerBackup フォルダーの設定ファイルを指定してください。'
    }
    Assert-ProtectedBackupFile $Config
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $original=Get-ProjectAccess $root $sid
    $copy=Join-Path $store ('project-dacl-'+[guid]::NewGuid().ToString('N')+'.json')
    Write-Host "対象フォルダー  $root"
    Write-Host "変更前のアクセス権の控え  $copy"
    Write-Host 'このフォルダーで親からの継承を止め、Authenticated Users の変更権限を外します。'
    Write-Host "管理者と SYSTEM はフル制御、$UserId は変更可、Users は読み取り・実行可にします。"
    Write-Host 'Windows の継承により配下にも反映され、ほかの一般ユーザーは設定変更や更新、ログ出力ができなくなります。'
    Write-Host '既存ファイルの内容の安全性は検証しません。信頼できる配置でのみ続行してください。予約は別途登録してください。'
    if ((Read-Host '変更する場合のみ PROTECT を入力') -cne 'PROTECT') {
        return [pscustomobject]@{Path=$root;Protected=$false;Backup=$null}
    }
    Assert-ProtectedBackupFile $Config
    Save-ProjectAccess $copy $original
    Assert-ProtectedBackupFile $copy
    $current=Get-ProjectAccess $root $sid
    if ($current.Owner -cne $original.Owner -or $current.Dacl -cne $original.Dacl) {
        throw '確認後にアクセス権が変わったため中止しました。'
    }
    # 所有者や監査設定を指定せず、ルートの DACL だけを変更する。子を個別に書き換えない。
    $new=[Security.AccessControl.DirectorySecurity]::new()
    $new.SetSecurityDescriptorSddlForm("D:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)(A;OICI;0x1200a9;;;BU)(A;OICI;0x1301bf;;;$sid)",
        [Security.AccessControl.AccessControlSections]::Access)
    try {
        Set-Acl -LiteralPath $root -AclObject $new -ErrorAction Stop
        $after=Get-ProjectAccess $root $sid -Verify
        # Windows は明示 ACE の順序と自動継承フラグを正規化する場合がある。
        $expected=$new.GetSecurityDescriptorSddlForm([Security.AccessControl.AccessControlSections]::Access)
        $actual=$after.Dacl -creplace '^D:PAI','D:P'
        if ($after.Owner -ne $original.Owner -or (($actual.Split('(') | Sort-Object) -join '(') -cne
            (($expected.Split('(') | Sort-Object) -join '(')) { throw 'ルートの権限を確認できません。' }
        Assert-ProtectedBackupFile $entry
    } catch {
        throw "変更結果を確認できません。予約前に権限を確認してください。変更前の控え $copy  $($_.Exception.Message)"
    }
    [pscustomobject]@{Path=$root;Protected=$true;Backup=$copy}
}

function Get-BackupScheduleTask {
    $matchesFound=@(Get-ScheduledTask -TaskPath '\' | Where-Object { $_.TaskName -eq $taskName })
    if (-not $matchesFound.Count) { return }
    $task=$matchesFound[0]
    if ($matchesFound.Count -ne 1 -or -not ([string]$task.Description).StartsWith($marker) -or
        @($task.Actions).Count -ne 1 -or $task.Actions[0].Execute -ne $program -or
        -not ([string]$task.Actions[0].Arguments).StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw '同名のタスクが別の場所または用途で登録されています。操作を中止しました。'
    }
    # 旧版の物理予約を含め、選択中の方式ではなく実際の起動引数で識別する。
    $tail=([string]$task.Actions[0].Arguments).Substring($prefix.Length)
    if ($tail -notmatch '\A(?<Job>Backup|DbBackup) -Config "(?<Path>[^"]+\.json)"(?: -ScheduledAt (?:[01][0-9]|2[0-3]):[0-5][0-9](?<Monthly> -Monthly)?)?(?<Stop> -AllowStop)?\z') {
        throw '既存タスクのバックアップ方式または引数を確認できません。操作を中止しました。'
    }
    $job=$Matches.Job
    $canStop=[bool]$Matches.Stop
    $monthly=[bool]$Matches.Monthly
    Assert-LocalBackupPath $Matches.Path
    [pscustomobject]@{Task=$task;BackupAction=$job;DatabaseOnly=($job -eq 'DbBackup');AllowStop=$canStop;Monthly=$monthly}
}

function Invoke-BackupPreflight([string]$PreflightAction) {
    & $program -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $entry -Action $PreflightAction -Config $Config | Out-Host
    if ($LASTEXITCODE -ne 0) { throw '事前検査に失敗したため、タスクを登録しませんでした。' }
}

function Get-NextMonthlyStart([datetime]$Now,[string]$Time) {
    $clock=[DateTime]::ParseExact($Time,'HH:mm',[Globalization.CultureInfo]::InvariantCulture).TimeOfDay
    $first=$Now.Date.AddDays(1-$Now.Day).Add($clock)
    if ($first -le $Now) { $first=$first.AddMonths(1) }
    $first
}

function New-MonthlyBackupXml($Definition,[datetime]$Start) {
    # 月単位のトリガーを XML で表し、実行ユーザー・動作・安全設定は他の予約と共用する。
    [xml]$doc=Export-ScheduledTask -InputObject $Definition
    # 統合スケジューリングエンジンは月単位のトリガーに対応していない。
    if ($doc.Task.Settings.UseUnifiedSchedulingEngine) { $doc.Task.Settings.UseUnifiedSchedulingEngine='false' }
    $triggers=$doc.DocumentElement['Triggers']
    if (!$triggers -or $triggers.HasChildNodes -or $Start.Day -ne 1) { throw '月ごとの予約の作成に失敗しました。' }
    $boundary=$Start.ToString('yyyy-MM-ddTHH:mm:ss',[Globalization.CultureInfo]::InvariantCulture)
    $triggers.InnerXml=@"
<CalendarTrigger xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <StartBoundary>$boundary</StartBoundary>
  <Enabled>true</Enabled>
  <ScheduleByMonth>
    <DaysOfMonth><Day>1</Day></DaysOfMonth>
    <Months>
      <January/><February/><March/><April/><May/><June/>
      <July/><August/><September/><October/><November/><December/>
    </Months>
  </ScheduleByMonth>
</CalendarTrigger>
"@
    $doc.OuterXml
}

function Register-BackupSchedule([string]$UserId) {
    if (Get-BackupScheduleTask) { throw '登録済みです。変更する場合は -Action Remove で解除してから再登録してください。' }
    Assert-ProtectedBackupFile $entry
    Assert-ProtectedBackupFile $Config
    Invoke-BackupPreflight -PreflightAction $preflight

    $principal=New-ScheduledTaskPrincipal -UserId $UserId -LogonType Interactive -RunLevel Highest
    # 欠席時の追い掛け実行、手動の即時起動、重複、実行時間や電源切り替えによる打ち切りを避ける。
    $settings=New-ScheduledTaskSettingsSet -DisallowDemandStart -DisallowHardTerminate -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
    $job=New-ScheduledTaskAction -Execute $program -Argument $commandLine -WorkingDirectory $PSScriptRoot
    $kind=if ($DatabaseOnly) { 'DB 限定バックアップ' } else { '物理バックアップ' }
    $description=$marker+"Edge Box $kind  $Day $At  AllowStop=$([bool]$AllowStop)"
    if ($Day -eq 'Monthly') {
        $next=Get-NextMonthlyStart ([DateTime]::Now) $At
        $definition=New-ScheduledTask -Action $job -Settings $settings -Principal $principal -Description $description
        $xml=New-MonthlyBackupXml $definition $next
        Register-ScheduledTask -TaskPath '\' -TaskName $taskName -Xml $xml | Out-Null
        return
    }
    $next=[DateTime]::ParseExact($At,'HH:mm',[Globalization.CultureInfo]::InvariantCulture)
    if ($next -le [DateTime]::Now) { $next=$next.AddDays(1) }
    if ($Day -eq 'Daily') {
        $trigger=New-ScheduledTaskTrigger -Daily -At $next
    } else {
        while ($next.DayOfWeek -ne $Day) { $next=$next.AddDays(1) }
        $trigger=New-ScheduledTaskTrigger -Weekly -DaysOfWeek $Day -At $next
    }
    Register-ScheduledTask -TaskPath '\' -TaskName $taskName -Action $job -Trigger $trigger -Settings $settings `
        -Principal $principal -Description $description | Out-Null
}

$prefix='-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "'+$entry+'" -Action '
if ($Action -eq 'Protect') {
    Protect-BackupProject -UserId (Get-BackupOperator)
    return
}
if ($Action -in 'Preview','Register') {
    Assert-LocalBackupPath $entry
    if ($Config) {
        Assert-LocalBackupPath $Config
        if ([IO.Path]::GetExtension($Config) -ne '.json') { throw '設定は .json ファイルで指定してください。' }
    }
    $backupAction=if ($DatabaseOnly) { 'DbBackup' } else { 'Backup' }
    $preflight=if ($DatabaseOnly) { 'DbPreflight' } else { 'Preflight' }
    $commandLine=$prefix+$backupAction+' -Config "'+$Config+'" -ScheduledAt '+$At
    if ($Day -eq 'Monthly') { $commandLine+=' -Monthly' }
    if ($AllowStop) { $commandLine+=' -AllowStop' }
    if ($Action -eq 'Preview') {
        $triggerText='サインイン中・AC 電源使用時のみ'
        if ($Day -eq 'Monthly') { $triggerText="毎月1日 $At（Windowsの現地時刻） $triggerText" }
        [pscustomobject]@{TaskName=$taskName;Day=$Day;At=$At;AllowStop=[bool]$AllowStop;Config=$Config;
            DatabaseOnly=[bool]$DatabaseOnly;BackupAction=$backupAction;PreflightAction=$preflight;
            Preview=$true;Trigger=$triggerText;Arguments=$commandLine}
        return
    }
    if (-not $Config -or -not $PSBoundParameters.ContainsKey('At')) { throw '登録には -Config と -At HH:mm を指定してください。' }
    Register-BackupSchedule -UserId (Get-BackupOperator)
}

if ($Action -eq 'Remove') { $null=Get-BackupOperator }
$registered=Get-BackupScheduleTask
if (-not $registered) {
    if ($Action -eq 'Register') { throw '登録結果を確認できませんでした。' }
    [pscustomobject]@{TaskName=$taskName;Registered=$false}
} elseif ($Action -eq 'Remove') {
    if ($DatabaseOnly -and -not $registered.DatabaseOnly) { throw '既存の物理バックアップ予約は解除しませんでした。' }
    if ($registered.Task.State -notin 'Ready','Disabled') { throw '実行中または状態不明のタスクは解除できません。' }
    Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false
    if (Get-BackupScheduleTask) { throw '解除を確認できませんでした。' }
    [pscustomobject]@{TaskName=$taskName;Registered=$false}
} else {
    if ($Action -eq 'Register' -and $registered.Task.Actions[0].Arguments -cne $commandLine) {
        throw '登録された引数が指定と異なります。予約内容を確認してください。'
    }
    $info=Get-ScheduledTaskInfo -TaskPath '\' -TaskName $taskName
    [pscustomobject]@{TaskName=$taskName;Registered=$true;State=$registered.Task.State;Description=$registered.Task.Description;
        DatabaseOnly=$registered.DatabaseOnly;BackupAction=$registered.BackupAction;AllowStop=$registered.AllowStop;Monthly=$registered.Monthly;
        NextRunTime=$info.NextRunTime;LastRunTime=$info.LastRunTime;LastTaskResult=$info.LastTaskResult}
}
