#requires -Version 5.1
# Loaded only by edge-backup.ps1. Recovery steps require separate confirmations.
$swapFile=Join-Path $store 'exchange.json'
$bootFile=Join-Path $store 'restored.json'
$startupTasks=@('CpuPartition-Boot','CpuPartition-Pin','EdgeBox-Display-Kiosk','EdgeBox-PhysicalBackup')
function Confirm-BackupStep([string]$Text) {
    if ((Read-Host "続ける場合は $Text と入力") -cne $Text) { throw '入力が一致しないため中止しました。' }
}
function Get-MatchingOriginal($Source) {
    $item=Get-BackupTarget -ProjectRoot $project
    foreach ($field in 'VMId','VMName','DiskGuid','UniqueId','SerialNumber','Size','LogicalSectorSize') {
        if (-not $Source.$field -or [string]$item.$field -cne [string]$Source.$field) {
            throw "元の EdgeBox の登録が一致しません ($($field -replace '^VMId$', '登録 ID' -replace '^VMName$', '登録名'))。"
        }
    }
    if ($item.State -notin 'Running','Off') { throw "Edge Box の状態が不確実です。$($item.State)" }
    return $item
}
function Get-SwapTasks {
    Get-ScheduledTask -TaskPath '\' -ErrorAction Stop | Where-Object { $_.TaskName -in $startupTasks }
}
function Get-SwapHoldTasks([string[]]$ExpectedNames) {
    $enabled=@(Get-SwapTasks | Where-Object State -ne 'Disabled')
    if ($PSBoundParameters.ContainsKey('ExpectedNames') -and ($enabled.Count -ne $ExpectedNames.Count -or
        @($enabled | Where-Object { $_.TaskName -notin $ExpectedNames }).Count)) { throw '確認中に対象タスクの構成が変わりました。' }
    $busy=@($enabled | Where-Object State -ne 'Ready')
    if ($busy.Count -and ($busy.Count -ne 1 -or $busy[0].TaskName -ne 'EdgeBox-Display-Kiosk' -or $busy[0].State -ne 'Running')) {
        throw '対象タスクが動作中または状態不明です。'
    }
    $enabled
}
function Save-SwapRecord($Record,[switch]$Create) {
    # Make the intent durable before disconnecting or reconnecting a physical disk.
    $tmp=$swapFile+'.'+[guid]::NewGuid().ToString('N')
    $file=[IO.File]::Open($tmp,'CreateNew','Write','None')
    try {
        $buf=[Text.Encoding]::UTF8.GetBytes(($Record | ConvertTo-Json -Depth 16))
        $file.Write($buf,0,$buf.Length); $file.Flush($true)
    } finally { $file.Dispose() }
    if ($Create) { [IO.File]::Move($tmp,$swapFile) }
    else { [IO.File]::Replace($tmp,$swapFile,[Management.Automation.Language.NullString]::Value) }
}
function Get-SwapVM($Source,[switch]$Held) {
    $vms=@(Get-VM -ErrorAction Stop)
    if (@($vms | Where-Object Name -like 'EdgeBox-Isolated-*').Count) {
        throw '隔離試験用の EdgeBox が残っています。自動で接続を変更できません。'
    }
    $found=@($vms | Where-Object { [string]$_.Id -eq $Source.VMId -or $_.Name -eq $Source.VMName })
    if ($found.Count -ne 1 -or [string]$found[0].Id -cne $Source.VMId -or $found[0].Name -cne $Source.VMName -or
        $found[0].Generation -ne 2 -or $Source.Generation -ne 2 -or $found[0].State -notin 'Off','Running') {
        throw '元の EdgeBox の ID、名前、世代、状態を確認できません。'
    }
    if ($Held -and ($found[0].State -ne 'Off' -or $found[0].AutomaticStartAction -ne 'Nothing' -or
        @(Get-SwapTasks | Where-Object State -ne 'Disabled').Count)) {
        throw '元の EdgeBox の停止と自動起動の保留を確認できません。'
    }
    $found[0]
}
function Get-OriginalRegistration($Source,[switch]$Held) {
    $vm=Get-SwapVM $Source -Held:$Held
    $c=$Source.Controller
    if ($c.Type -ne 'SCSI' -or [string]$c.ControllerNumber -notmatch '^[0-3]$' -or
        [string]$c.ControllerLocation -notmatch '^(?:[0-9]|[1-5][0-9]|6[0-3])$') {
        throw '元 SSD の SCSI 接続位置を確認できません。'
    }
    # The disk number can change across boots. Resolve it from the independent
    # local identity file, and compare against the saved physical and GPT IDs.
    $disk=Get-RegisteredBackupDisk -ProjectRoot $project
    foreach ($field in 'UniqueId','SerialNumber','Size','LogicalSectorSize') {
        if (!$Source.$field -or ([string]$disk.$field).Trim() -cne [string]$Source.$field) {
            throw "元 SSD の識別情報が一致しません ($field)。"
        }
    }
    if (!$Source.DiskGuid -or [string]$disk.Guid -cne $Source.DiskGuid -or $null -eq $disk.Number -or
        !$disk.IsOffline -or $disk.IsBoot -or $disk.IsSystem -or $disk.PartitionStyle -ne 'GPT') {
        throw '元 SSD の GPT 識別子またはオフライン状態を確認できません。'
    }
    $seen=0
    foreach ($item in @(Get-Disk -ErrorAction Stop)) {
        if ($item.Number -eq $disk.Number) {
            if (([string]$item.UniqueId).Trim() -cne $Source.UniqueId -or
                ([string]$item.SerialNumber).Trim() -cne $Source.SerialNumber -or
                [string]$item.Guid -cne $Source.DiskGuid -or !$item.IsOffline) { throw '元 SSD の接続が変わりました。' }
            $seen++
        } elseif (([string]$item.UniqueId).Trim() -eq $Source.UniqueId -or
                  ([string]$item.SerialNumber).Trim() -eq $Source.SerialNumber -or
                  [string]$item.Guid -eq $Source.DiskGuid -or
                  ($item.Size -eq $Source.Size -and $item.PartitionStyle -eq 'RAW')) {
            throw '予備 SSD または元 SSD と同じ識別子のディスクが接続されています。'
        }
    }
    if ($seen -ne 1) { throw '元 SSD を一意に確認できません。' }
    foreach ($other in @(Get-VM -ErrorAction Stop | Where-Object { $_.Id -ne $vm.Id })) {
        foreach ($owned in @(Get-VMHardDiskDrive -VM $other -ErrorAction Stop)) {
            if ($null -ne $owned.DiskNumber -and $owned.DiskNumber -eq $disk.Number) {
                throw '元 SSD が別のシステムに登録されています。'
            }
        }
    }
    $drives=@(Get-VMHardDiskDrive -VM $vm -ErrorAction Stop)
    $d=$drives[0]
    if ($drives.Count -gt 1 -or ($drives.Count -eq 1 -and (
        !$d.Id -or !(Test-EdgeBoxPhysicalAttachment $d $disk.Number) -or
        $d.ControllerType -ne $c.Type -or $d.ControllerNumber -ne $c.ControllerNumber -or
        $d.ControllerLocation -ne $c.ControllerLocation))) {
        throw '元の EdgeBox の物理ディスクの接続または SCSI 位置が異なります。'
    }
    [pscustomobject]@{VM=$vm;Disk=$disk;Drive=$d}
}
function Set-SwapHold($Image) {
    if (Test-Path -LiteralPath $swapFile) { throw '交換準備の記録が既にあります。' }
    $target=Get-MatchingOriginal $Image.header.source
    $tasks=@(Get-SwapHoldTasks)
    $registration=Get-OriginalRegistration $target
    if (!$registration.Drive -or $registration.VM.State -ne $target.State -or
        $registration.VM.AutomaticStartAction -notin 'Nothing','StartIfRunning','Start') {
        throw '元 SSD の登録、EdgeBox の状態、自動起動設定を確認できません。'
    }
    Write-Host "元SSD ディスク $($target.DiskNumber) / $($target.SerialNumber)   登録名 $($target.VMName)"
    Write-Warning "元の EdgeBox を停止し、次回の自動起動を保留します。対象タスク $($tasks.TaskName -join ', ')"
    Write-Warning '正常停止後、元の EdgeBox から元 SSD の接続登録だけを外します。SSD の内容は変更しません。'
    Write-Warning '復元書き込みを開始する前なら、元 SSD のみを戻して B で再接続できます。'
    Write-Warning 'Windowsは自動終了しません。元のSSDはWindowsが完全に終了した後にのみ外してください。'
    Confirm-BackupStep 'HOLD'
    $marker=[ordered]@{Version=2;Source=$target;Snapshot=$Snapshot;Digest=$Image.digest
        Auto=[string]$registration.VM.AutomaticStartAction;DriveId=[string]$registration.Drive.Id
        Tasks=@($tasks | ForEach-Object { $_.TaskName });Created=[DateTime]::UtcNow.ToString('o')
        Phase='preparing';WriteStarted=$false}
    Import-Module (Join-Path $PSScriptRoot '..\windows-host\vm-shutdown.psm1') -Scope Local -Force -ErrorAction Stop
    $tasks=@(Get-SwapHoldTasks -ExpectedNames $marker.Tasks)
    if (@($tasks | Where-Object State -eq 'Running').Count) {
        if (-not (Stop-EdgeBoxShutdownListener -VMId $target.VMId)) { throw '表示タスクが動作中のため交換を中止しました。' }
        $wait=[Diagnostics.Stopwatch]::StartNew()
        do {
            $tasks=@(Get-SwapHoldTasks -ExpectedNames $marker.Tasks)
            if (-not @($tasks | Where-Object State -eq 'Running').Count) { break }
            if ($wait.ElapsedMilliseconds -ge 3000) { throw '表示タスクの終了を確認できません。' }
            Start-Sleep -Milliseconds 100
        } while ($true)
    }
    $current=Get-OriginalRegistration $target
    if ([string]$current.Drive.Id -cne $marker.DriveId -or $current.VM.State -ne $target.State -or
        $current.VM.AutomaticStartAction -ne $marker.Auto) { throw '確認中に元の EdgeBox の状態が変わりました。' }
    if (Test-Path -LiteralPath $bootFile) {
        Move-Item -LiteralPath $bootFile -Destination ($bootFile+'.previous-'+[guid]::NewGuid().ToString('N'))
    }
    Save-SwapRecord $marker -Create
    foreach ($task in $tasks) {
        Disable-ScheduledTask -InputObject $task -ErrorAction Stop | Out-Null
    }
    $null=Get-MatchingOriginal $target
    Set-VM -VM $current.VM -AutomaticStartAction Nothing -ErrorAction Stop
    Wait-EdgeBoxShutdown -VMName $target.VMName -ExpectedVmId $target.VMId -TimeoutSec 180
    if ((Get-MatchingOriginal $target).State -ne 'Off' -or
        (Get-VM -Id $target.VMId -ErrorAction Stop).AutomaticStartAction -ne 'Nothing' -or
        @(Get-SwapTasks | Where-Object State -ne 'Disabled').Count) {
        throw '停止と自動起動の保留を確認できません。SSDを外さずに B で中止してください。'
    }
    $marker.Phase='detaching'
    Save-SwapRecord $marker
    $stopped=Get-OriginalRegistration $target -Held
    if ([string]$stopped.Drive.Id -cne $marker.DriveId) { throw '物理ディスク登録が変わったため切り離しません。' }
    Remove-VMHardDiskDrive -VMHardDiskDrive $stopped.Drive -ErrorAction Stop
    if ((Get-OriginalRegistration $target -Held).Drive) { throw '元 SSD の切り離しを確認できません。' }
    $marker.Phase='ready'
    Save-SwapRecord $marker
    Write-Host '正常停止と接続登録の解除を確認しました。次はWindowsを完全に終了し、電源を切ってから元SSDを予備SSDに交換します。' -ForegroundColor Green
}
function Undo-SwapHold($Marker) {
    if ($Marker.Version -ne 2 -or !$Marker.DriveId -or $Marker.Source.State -notin 'Off','Running' -or
        $Marker.Phase -notin 'preparing','detaching','ready','reconnecting','reconnected' -or
        $Marker.Auto -notin 'Nothing','StartIfRunning','Start' -or
        @($Marker.Tasks | Where-Object { $_ -notin $startupTasks }).Count) { throw '交換記録が不正です。' }
    if ($Marker.WriteStarted -isnot [bool] -or $Marker.WriteStarted -or (Test-Path -LiteralPath $bootFile)) {
        throw '復元を開始した可能性があります。元 SSD の再接続や自動起動の再開は行いません。'
    }
    $held=$Marker.Phase -in 'detaching','ready','reconnecting'
    $before=Get-OriginalRegistration $Marker.Source -Held:$held
    if (!$before.Drive -and !$held) { throw '元 SSD の切り離し記録がありません。' }
    if (!$before.Drive) {
        Write-Warning "元 SSD ($($Marker.Source.SerialNumber)) を元の EdgeBox ($($Marker.Source.VMName)) の元の SCSI 位置に再接続し、起動ディスクに設定します。"
    }
    Confirm-BackupStep 'RESUME'
    $now=Get-OriginalRegistration $Marker.Source -Held:$held
    if ([string]$before.Drive.Id -cne [string]$now.Drive.Id -or $before.Disk.Number -ne $now.Disk.Number) {
        throw '確認中に元 SSD の接続が変わりました。'
    }
    if ($held) {
        if (!$now.Drive) {
            $Marker.Phase='reconnecting'
            Save-SwapRecord $Marker
            $c=$Marker.Source.Controller
            $now=Get-OriginalRegistration $Marker.Source -Held
            if ($now.Drive) { throw '再接続の直前に元の EdgeBox のディスク登録が変わりました。' }
            Add-VMHardDiskDrive -VM $now.VM -DiskNumber $now.Disk.Number -ControllerType SCSI `
                -ControllerNumber $c.ControllerNumber -ControllerLocation $c.ControllerLocation -ErrorAction Stop
            $now=Get-OriginalRegistration $Marker.Source -Held
        }
        if (!$now.Drive) { throw '元 SSD の再接続を確認できません。' }
        if ($Marker.Phase -eq 'reconnecting') {
            Set-VMFirmware -VM $now.VM -FirstBootDevice $now.Drive -ErrorAction Stop
        }
        if ((Get-MatchingOriginal $Marker.Source).State -ne 'Off') { throw '元の EdgeBox の停止状態を確認できません。' }
        $Marker.Phase='reconnected'
        Save-SwapRecord $Marker
    }
    $target=Get-MatchingOriginal $Marker.Source
    if ($Marker.Source.State -eq 'Running' -and $target.State -eq 'Off') {
        Import-Module (Join-Path $target.HostDir 'cpu-boot.psm1') -Scope Local -Force
        $ok=Invoke-EdgeBoxCpuPreparation -VMName $target.VMName
        if ($target.CpuPlan.Mode -eq 'full' -and !$ok) { throw 'CPU固定を確認できません。' }
        if ((Get-MatchingOriginal $target).State -ne 'Off') { throw '起動前の状態が変化しました。' }
        $vm=Get-VM -Id $target.VMId -ErrorAction Stop
        Start-VM -VM $vm -ErrorAction Stop | Out-Null
    }
    if ((Get-MatchingOriginal $target).State -ne $Marker.Source.State) { throw '元の状態に復帰できませんでした。' }
    Set-VM -VM (Get-VM -Id $target.VMId -ErrorAction Stop) -AutomaticStartAction $Marker.Auto -ErrorAction Stop
    foreach ($name in $Marker.Tasks) {
        Enable-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction Stop | Out-Null
    }
    $enabled=@(Get-SwapTasks | Where-Object State -in 'Ready','Running' | ForEach-Object { $_.TaskName })
    if ((Get-VM -Id $target.VMId -ErrorAction Stop).AutomaticStartAction -ne $Marker.Auto -or
        @($Marker.Tasks | Where-Object { $_ -notin $enabled }).Count) {
        throw '元の自動起動設定を確認できません。交換記録を残しました。'
    }
    Move-Item -LiteralPath $swapFile -Destination ($swapFile+'.cancelled-'+[guid]::NewGuid().ToString('N'))
    Write-Host '元 SSD の接続と EdgeBox の状態を確認し、自動起動設定を戻しました。'
}
function Get-VerifiedSwapSource($Marker) {
    # Only the authenticated image header supplies VM settings, including the
    # static NIC address. Local receipts identify the generation and spare.
    $image=Get-VerifiedImage $Marker.Snapshot
    if (!$Marker.Digest -or $Marker.Digest -cne $image.digest) { throw '交換記録と保存内容が一致しません。' }
    foreach ($key in 'VMId','VMName','DiskGuid','UniqueId','SerialNumber','Size','LogicalSectorSize','Generation') {
        if (!$Marker.Source.$key -or [string]$image.header.source.$key -cne [string]$Marker.Source.$key) {
            throw "交換記録と保存内容が一致しません ($($key -replace '^VMId$', '登録 ID' -replace '^VMName$', '登録名'))。"
        }
    }
    $image.header.source
}
function Invoke-Recovery {
    $created=$false
    $guard=[Threading.Mutex]::new($true,'Global\EdgeBoxPhysicalBackup',[ref]$created)
    if (!$created) { $guard.Dispose(); throw '別のバックアップ処理が実行中です。' }
    try {
        Import-Module (Join-Path $PSScriptRoot 'spare.psm1') -Scope Local -Force
        if ($Action -eq 'PrepareSwap') {
            $verified=Get-VerifiedImage $Snapshot
            Set-SwapHold $verified
            return
        }
        if (!(Test-Path -LiteralPath $swapFile -PathType Leaf)) { throw '元SSDで交換準備 (7) を行ってください。' }
        $hold=Get-Content -LiteralPath $swapFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($Action -eq 'CancelSwap') { Undo-SwapHold $hold; return }
        if ($hold.Version -ne 2 -or $hold.Phase -ne 'ready' -or $hold.WriteStarted -isnot [bool]) {
            throw '交換準備が完了していません。'
        }
        $oldVM=Get-SwapVM $hold.Source -Held
        if (@(Get-VMHardDiskDrive -VM $oldVM -ErrorAction Stop).Count) {
            throw '交換準備後に元の EdgeBox のディスク登録が変わりました。'
        }
        if ($Action -eq 'BootTest') {
            if (!$hold.WriteStarted) { throw '復元の完了記録を確認できません。' }
            $done=Get-Content -LiteralPath $bootFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($hold.Snapshot -cne $done.snapshot -or $hold.Digest -cne $done.digest -or
                $hold.Source.VMId -ne $done.source.VMId -or $hold.Source.UniqueId -ne $done.source.UniqueId) {
                throw '交換記録と復元の完了記録が一致しません。'
            }
            $source=Get-VerifiedSwapSource $hold
            Write-Warning "予備SSD $($done.spare.SerialNumber) を新しい隔離試験用の EdgeBox で起動します。起動すると SSD の内容が変わります。"
            Write-Warning '固定 MAC のネットワークアダプターが 1 つ保存されていれば、未接続のまま引き継ぎます。ネットワークスイッチや LAN には接続しません。'
            Write-Warning '元の EdgeBox は停止したままにしてください。試験用の EdgeBox と同時には運用できません。'
            Confirm-BackupStep 'BOOT'
            $boot=Start-SpareBootTest -Source $source -DiskNumber $done.spare.Number -SerialNumber $done.spare.SerialNumber -UniqueId $done.spare.UniqueId
            $boot | Format-List @{N='登録名';E={$_.VMName}},@{N='登録 ID';E={$_.VMId}},State,NetworkAdapters,DiskNumber | Out-Host
            Write-Host '試験用の EdgeBox を起動しました。起動画面と認証を確認し、試験後は EdgeBox 側から正常終了してください。'
            Start-Process -FilePath "$env:SystemRoot\System32\vmconnect.exe" -ArgumentList @('localhost',$boot.VMName)
            return
        }
        if (!$Snapshot -or $Snapshot -cne $hold.Snapshot) { throw '交換準備時に選んだ保存IDと一致しません。' }
        $candidate=Get-SpareCandidate -Source $hold.Source
        $candidate | Format-List Number,FriendlyName,SerialNumber,Size,LogicalSectorSize,IsOffline,Ready,Reason | Out-Host
        if ($Action -eq 'Candidates') { return }
        if ($Action -ne 'Restore' -or !$diskSelected -or $candidate.Number -ne $DiskNumber) {
            throw '予備SSDのディスク番号を確認してください。'
        }
        $source=Get-VerifiedSwapSource $hold
        if (!$candidate.Ready) {
            if ($candidate.NeedsDetach) { throw '元の EdgeBox のディスク登録が変わりました。' }
            Write-Warning "準備のため次の操作を行います。$($candidate.Reason)"
            Confirm-BackupStep 'PREPARE'
            $null=Prepare-SpareCandidate -Source $source -DiskNumber $DiskNumber -SerialNumber $candidate.SerialNumber -UniqueId $candidate.UniqueId
        }
        $ready=Get-SpareCandidate -Source $source -DiskNumber $DiskNumber
        if ($ready.SerialNumber -cne $candidate.SerialNumber -or $ready.UniqueId -cne $candidate.UniqueId) { throw '予備SSDが変更されました。' }
        Write-Warning "ディスク $DiskNumber $($ready.FriendlyName) $($ready.Size) バイト の全内容を上書きします。元に戻せません。"
        Write-Warning '書き込み開始後は、中断や失敗の場合も B による自動切り戻しはできません。'
        Confirm-BackupStep ("ERASE "+$ready.SerialNumber)
        $spare=Get-SpareCandidate -Source $source -DiskNumber $DiskNumber
        if ($spare.SerialNumber -cne $ready.SerialNumber -or $spare.UniqueId -cne $ready.UniqueId) { throw '書き込み直前に予備SSDが変更されました。' }
        if (Test-Path -LiteralPath $bootFile) {
            Move-Item -LiteralPath $bootFile -Destination ($bootFile+'.previous-'+[guid]::NewGuid().ToString('N'))
        }
        $hold.WriteStarted=$true
        Save-SwapRecord $hold
        $env:EDGEBOX_SPARE=ConvertTo-Argument $spare
        $env:EDGEBOX_WRITE_CONFIRM=$Snapshot+':'+$spare.SerialNumber
        Write-Host '全量検証、予備SSDへの書き込み、読み戻し照合を実行します。ウィンドウを閉じないでください。'
        Invoke-Worker @('restore','--snapshot',$Snapshot)
        Write-Host '全量照合に成功しました。A で隔離起動を試せます。' -ForegroundColor Green
    } finally {
        $guard.ReleaseMutex()
        $guard.Dispose()
    }
}
