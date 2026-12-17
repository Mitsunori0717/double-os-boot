#requires -Version 5.1
# Loaded by edge-backup.ps1. A replacement host never changes an existing VM,
# its tasks or its network. Only a verified physical image may be restored.
function Confirm-PortableStep([string]$Text) {
    if ((Read-Host "続ける場合は $Text と入力") -cne $Text) { throw '入力が一致しないため中止しました。' }
}

function Get-PortableHost($Source,[switch]$Quiet) {
    if ($Source.State -ne 'Off' -or $Source.Generation -ne 2 -or $Source.ProcessorCount -lt 1 -or
        $Source.MemoryStartup -lt 512MB) { throw '停止して取得した第 2 世代 VM の CPU とメモリ設定が必要です。' }
    $computer=Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
    $os=Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    if (!$computer.Name -or !$computer.HypervisorPresent -or
        (Get-Service -Name vmms -ErrorAction Stop).Status -ne 'Running' -or
        @(Get-VMHost -ErrorAction Stop).Count -ne 1 -or
        !(Test-Path -LiteralPath $viewer -PathType Leaf)) {
        throw 'この PC の Hyper-V と管理ツール、VMConnect が利用可能か確認してください。'
    }
    $free=[uint64]$os.FreePhysicalMemory * 1KB
    if (!$Quiet) {
        Write-Host "復元先 PC  $($computer.Name)    Hyper-V 稼働中" -ForegroundColor Cyan
        Write-Host ('論理 CPU {0} 個（必要 {1} 個）    空きメモリ {2:N2} GiB（必要 {3:N2} GiB）' -f
            $computer.NumberOfLogicalProcessors,$Source.ProcessorCount,($free/1GB),($Source.MemoryStartup/1GB))
    }
    if ($computer.NumberOfLogicalProcessors -lt $Source.ProcessorCount -or $free -lt $Source.MemoryStartup) {
        throw '保存時の VM 設定に対して論理 CPU 数または空きメモリが不足しています。'
    }
    [string]$computer.Name
}

# A failed disk may have been removed before step 7. Use the existing
# same-host checks, never detach a drive or change the VM to make it eligible.
function Test-ReplacementHost($Source) {
    $vms=@(Get-VM -ErrorAction Stop)
    if (@($vms | Where-Object Name -like 'EdgeBox-Isolated-*').Count) {
        throw '以前の隔離試験 VM が残っています。'
    }
    $matched=@($vms | Where-Object { [string]$_.Id -eq $Source.VMId -or $_.Name -eq $Source.VMName })
    if (!$matched.Count) { return $true }
    if ($matched.Count -ne 1 -or [string]$matched[0].Id -cne $Source.VMId -or
        $matched[0].Name -cne $Source.VMName -or $matched[0].State -ne 'Off' -or
        $matched[0].Generation -ne 2 -or $matched[0].AutomaticStartAction -ne 'Nothing' -or
        @(Get-VMHardDiskDrive -VM $matched[0] -ErrorAction Stop).Count) {
        throw '元 VM の登録・停止・自動起動の無効化・ディスク未接続を確認してください。'
    }
    return $false
}

function Assert-PortableDisk($Expected,$Actual) {
    foreach ($key in 'Number','SerialNumber','UniqueId','Size','LogicalSectorSize') {
        if ([string]::IsNullOrWhiteSpace([string]$Expected.$key) -or
            [string]$Actual.$key -cne [string]$Expected.$key) { throw "予備 SSD が一致しません ($key)。" }
    }
    if ($Actual.IsOffline -ne $true -or $Actual.Ready -ne $true) { throw '予備 SSD のオフライン状態を確認できません。' }
}

function Read-PortableReceipt($Plan,$Image) {
    if (!(Test-Path -LiteralPath $receiptFile -PathType Leaf)) { throw '読み戻し検証済みの復元完了記録がありません。' }
    $done=Get-Content -LiteralPath $receiptFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($done.snapshot -cne $Plan.Snapshot -or $done.digest -cne $Image.digest -or $Plan.Digest -cne $Image.digest) {
        throw '緊急復旧の復元記録と物理バックアップの検証結果が一致しません。'
    }
    foreach ($key in 'VMId','VMName','DiskGuid','UniqueId','SerialNumber','Size','LogicalSectorSize','Generation','MemoryStartup','ProcessorCount') {
        if (!$Image.header.source.$key -or [string]$done.source.$key -cne [string]$Image.header.source.$key) {
            throw "復元完了記録の元 SSD または VM が一致しません ($key)。"
        }
    }
    Assert-PortableDisk $Plan.Spare $done.spare
    $done
}

function Wait-PortableGuest($Trial) {
    for ($i=0; $i -le 60; $i++) {
        $matchesVM=@(Get-VM -Id $Trial.VMId -ErrorAction Stop)
        if ($matchesVM.Count -ne 1 -or [string]$matchesVM[0].Id -ne $Trial.VMId -or
            $matchesVM[0].Name -ne $Trial.VMName -or $matchesVM[0].State -ne 'Running') {
            throw '隔離 VM の稼働状態が変わりました。Hyper-V マネージャーで確認してください。'
        }
        if ([string]$matchesVM[0].Heartbeat -in 'OkApplicationsHealthy','OkApplicationsUnknown') {
            Write-Host 'ゲスト OS のハートビートを確認しました。' -ForegroundColor Green
            return
        }
        if ($i -lt 60) { Start-Sleep -Seconds 3 }
    }
    throw '180 秒以内にゲスト OS のハートビートを確認できませんでした。強制停止は行いません。起動画面を確認してください。'
}

function Start-PortableTrial($Plan,$Image) {
    $done=Read-PortableReceipt $Plan $Image
    $source=$Image.header.source
    Write-Warning "復元先は予備 SSD $($done.spare.SerialNumber) です。起動すると SSD の内容が変わります。"
    Write-Warning '元の環境が停止していることを確認し、元 VM と同時に運用しないでください。'
    Write-Warning '単一の固定仮想 NIC は保存済みのアドレスを引き継ぎます。仮想スイッチや LAN には接続しません。'
    Confirm-PortableStep 'SOURCEOFF'
    Confirm-PortableStep 'BOOT'
    if ((Get-PortableHost $source -Quiet) -cne $Plan.Computer) { throw '復元先の PC が変わりました。' }
    $trial=Start-SpareBootTest -Source $source -DiskNumber $done.spare.Number -SerialNumber $done.spare.SerialNumber -UniqueId $done.spare.UniqueId -NewHost:($Plan.NewHost)
    if ($trial.State -ne 'Running' -or $trial.VMName -notmatch '\AEdgeBox-Isolated-[a-f0-9]{32}\z' -or
        !$trial.VMId -or $trial.VMId -eq $source.VMId -or $trial.DiskNumber -ne $done.spare.Number) {
        throw '作成した隔離 VM の登録を確認できません。Hyper-V マネージャーで状態を確認してください。'
    }
    Write-Host "隔離 VM  $($trial.VMName)    ディスク $($trial.DiskNumber)"
    Write-Host 'アプリの起動とライセンス認証は画面で確認してください。試験後はゲストから正常終了してください。'
    $viewerFailed=$false
    try { Start-Process -FilePath $viewer -ArgumentList @('localhost',$trial.VMName) -ErrorAction Stop }
    catch { $viewerFailed=$true; Write-Warning 'VMConnect を開けません。Hyper-V マネージャーから隔離 VM に接続してください。' }
    Wait-PortableGuest $trial
    if ($viewerFailed) { throw 'ゲスト応答を確認しましたが、VMConnect を開けませんでした。' }
}

function Invoke-PortableRecovery {
    $ErrorActionPreference='Stop'
    $created=$false
    $guard=[Threading.Mutex]::new($true,'Global\EdgeBoxPhysicalBackup',[ref]$created)
    if (!$created) { $guard.Dispose(); throw '別のバックアップ処理が実行中です。' }
    try {
        Import-Module (Join-Path $PSScriptRoot 'spare.psm1') -Scope Local -DisableNameChecking -Force
        $viewer=Join-Path $env:SystemRoot 'System32\vmconnect.exe'
        $planFile=Join-Path $store 'portable.json'
        $receiptFile=Join-Path $store 'restored.json'
        if (Test-Path -LiteralPath (Join-Path $store 'exchange.json')) {
            throw 'この PC で交換準備を検出しました。同じ PC の復旧手順を使用してください。'
        }
        $selected=$Snapshot
        if ($Action -eq 'PortableBoot') {
            if (!(Test-Path -LiteralPath $planFile -PathType Leaf)) { throw 'この PC での復元記録がありません。' }
            $plan=Get-Content -LiteralPath $planFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($plan.Version -ne 1 -or !$plan.Computer -or ($selected -and $plan.Snapshot -cne $selected)) {
                throw 'この PC での復元記録と保存 ID が一致しません。'
            }
            $selected=$plan.Snapshot
        } elseif ($Action -notin 'PortableCandidates','PortableRestore') { throw '緊急復旧の操作を指定してください。' }
        if ($selected -cnotmatch '\A[0-9a-f]{64}\z') { throw '物理バックアップの保存 ID を 64 桁で指定してください。' }
        $image=Get-VerifiedImage $selected
        if ($image.digest -cnotmatch '\A[0-9a-f]{64}\z') { throw '物理バックアップの検証記録を確認できません。' }
        $source=$image.header.source
        $localName=Get-PortableHost $source
        $newHost=Test-ReplacementHost $source
        if (!$newHost) { Write-Warning '元 VM が停止・切断済みです。元 VM の設定を変更せず予備 SSD を使用します。' }
        if ($Action -eq 'PortableBoot') {
            if ($localName -cne $plan.Computer -or $plan.NewHost -isnot [bool] -or $plan.NewHost -ne $newHost) { throw '復元記録の PC が一致しません。' }
            Start-PortableTrial $plan $image
            return
        }
        $candidate=Get-SpareCandidate -Source $source -NewHost:$newHost
        Write-Host "バックアップ元  $($source.VMName)    元 SSD  $($source.SerialNumber)"
        $candidate | Format-List Number,FriendlyName,SerialNumber,Size,LogicalSectorSize,IsOffline,Ready,Reason | Out-Host
        if ($Action -eq 'PortableCandidates') { return }
        if (!$diskSelected -or $candidate.Number -ne $DiskNumber) { throw '確認した予備 SSD のディスク番号を指定してください。' }
        Write-Warning '元の環境が停止しており、この PC での復旧が許可されている場合に限り続けてください。'
        if ($newHost) { Confirm-PortableStep 'NEWHOST' } else { Confirm-PortableStep 'SAMEHOST' }
        if (!$candidate.Ready) {
            Write-Warning "予備 SSD $($candidate.SerialNumber) をオフラインにします。"
            Confirm-PortableStep 'PREPARE'
            $null=Prepare-SpareCandidate -Source $source -DiskNumber $DiskNumber -SerialNumber $candidate.SerialNumber -UniqueId $candidate.UniqueId -NewHost:$newHost
        }
        $ready=Get-SpareCandidate -Source $source -DiskNumber $DiskNumber -NewHost:$newHost
        Assert-PortableDisk $candidate $ready
        Write-Warning "ディスク $DiskNumber $($ready.FriendlyName) $($ready.Size) バイトを上書きします。元に戻せません。"
        Confirm-PortableStep ("ERASE "+$ready.SerialNumber)
        if ((Get-PortableHost $source -Quiet) -cne $localName) { throw '復元先の PC が変わりました。' }
        $spare=Get-SpareCandidate -Source $source -DiskNumber $DiskNumber -NewHost:$newHost
        Assert-PortableDisk $ready $spare
        # A successful readback creates restored.json. An interruption cannot
        # reuse an earlier receipt, even for the same snapshot and spare.
        foreach ($prior in $receiptFile,$planFile) {
            if (Test-Path -LiteralPath $prior) {
                [IO.File]::Move($prior,($prior+'.previous-'+[guid]::NewGuid().ToString('N')))
            }
        }
        $plan=[ordered]@{Version=1;Computer=$localName;NewHost=$newHost;Snapshot=$selected;Digest=$image.digest;Spare=$spare}
        $file=[IO.File]::Open($planFile,'CreateNew','Write','None')
        try {
            $bytes=[Text.Encoding]::UTF8.GetBytes(($plan | ConvertTo-Json -Depth 8))
            $file.Write($bytes,0,$bytes.Length)
            $file.Flush($true)
        } finally { $file.Dispose() }
        $previousSpare=$env:EDGEBOX_SPARE
        $previousConfirmation=$env:EDGEBOX_WRITE_CONFIRM
        try {
            $env:EDGEBOX_SPARE=ConvertTo-Argument $spare
            $env:EDGEBOX_WRITE_CONFIRM=$selected+':'+$spare.SerialNumber
            Write-Host '全量検証、予備 SSD への書き込み、読み戻し照合を行います。ウィンドウを閉じないでください。'
            Invoke-Worker @('restore','--snapshot',$selected)
        } finally {
            $env:EDGEBOX_SPARE=$previousSpare
            $env:EDGEBOX_WRITE_CONFIRM=$previousConfirmation
        }
        $null=Read-PortableReceipt $plan $image
        Write-Host '読み戻し照合に成功しました。隔離起動を試せます。' -ForegroundColor Green
    } finally {
        $guard.ReleaseMutex()
        $guard.Dispose()
    }
}
