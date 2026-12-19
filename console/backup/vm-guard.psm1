#requires -Version 5.1
# Edge Box の物理ディスク取得中だけ正常停止する。ディスクの状態・接続を変更しない。
$script:backupLockName = 'Global\EdgeBoxPhysicalBackup'
$console = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $console 'windows-host\vm-create-safety.psm1') -ErrorAction Stop
Import-Module (Join-Path $console 'windows-host\vm-shutdown.psm1') -ErrorAction Stop
Import-Module (Join-Path $console 'windows-cpu-partition\cpu-tool.psm1') -ErrorAction Stop

function Get-RegisteredBackupDisk($ProjectRoot) {
    # 旧配置からの移行直後は同一登録が複数残る。番号・ドライブ文字では選ばない。
    $registered = $null
    foreach ($folder in 'console\backup','setup\windows-host','console\windows-host','windows-host') {
        $file = Join-Path (Join-Path $ProjectRoot $folder) 'field-disk.identity.json'
        if (-not (Test-Path -LiteralPath $file)) { continue }
        $item = Get-Content -LiteralPath $file -Encoding UTF8 -Raw | ConvertFrom-Json
        if ($item.SchemaVersion -ne 1 -or [uint64]$item.Size -eq 0 -or
            [string]::IsNullOrWhiteSpace($item.UniqueId) -or [string]::IsNullOrWhiteSpace($item.SerialNumber)) {
            throw "Edge Box のディスク登録を確認できません。$file"
        }
        $item.UniqueId = ([string]$item.UniqueId).Trim()
        $item.SerialNumber = ([string]$item.SerialNumber).Trim()
        if ($registered -and ($registered.UniqueId -cne $item.UniqueId -or
            $registered.SerialNumber -cne $item.SerialNumber -or $registered.Size -ne $item.Size)) {
            throw 'Edge Box のディスク登録が複数あり、内容が一致しません。'
        }
        $registered = $item
    }
    if (-not $registered) { throw 'Edge Box の field-disk.identity.json がありません。媒体を照合して登録してください。' }
    $disks = @(Get-Disk -ErrorAction Stop | Where-Object {
        ([string]$_.UniqueId).Trim() -ceq $registered.UniqueId -and
        ([string]$_.SerialNumber).Trim() -ceq $registered.SerialNumber -and
        [uint64]$_.Size -eq [uint64]$registered.Size
    })
    if ($disks.Count -ne 1) { throw '登録と一致する物理ディスクを一意に確認できません。' }
    $argsDisk = @{
        DiskNumber = $disks[0].Number
        ExpectedSize = $registered.Size
        ExpectedUniqueId = $disks[0].UniqueId
        ExpectedSerialNumber = $registered.SerialNumber
    }
    $disk = Get-EdgeBoxHostDisk @argsDisk -ErrorAction Stop
    if (-not $disk.IsOffline -or $disk.PartitionStyle -ne 'GPT' -or $disk.LogicalSectorSize -notin 512,4096) {
        throw 'オフラインの GPT ディスクと論理セクターサイズを確認できません。'
    }
    return $disk
}

function Get-BackupTarget {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ProjectRoot)
    $ErrorActionPreference = 'Stop'
    $disk = Get-RegisteredBackupDisk $ProjectRoot
    $vms = @(Get-VM -ErrorAction Stop)
    $vm = $null
    foreach ($candidate in $vms) {
        $drives = @(Get-VMHardDiskDrive -VM $candidate -ErrorAction Stop)
        $matched = @($drives | Where-Object { $null -ne $_.DiskNumber -and $_.DiskNumber -eq $disk.Number })
        if (-not $matched.Count) { continue }
        if ($vm -or $drives.Count -ne 1) {
            throw 'EdgeBox に別のディスクがあるか、物理ディスクが重複接続されています。'
        }
        $vm = $candidate
        $drive = $matched[0]
    }
    if (-not $vm -or -not $vm.Id -or [string]::IsNullOrWhiteSpace($vm.Name) -or
        [Management.Automation.WildcardPattern]::ContainsWildcardCharacters($vm.Name) -or
        @($vms | Where-Object Name -eq $vm.Name).Count -ne 1) {
        throw '登録ディスクが接続された Edge Box を一意に確認できません。'
    }

    $hostDir = Join-Path $ProjectRoot 'console\windows-host'
    $plan = $null
    foreach ($base in (Join-Path $ProjectRoot 'console'),$ProjectRoot) {
        $file = Join-Path $base 'windows-cpu-partition\cpu-partition.json'
        if (-not (Test-Path -LiteralPath $file)) { continue }
        $cfg = Get-Content -LiteralPath $file -Encoding UTF8 -Raw | ConvertFrom-Json
        if ($cfg.Mode -notin 'full','runtime' -or $cfg.VMName -ne $vm.Name -or
            ($cfg.VMId -and [string]$cfg.VMId -ne [string]$vm.Id)) {
            throw "CPU 計画の対象と EdgeBox の登録を照合できません。$file"
        }
        $selection = $cfg | Select-Object Mode,HostLps,GuestLps,Scheduler,PendingReboot,PendingVM
        if ($plan) {
            if (($plan | ConvertTo-Json -Compress) -ne ($selection | ConvertTo-Json -Compress)) {
                throw '新旧の CPU 計画が一致しません。'
            }
            continue
        }
        $plan = $selection
        $hostDir = Join-Path $base 'windows-host'
    }
    [pscustomobject]@{
        VMId = [string]$vm.Id
        VMName = [string]$vm.Name
        State = [string]$vm.State
        Heartbeat = [string]$vm.Heartbeat
        DiskGuid = [string]$disk.Guid
        DiskNumber = [int]$disk.Number
        Size = [uint64]$disk.Size
        SerialNumber = ([string]$disk.SerialNumber).Trim()
        UniqueId = ([string]$disk.UniqueId).Trim()
        LogicalSectorSize = [int]$disk.LogicalSectorSize
        HostDir = $hostDir
        CpuPlan = $plan
        Generation = $vm.Generation
        ProcessorCount = $vm.ProcessorCount
        MemoryStartup = $vm.MemoryStartup
        DynamicMemoryEnabled = $vm.DynamicMemoryEnabled
        Controller = $drive | Select-Object @{Name='Type';Expression={[string]$_.ControllerType}},ControllerNumber,ControllerLocation
        Networks = @(Get-VMNetworkAdapter -VM $vm -ErrorAction Stop | Select-Object Name,SwitchName,MacAddress,DynamicMacAddressEnabled)
    }
}

function Get-CheckedBackupTarget($Root, $Expected) {
    $current = Get-BackupTarget -ProjectRoot $Root
    foreach ($key in 'VMId','VMName','DiskNumber','DiskGuid','UniqueId','SerialNumber','Size','LogicalSectorSize','HostDir','Generation') {
        if ([string]$current.$key -cne [string]$Expected.$key) { throw "EdgeBox の対象情報が変更されました ($($key -replace '^VMId$', '登録 ID' -replace '^VMName$', '登録名'))。" }
    }
    if (($current.CpuPlan | ConvertTo-Json -Compress) -ne ($Expected.CpuPlan | ConvertTo-Json -Compress)) {
        throw 'Edge Box の CPU 計画が変更されました。'
    }
    return $current
}

function Assert-BackupRestartReady($Target) {
    if ($Target.CpuPlan.Mode -ne 'full') { return }
    $cpu = Join-Path (Split-Path $Target.HostDir -Parent) 'windows-cpu-partition'
    if ($Target.CpuPlan.PendingReboot -or $Target.CpuPlan.PendingVM -or
        -not (Test-Path -LiteralPath (Join-Path $cpu 'cpu-partition.ps1') -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $cpu 'cpu-tool.psm1') -PathType Leaf)) {
        throw 'Edge Box の再起動に必要な CPU 設定の準備が完了していません。'
    }
    $tool = Join-Path $cpu 'tools\CpuGroups.exe'
    if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) {
        $tool = (Get-Command CpuGroups.exe -CommandType Application -ErrorAction Stop).Source
    }
    Assert-EdgeBoxCpuTool $tool
}

function Wait-BackupHeartbeat($Before) {
    # 停止前に動作していた統合サービスが再度応答することを確認する。
    $expected = $Before.Heartbeat -in 'OkApplicationsHealthy','OkApplicationsUnknown'
    for ($n=0; $n -le 45; $n++) {
        $vm = @(Get-VM -Id $Before.VMId -ErrorAction Stop)
        if ($vm.Count -ne 1 -or [string]$vm[0].Id -ne $Before.VMId -or $vm[0].Name -ne $Before.VMName -or
            $vm[0].State -notin 'Running','Starting') { throw '同じ EdgeBox の稼働を確認できません。' }
        if ($vm[0].State -eq 'Running') {
            if ([string]$vm[0].Heartbeat -in 'OkApplicationsHealthy','OkApplicationsUnknown') {
                Write-Host 'Edge Box の Running 状態とハートビートを確認しました。'
                return
            }
            if (-not $expected) {
                Write-Warning 'Edge Box は Running です。停止前もハートビートを確認できなかったため、収集再開を確認してください。'
                return
            }
        }
        if ($n -lt 45) { Start-Sleep -Seconds 2 }
    }
    throw '起動後90秒以内に EdgeBox の応答を確認できません。'
}

function Invoke-BackupWindow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)]$Target,
        [Parameter(Mandatory)][scriptblock]$Operation,
        [switch]$AllowStop
    )
    $ErrorActionPreference = 'Stop'
    $created = $false
    $guard = [Threading.Mutex]::new($true, $script:backupLockName, [ref]$created)
    if (-not $created) { $guard.Dispose(); throw '別の Edge Box バックアップ処理が実行中です。' }
    try {
        # 5分ごとの CPU タスクが途中起動しないよう、取得完了まで同じロックを取る。
        # ほかの起動操作に対する最終的な排他は取得プログラムの物理ディスクハンドルが担う。
        $lock = Enter-EdgeBoxCpuPlanLock
        $requested = $false
        try {
            $before = Get-CheckedBackupTarget $ProjectRoot $Target
            if ($before.State -ne $Target.State -or $before.State -notin 'Off','Running') {
                throw "Edge Box の状態を再確認してください ($($before.State))。"
            }
            if ($before.State -eq 'Running') {
                if (-not $AllowStop) { throw 'Edge Box は稼働中です。停止の許可がありません。' }
                Assert-BackupRestartReady $before
                Import-Module (Join-Path $before.HostDir 'cpu-boot.psm1') -Scope Local -ErrorAction Stop
                Wait-EdgeBoxShutdown -VMName $before.VMName -ExpectedVmId $before.VMId -TimeoutSec 180 -RequestIssued ([ref]$requested)
                if (-not $requested) { throw '別の処理による停止のためバックアップを中止しました。' }
            }
            $stopped = Get-CheckedBackupTarget $ProjectRoot $before
            if ($stopped.State -ne 'Off') { throw 'Edge Box の停止を確認できません。' }
            & $Operation $stopped
            if ((Get-CheckedBackupTarget $ProjectRoot $before).State -ne 'Off') {
                throw '取得中に Edge Box の状態が変わりました。'
            }
        } finally {
            # CPU 準備の子プロセスが同じロックを使うため、実行前に必ず解放する。
            $lock.ReleaseMutex()
            $lock.Dispose()
            if ($requested) {
                try {
                    $restore = Get-CheckedBackupTarget $ProjectRoot $before
                    if ($restore.State -eq 'Off') {
                        $prepared = Invoke-EdgeBoxCpuPreparation -VMName $before.VMName
                        if ($before.CpuPlan.Mode -eq 'full' -and -not $prepared) { throw 'CPU 固定を確認できません。' }
                        $restore = Get-CheckedBackupTarget $ProjectRoot $before
                        if ($restore.State -eq 'Off') {
                            $vm = @(Get-VM -Id $before.VMId -ErrorAction Stop)
                            if ($vm.Count -ne 1 -or [string]$vm[0].Id -ne $before.VMId -or
                                $vm[0].Name -ne $before.VMName -or $vm[0].State -ne 'Off') {
                                throw '起動直前の登録が一致しません。'
                            }
                            Start-VM -VM $vm[0] -ErrorAction Stop | Out-Null
                            $restore = Get-CheckedBackupTarget $ProjectRoot $before
                        }
                    }
                    if ($restore.State -notin 'Running','Starting') { throw "現在の状態は $($restore.State) です。" }
                    Wait-BackupHeartbeat $before
                } catch {
                    throw "EdgeBox の稼働復帰を確認できません。起動状態を確認してください。$($_.Exception.Message)"
                }
            }
        }
    } finally {
        $guard.ReleaseMutex()
        $guard.Dispose()
    }
}

Export-ModuleMember -Function Get-BackupTarget,Invoke-BackupWindow,Get-RegisteredBackupDisk
