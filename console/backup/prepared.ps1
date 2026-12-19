#requires -Version 5.1
# Recovery after setup step 04. Only the local VM/adapter may be used.
# The source identity in the image and receipt must never be rewritten.
function Save-PreparedPlan($Plan,[string]$Phase,[switch]$Create) {
    $Plan.Phase=$Phase
    $tmp=$planFile+'.'+[guid]::NewGuid().ToString('N')
    $file=[IO.File]::Open($tmp,'CreateNew','Write','None')
    try {
        $bytes=[Text.Encoding]::UTF8.GetBytes(($Plan | ConvertTo-Json -Depth 12))
        $file.Write($bytes,0,$bytes.Length)
        $file.Flush($true)
    } finally { $file.Dispose() }
    if ($Create) { [IO.File]::Move($tmp,$planFile) }
    else { [IO.File]::Replace($tmp,$planFile,[Management.Automation.Language.NullString]::Value) }
}

function Assert-PreparedIdentity($Disk,[switch]$Register) {
    # Check every path used by vm-guard.psm1, even while the destination is
    # still empty and Get-RegisteredBackupDisk cannot be used yet.
    $expected=[ordered]@{SchemaVersion=1;UniqueId=$Disk.UniqueId;SerialNumber=$Disk.SerialNumber;Size=[uint64]$Disk.Size}
    $name='field-disk.identity.json'
    $target=Join-Path $project ('console\backup\'+$name)
    foreach ($folder in 'console\backup','setup\windows-host','console\windows-host','windows-host') {
        $file=Join-Path (Join-Path $project $folder) $name
        if (!(Test-Path -LiteralPath $file)) { continue }
        $item=Get-Item -LiteralPath $file -Force -ErrorAction Stop
        if ($item.PSIsContainer -or $item.Length -gt 1MB -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "バックアップ対象の登録ファイルを確認できません。$file"
        }
        $prior=Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$prior.SchemaVersion -cne '1' -or [string]$prior.Size -cne [string]$expected.Size -or
            ([string]$prior.UniqueId).Trim() -cne $expected.UniqueId -or
            ([string]$prior.SerialNumber).Trim() -cne $expected.SerialNumber) {
            throw "既存のバックアップ対象と手順 04 の SSD が一致しません。登録を上書きせず中止します。$file"
        }
    }
    if (!$Register) { return }
    $parent=Get-Item -LiteralPath (Split-Path $target -Parent) -Force -ErrorAction Stop
    while ($parent) {
        if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'リンク先に SSD を登録できません。' }
        $parent=$parent.Parent
    }
    if (!(Test-Path -LiteralPath $target)) {
        # Publish a complete record without replacing an existing file, even
        # if another program creates one after the check.
        $tmp=$target+'.'+[guid]::NewGuid().ToString('N')+'.tmp'
        $stream=[IO.File]::Open($tmp,'CreateNew','Write','None')
        try {
            try {
                $data=[Text.Encoding]::UTF8.GetBytes(($expected | ConvertTo-Json))
                $stream.Write($data,0,$data.Length)
                $stream.Flush($true)
            } finally { $stream.Dispose() }
            [IO.File]::Move($tmp,$target)
        } finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
    }
    $registered=Get-RegisteredBackupDisk -ProjectRoot $project
    if ($registered.Number -ne $Disk.Number -or $registered.Size -ne $Disk.Size -or
        ([string]$registered.UniqueId).Trim() -cne $Disk.UniqueId -or
        ([string]$registered.SerialNumber).Trim() -cne $Disk.SerialNumber) {
        throw '通常バックアップの対象と復元した SSD が一致しません。'
    }
}

function Get-PreparedSwitch($Local) {
    if (!$Local.SwitchName -or !$Local.SwitchId -or [guid]$Local.SwitchId -eq [guid]::Empty) {
        throw '手順 04 の外部スイッチ登録を確認できません。'
    }
    $sw=@(Get-VMSwitch -ErrorAction Stop | Where-Object { $_.Id -eq $Local.SwitchId -or $_.Name -eq $Local.SwitchName })
    if ($sw.Count -ne 1 -or [guid]$sw[0].Id -ne [guid]$Local.SwitchId -or $sw[0].Name -cne $Local.SwitchName -or
        $sw[0].SwitchType -ne 'External') { throw '手順 04 の外部スイッチの ID、名前、種類が一致しません。' }
    $sw[0]
}

function Get-PreparedLocalRegistration([ValidateSet('Original','Held','Isolated','Detached','Written','Refreshed','Attached','Running','Stopped','Reconnected')][string]$Stage,$Plan) {
    $setup=Get-Content -LiteralPath (Join-Path $project 'setup\settings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    if (!$setup.VMName -or !$setup.VMId -or [guid]$setup.VMId -eq [guid]::Empty -or !$setup.DiskUniqueId -or
        $setup.VMName -like 'EdgeBox-Isolated-*') {
        throw 'この PC で手順 04 の EdgeBox と専用 SSD が未登録です。旧 PC の設定はコピーせず、04 の結果を確認してください。'
    }
    $state=if ($Stage -eq 'Running') { 'Running' } else { 'Off' }
    $found=@(Get-VM -ErrorAction Stop | Where-Object { $_.Name -eq $setup.VMName -or [string]$_.Id -eq $setup.VMId })
    $vm=$found[0]
    if ($found.Count -ne 1 -or [string]$vm.Id -cne $setup.VMId -or $vm.Name -cne $setup.VMName -or
        $vm.Generation -ne 2 -or $vm.State -ne $state -or $vm.CheckpointType -ne 'Disabled' -or
        $vm.AutomaticStopAction -ne 'ShutDown' -or $vm.AutomaticStartAction -notin 'StartIfRunning','Nothing','Start' -or
        ($Stage -ne 'Original' -and $vm.AutomaticStartAction -ne 'Nothing') -or
        $vm.MemoryStartup -lt 512MB -or $vm.ProcessorCount -lt 1 -or
        (Get-VMFirmware -VM $vm -ErrorAction Stop).SecureBoot -ne 'Off' -or
        @(Get-VMDvdDrive -VM $vm -ErrorAction Stop | Where-Object Path).Count) {
        throw "手順 04 で作成した EdgeBox の識別情報、状態 ($state)、起動・終了設定を確認できません。"
    }

    $cards=@(Get-VMNetworkAdapter -VM $vm -ErrorAction Stop)
    $nic=$cards[0]
    if ($cards.Count -ne 1 -or !$nic.Id -or [string]$nic.MacAddressSpoofing -ne 'Off' -or
        $nic.DynamicMacAddressEnabled -isnot [bool] -or
        (!$nic.DynamicMacAddressEnabled -and ($nic.MacAddress -notmatch '^[0-9a-f][02468ace][0-9a-f]{10}$' -or $nic.MacAddress -eq '000000000000'))) {
        throw '手順 04 で EdgeBox に登録したネットワークアダプターが 1 つだけか、構成と MAC スプーフィングの無効設定を確認してください。'
    }
    if (!$setup.SwitchId -or ($Plan -and [guid]$setup.SwitchId -ne [guid]$Plan.Local.SwitchId)) {
        throw '手順 04 の設定と外部スイッチの ID を照合できません。'
    }
    if ($Stage -in 'Original','Held','Reconnected') {
        if ([guid]$setup.SwitchId -ne [guid]$nic.SwitchId) { throw '手順 04 の接続先を確認できません。' }
        $null=Get-PreparedSwitch $nic
    } elseif ($nic.Connected -ne $false -or $nic.SwitchName -or ($nic.SwitchId -and [guid]$nic.SwitchId -ne [guid]::Empty)) {
        throw '隔離を確認できません。構築済みの EdgeBox のネットワークアダプターが未接続であることを確認してください。'
    }

    $drives=@(Get-VMHardDiskDrive -VM $vm -ErrorAction Stop)
    $attached=$Stage -notin 'Detached','Written','Refreshed'
    $d=$drives[0]
    $number=if ($Plan) { $Plan.Spare.Number } else { $d.DiskNumber }
    if ($drives.Count -ne [int]$attached -or ($attached -and (
        !$d.Id -or !(Test-EdgeBoxPhysicalAttachment $d $number) -or $d.ControllerType -ne 'SCSI' -or
        $null -eq $d.ControllerNumber -or $null -eq $d.ControllerLocation))) {
        throw '手順 04 の SSD の物理接続、または切り離しを確認できません。'
    }
    $identity=[pscustomobject]@{
        VMId=[string]$vm.Id;VMName=$vm.Name;ProcessorCount=$vm.ProcessorCount;MemoryStartup=$vm.MemoryStartup
        State=$state;Auto=[string]$vm.AutomaticStartAction;Delay=$vm.AutomaticStartDelay
        AdapterId=[string]$nic.Id;Dynamic=$nic.DynamicMacAddressEnabled;Address=[string]$nic.MacAddress
        SwitchId=[string]$nic.SwitchId;SwitchName=$nic.SwitchName
        DiskNumber=$number;UniqueId=([string]$setup.DiskUniqueId).Trim();DriveId=[string]$d.Id
        ControllerNumber=$d.ControllerNumber;ControllerLocation=$d.ControllerLocation
    }
    if ($Plan) {
        $keys=@('VMId','VMName','ProcessorCount','MemoryStartup','AdapterId','Dynamic','DiskNumber','UniqueId')
        # A newly created dynamic adapter can receive its first address at first boot.
        if (!$identity.Dynamic -or $Stage -notin 'Running','Stopped','Reconnected') { $keys+='Address' }
        elseif ($Stage -ne 'Running' -and $identity.Address -and $identity.Address -ne '000000000000' -and
            $Plan.BootAddress -and $Plan.BootAddress -ne '000000000000' -and $identity.Address -ne $Plan.BootAddress) { throw '隔離起動後に現地 NIC のアドレスが変わりました。' }
        if ($Stage -eq 'Original') { $keys+='Auto' }
        if ($Stage -in 'Original','Held','Reconnected') { $keys+=@('SwitchId','SwitchName') }
        if ($attached) { $keys+=@('ControllerNumber','ControllerLocation') }
        if ($Stage -in 'Original','Held','Isolated') { $keys+='DriveId' }
        foreach ($key in $keys) {
            if ([string]$identity.$key -cne [string]$Plan.Local.$key) { throw "確認時から復元先の EdgeBox の登録が変わりました ($($key -replace '^VMId$', '登録 ID' -replace '^VMName$', '登録名'))。" }
        }
        if ($Stage -in 'Attached','Running','Stopped','Reconnected' -and $Plan.RestoredDriveId -and $identity.DriveId -cne $Plan.RestoredDriveId) {
            throw '読み戻し検証後に SSD の接続登録が変わりました。'
        }
    }
    [pscustomobject]@{VM=$vm;Local=$identity;Drive=$d;Adapter=$nic}
}

# Reject incomplete setups before streaming the entire backup. This check
# cannot approve a disk. Re-read the registration and inventory after verify.
function Test-PreparedSetup {
    $localVM=Get-PreparedLocalRegistration Original
    $target=$localVM.Local
    $found=@(Get-Disk -ErrorAction Stop | Where-Object {
        $_.Number -eq $target.DiskNumber -or ([string]$_.UniqueId).Trim() -eq $target.UniqueId
    })
    $disk=$found[0]
    if (!$target.UniqueId -or $found.Count -ne 1 -or $disk.Number -ne $target.DiskNumber -or
        ([string]$disk.UniqueId).Trim() -cne $target.UniqueId) {
        throw '手順 04 の専用 SSD と EdgeBox の接続先が一致しません。ディスク番号だけで選び直さず、登録と接続を確認してください。'
    }
    if ($disk.IsBoot -ne $false -or $disk.IsSystem -ne $false -or $disk.IsClustered -ne $false -or
        $disk.IsOffline -ne $true -or $disk.IsReadOnly -ne $false) {
        throw '手順 04 の専用 SSD がオフラインかつ書き込み可能で、Windows 用・クラスター用でないことを確認できません。'
    }
    if ($disk.PartitionStyle -notin 'RAW','MBR' -or $disk.NumberOfPartitions -ne 0) {
        throw "専用 SSD は $($disk.PartitionStyle)、区画 $($disk.NumberOfPartitions) 件です。未初期化 RAW または区画 0 件の空の MBR が必要です。初期化・消去はせずに対象を確認してください。"
    }
    if ($disk.PartitionStyle -eq 'MBR' -and ($disk.Signature -isnot [uint32] -or
        !$disk.Signature -or $disk.Signature -eq [uint32]::MaxValue)) {
        throw '専用 SSD の MBR 署名が無効です。初期化や消去はせず、未初期化 RAW または空の MBR の専用 SSD を確認してください。'
    }
    if ($Action -eq 'PreparedRestore' -and (!$diskSelected -or $DiskNumber -ne $disk.Number)) {
        throw 'ディスク番号が手順 04 と一致しません。「2」で確認してください。'
    }
    Write-Host "手順 04 の登録を確認しました。ディスク $($disk.Number)（$($disk.PartitionStyle)）。全量検証後に復元元と照合します。"
}

function Get-PreparedRegistration($Source,$Stage,$Plan) {
    $registration=Get-PreparedLocalRegistration $Stage $Plan
    $identity=$registration.Local
    if ([guid]$identity.VMId -eq [guid]$Source.VMId) {
        throw 'この PC の手順 04 で作成した別の EdgeBox と専用 SSD の設定が必要です。'
    }
    $restored=$Stage -in 'Written','Refreshed','Attached','Running','Stopped','Reconnected'
    $spare=Get-PreparedSpare -Source $Source -Prepared $identity -Restored:$restored -BeforeRefresh:($Stage -eq 'Written') -ExpectedSpare $Plan.Spare
    if ($Plan) { Assert-PortableDisk $Plan.Spare $spare }
    if ($spare.MbrSignature -and $Plan.Spare.MbrCode) {
        $spare | Add-Member -NotePropertyName MbrCode -NotePropertyValue $Plan.Spare.MbrCode
    }
    if ($Plan -and $Plan.Larger -cin 'grow','fit' -and $Stage -in 'Attached','Stopped','Reconnected') {
        Assert-PreparedGrowthDisk $spare $Plan.Growth
    }
    Assert-PreparedIdentity $spare
    [pscustomobject]@{VM=$registration.VM;Disk=$spare;Local=$identity;Drive=$registration.Drive;Adapter=$registration.Adapter}
}

function Get-PreparedLayouts($Image,$Disk) {
    $source=$Image.header.source
    $extra=[int64]$Disk.Size-[int64]$source.Size
    if ($Disk.LogicalSectorSize -ne $source.LogicalSectorSize -or [int64]$Disk.Size -le 0 -or
        [int64]$Disk.Size % $source.LogicalSectorSize -ne 0) {
        throw 'SSD の容量または論理セクターサイズを確認してください。'
    }
    $data=@($Image.header.partitions | Where-Object number -eq 9)
    $swap=@($Image.header.partitions | Where-Object number -eq 10)
    $tail=16KB+[int64]$source.LogicalSectorSize
    $result=[pscustomobject]@{Same=($extra -eq 0);Keep=($extra -ge $tail);Fit=$false;Grow=$false
        OldDataSize=0;DataSize=0;Used=$null}
    if ($data.Count -eq 1 -and $data[0].filesystem -eq 'btrfs' -and $data[0].size -gt 0 -and $data[0].offset -gt 0 -and
        $swap.Count -eq 1 -and $swap[0].filesystem -eq 'swap' -and $swap[0].size -gt 0) {
        # Mirror the Python plan's MiB alignment. The WSL trial is authoritative.
        $end=[int64]$Disk.Size-$tail
        $swapStart=$end-($end % 1MB)-[int64]$swap[0].size
        $result.DataSize=$swapStart-[int64]$data[0].offset
        $result.OldDataSize=[int64]$data[0].size
        $result.Used=$data[0].used_bytes
        $validTail=($data[0].total_bytes -eq $result.OldDataSize -and !$swap[0].omitted -and
            [int64]$data[0].offset + $result.OldDataSize -eq $swap[0].offset)
        $result.Fit=($validTail -and $result.Used -gt 0 -and $result.Used -le $result.OldDataSize -and
            $result.DataSize -gt $result.Used -and (!$result.Same -or $result.DataSize -gt $result.OldDataSize))
        $result.Grow=($validTail -and $extra -ge 16GB -and $swapStart -ge $source.Size -and !$data[0].reason -and
            $result.DataSize -gt $result.OldDataSize)
    }
    $result
}

function Show-PreparedLayouts($Layouts,$Image,$Disk) {
    Write-Host ('元の SSD {0:N2} GiB    復元先 {1:N2} GiB' -f ($Image.header.source.Size/1GB),($Disk.Size/1GB))
    if ($Layouts.Same) { Write-Host '同容量です。元の領域構成のまま復元する場合は PREPARE を使用します。WSL 2 は不要です。' }
    if ($Layouts.Fit) {
        Write-Host ('FIT    1～8 番を保ち、スワップを末尾に配置します。9 番の VAR_FIELD は {0:N2} GiB → 約 {1:N2} GiB' -f
            ($Layouts.OldDataSize/1GB),($Layouts.DataSize/1GB)) -ForegroundColor Cyan
        if ($Layouts.DataSize -lt $Layouts.OldDataSize) {
            if ($null -ne $Layouts.Used) {
                Write-Host ('9 番の使用量は約 {0:N2} GiB です。使用量だけでは縮小できるか判断できません。' -f ($Layouts.Used/1GB))
            }
            Write-Host 'データの配置や管理領域によって縮小できない場合があります。'
        }
        Write-Host 'FIT では一時コピーで事前に調整・検証します。失敗した場合、EdgeBox と復元先 SSD は変更しません。'
    }
    if ($Layouts.Keep) { Write-Host 'KEEP   元と同じ領域に復元します。余りは未割り当てのまま残します。' }
    if ($Layouts.Grow) { Write-Host 'GROW   復元先に書き込んだ後、Linux で 9 番の Btrfs を拡張します。' }
    if (!$Layouts.Same -and !$Layouts.Fit -and !$Layouts.Keep) {
        if ($Layouts.DataSize -gt 0 -and $Layouts.DataSize -le $Layouts.Used) {
            throw ('9 番に確保できる約 {0:N2} GiB では足りません。使用量は約 {1:N2} GiB で、管理領域などの空きも必要です。' -f
                ($Layouts.DataSize/1GB),($Layouts.Used/1GB))
        }
        throw '固定領域とスワップを除いたデータ領域を確保できないか、9 番と 10 番の構成を確認できません。'
    }
}

function Select-PreparedLayout($Layouts) {
    if ($Layouts.Same) {
        if (!$Layouts.Fit) { return $null }
        $choice=Read-Host '元のまま復元する場合は PREPARE、末尾の空きを活用する場合は FIT と入力'
        if ($choice -ceq 'PREPARE') { return $null }
        if ($choice -ceq 'FIT') { return 'fit' }
        throw '入力が一致しないため中止しました。'
    }
    $choices=@('FIT','KEEP','GROW' | Where-Object { $Layouts.$_ })
    $choice=Read-Host "復元方法を入力してください（$($choices -join ' / ')）"
    if ($choice -cnotin $choices) {
        if ($choice -ceq 'GROW') { throw 'GROW は追加容量 16 GiB 以上で、領域の移動と拡張が可能な場合だけ使用できます。' }
        throw '利用できる復元方法が選択されなかったため中止しました。'
    }
    if ($choice -ceq 'GROW') { $null=Test-PreparedGrowth }
    $choice.ToLowerInvariant()
}

function Assert-PreparedGrowth($Plan,$Image,$Growth) {
    $data=@($Image.header.partitions | Where-Object number -eq 9)
    $swap=@($Image.header.partitions | Where-Object number -eq 10)
    $layouts=Get-PreparedLayouts $Image $Plan.Spare
    if ($Plan.Larger -ceq 'fit') {
        if (!$layouts.Fit -or $Growth.fitVerified -isnot [bool] -or !$Growth.fitVerified -or
            $Growth.dataSize -ne $layouts.DataSize) { throw 'FIT の検証記録または領域サイズが一致しません。' }
    } elseif (!$layouts.Grow -or $Growth.fitVerified -or $Growth.dataSize -le $Growth.oldDataSize -or
        $Growth.swapOffset -lt $Image.header.source.Size) { throw 'GROW の拡張記録を照合できません。' }
    if ($Growth.verified -isnot [bool] -or !$Growth.verified -or $Growth.dataNumber -ne 9 -or $Growth.swapNumber -ne 10 -or
        $data.Count -ne 1 -or $data[0].filesystem -ne 'btrfs' -or $swap.Count -ne 1 -or $swap[0].filesystem -ne 'swap' -or
        $Growth.targetSize -ne $Plan.Spare.Size -or
        $Growth.dataOffset -ne $data[0].offset -or $Growth.oldDataSize -ne $data[0].size -or
        $Growth.oldSwapOffset -ne $swap[0].offset -or $Growth.swapSize -ne $swap[0].size -or
        [int64]$Growth.dataOffset + $Growth.dataSize -ne $Growth.swapOffset -or
        [int64]$Growth.swapOffset + $Growth.swapSize + 16KB + $Plan.Spare.LogicalSectorSize -gt $Growth.targetSize -or
        $Growth.deviceId -lt 1 -or $Growth.fsSize -ne $Growth.oldDataSize -or
        !$Growth.dataGuid -or !$Growth.swapGuid -or !$Growth.fsUuid -or [guid]$Growth.dataGuid -eq [guid]::Empty -or
        [guid]$Growth.swapGuid -eq [guid]::Empty -or [guid]$Growth.dataGuid -eq [guid]$Growth.swapGuid -or
        [guid]$Growth.fsUuid -eq [guid]::Empty -or $Growth.swapSha256 -cnotmatch '\A[0-9a-f]{64}\z') {
        throw 'VAR_FIELD とスワップ領域の移動・拡張記録を照合できません。'
    }
    if ($Plan.Phase -cne 'writing' -and
        ($Growth | ConvertTo-Json -Compress) -cne ($Plan.Growth | ConvertTo-Json -Compress)) {
        throw '読み戻し後に拡張記録が変わりました。'
    }
}

function Assert-PreparedGrowthDisk($Disk,$Growth) {
    $parts=@(Get-Partition -DiskNumber $Disk.Number -ErrorAction Stop)
    foreach ($prefix in 'data','swap') {
        $part=@($parts | Where-Object { $_.DiskNumber -eq $Disk.Number -and $_.PartitionNumber -eq $Growth.($prefix+'Number') })
        if ($part.Count -ne 1 -or [guid]$part[0].Guid -ne [guid]$Growth.($prefix+'Guid') -or
            $part[0].Offset -ne $Growth.($prefix+'Offset') -or $part[0].Size -ne $Growth.($prefix+'Size')) {
            throw '復元した SSD の GPT と拡張記録が一致しません。'
        }
    }
}

function Read-PreparedReceipt($Plan,$Image) {
    $done=Read-PortableReceipt $Plan $Image
    if ($Plan.RecoveredStaticAdapter) {
        $saved=Get-IsolatedAdapterAddress $Image.header.source
        if (!$saved -or $Plan.Local.Dynamic -ne $false -or $Plan.Local.Address -ne $saved -or
            (Get-IsolatedAdapterAddress $done.source) -ne $saved -or
            ($Plan.BootAddress -and $Plan.BootAddress -ne $saved)) {
            throw '復元した固定 MAC と検証済みイメージまたは読み戻し記録が一致しません。'
        }
    }
    if ([string]$done.spare.MbrSignature -cne [string]$Plan.Spare.MbrSignature -or
        [string]$done.spare.MbrCode -cne [string]$Plan.Spare.MbrCode) {
        throw '復元記録の MBR 署名または起動コードが確認時の計画と一致しません。'
    }
    $layouts=Get-PreparedLayouts $Image $Plan.Spare
    if (!$layouts.Same -or $Plan.Larger) {
        if ($Plan.Larger -cnotin 'keep','grow','fit' -or !$layouts.($Plan.Larger) -or $done.larger -cne $Plan.Larger -or
            !$done.PSObject.Properties['growth'] -or
            ($Plan.Larger -ceq 'keep' -and $null -ne $done.growth) -or
            ($Plan.Larger -cin 'grow','fit' -and $done.growth -isnot [pscustomobject])) {
            throw 'SSD の復元方法が確認時の計画と一致しません。'
        }
        if ($Plan.Larger -cin 'grow','fit') {
            Assert-PreparedGrowth $Plan $Image $done.growth
            if ($Plan.Phase -notin 'writing','growing' -and ($Plan.GrowthComplete -isnot [bool] -or !$Plan.GrowthComplete)) {
                throw 'Linux での Btrfs 拡張完了を確認できません。'
            }
        }
    } elseif ($Plan.Larger -or $done.larger -or $null -ne $done.growth) {
        throw '同一容量の SSD に拡張記録があります。'
    }
    $done
}

function Invoke-PreparedWrite($Plan,$Image,$Layouts) {
    $source=$Image.header.source
    Write-Warning '復元先の EdgeBox の自動起動を保留し、ネットワークアダプターを切断し、SSD の接続登録だけを外します。自動では LAN に戻しません。'
    $Plan.Larger=Select-PreparedLayout $Layouts
    if (!$Layouts.Same -or !$Layouts.Fit -or $Plan.Larger) { Confirm-PortableStep 'PREPARE' }
    Write-Warning "ディスク $($Plan.Spare.Number) $($Plan.Spare.FriendlyName) $($Plan.Spare.Size) バイトを上書きします。元に戻せません。"
    Confirm-PortableStep ('ERASE '+$Plan.Spare.SerialNumber)
    if (Test-Path -LiteralPath $receiptFile) { throw '以前の復元記録があるため上書きしません。' }
    $current=Get-PreparedRegistration $source Original $Plan
    if ((Get-PortableHost $current.VM -Quiet) -cne $Plan.Computer) { throw '復元先の PC が変わりました。' }
    if ($Plan.Larger -ceq 'fit') {
        # Trial on a private copy before disabling autostart or detaching anything.
        $null=Invoke-FitPreparation -Plan $Plan -Image $Image
        if (Test-Path -LiteralPath $receiptFile) { throw '調整中に別の復元記録が作成されました。' }
        $current=Get-PreparedRegistration $source Original $Plan
        if ((Get-PortableHost $current.VM -Quiet) -cne $Plan.Computer) { throw '復元先の PC が変わりました。' }
    }
    $null=Test-PreparedBoundary $current.Disk
    Save-PreparedPlan $Plan 'holding' -Create
    Set-VM -VM $current.VM -AutomaticStartAction Nothing -ErrorAction Stop
    $current=Get-PreparedRegistration $source Held $Plan
    Disconnect-VMNetworkAdapter -VMNetworkAdapter $current.Adapter -ErrorAction Stop
    $current=Get-PreparedRegistration $source Isolated $Plan
    Remove-VMHardDiskDrive -VMHardDiskDrive $current.Drive -ErrorAction Stop
    $current=Get-PreparedRegistration $source Detached $Plan
    if ((Get-PortableHost $current.VM -Quiet) -cne $Plan.Computer) { throw '復元先の PC が変わりました。' }
    Save-PreparedPlan $Plan 'writing'
    $previousSpare=$env:EDGEBOX_SPARE
    $previousConfirmation=$env:EDGEBOX_WRITE_CONFIRM
    try {
        $env:EDGEBOX_SPARE=ConvertTo-Argument $current.Disk
        $env:EDGEBOX_WRITE_CONFIRM=$Plan.Snapshot+':'+$current.Disk.SerialNumber
        Write-Host '全量検証、SSD への書き込み、読み戻し照合を行います。ウィンドウを閉じないでください。'
        $options=@('restore','--snapshot',$Plan.Snapshot)
        if ($Plan.Larger) { $options+=@('--larger',$Plan.Larger) }
        Invoke-Worker $options
    } finally {
        $env:EDGEBOX_SPARE=$previousSpare
        $env:EDGEBOX_WRITE_CONFIRM=$previousConfirmation
    }
    $receipt=Read-PreparedReceipt $Plan $Image
    if ($Plan.Larger -cin 'grow','fit') { $Plan.Growth=$receipt.growth }
    if ($Plan.Larger -ceq 'fit') { $Plan.GrowthComplete=$true }
    Save-PreparedPlan $Plan 'readback'
    $null=Get-PreparedRegistration $source Written $Plan
    Update-Disk -UniqueId $Plan.Spare.UniqueId -ErrorAction Stop
    if ($Plan.Larger -ceq 'grow') { Save-PreparedPlan $Plan 'growing' }
    Complete-PreparedWrite $Plan $Image
}

function Complete-PreparedWrite($Plan,$Image,[switch]$Resume) {
    $source=$Image.header.source
    $current=Get-PreparedRegistration $source Refreshed $Plan
    if ($Plan.Larger -ceq 'fit') {
        $receipt=Read-PreparedReceipt $Plan $Image
        Assert-PreparedGrowthDisk $current.Disk $receipt.growth
    }
    if ($Plan.Larger -ceq 'grow') {
        $receipt=Read-PreparedReceipt $Plan $Image
        Assert-PreparedGrowthDisk $current.Disk $receipt.growth
        if ((Get-PortableHost $current.VM -Quiet) -cne $Plan.Computer) { throw '復元先の PC が変わりました。' }
        if ($Resume) {
            Write-Host "検証済みの SSD  ディスク $($current.Disk.Number)  $($current.Disk.SerialNumber)"
            Write-Host 'SSD 全体を再度上書きせず、Linux での VAR_FIELD 拡張処理から再開します。'
            if ($Action -eq 'PreparedCandidates') { return }
            if (!$diskSelected -or $DiskNumber -ne $current.Disk.Number) { throw '確認した専用 SSD の番号を指定してください。' }
            $null=Test-PreparedGrowth
            Confirm-PortableStep 'RESUME'
            $receipt=Read-PreparedReceipt $Plan $Image
            $current=Get-PreparedRegistration $source Refreshed $Plan
            Assert-PreparedGrowthDisk $current.Disk $receipt.growth
            if ((Get-PortableHost $current.VM -Quiet) -cne $Plan.Computer) { throw '復元先の PC が変わりました。' }
        }
        try {
            $null=Invoke-PreparedGrowth -Plan $Plan -Image $Image -Receipt $receipt
        } catch {
            Write-Warning '拡張処理を完了できません。EdgeBox の停止と SSD の切り離しを確認後、同じ復元操作で拡張を再開できます。'
            throw
        }
        $current=Get-PreparedRegistration $source Refreshed $Plan
        $receipt=Read-PreparedReceipt $Plan $Image
        Assert-PreparedGrowthDisk $current.Disk $receipt.growth
        $Plan.GrowthComplete=$true
        Save-PreparedPlan $Plan 'expanded'
    }
    $connection=@{VM=$current.VM;DiskNumber=$current.Disk.Number;ControllerType='SCSI'
        ControllerNumber=$Plan.Local.ControllerNumber;ControllerLocation=$Plan.Local.ControllerLocation}
    Add-VMHardDiskDrive @connection -ErrorAction Stop
    $current=Get-PreparedRegistration $source Attached $Plan
    $Plan.RestoredDriveId=$current.Local.DriveId
    Set-VMFirmware -VM $current.VM -FirstBootDevice $current.Drive -ErrorAction Stop
    $null=Get-PreparedRegistration $source Attached $Plan
    Save-PreparedPlan $Plan 'ready'
    Write-Host '読み戻し照合と再接続が完了しました。EdgeBox は停止、LAN は未接続です。次は隔離起動を選んでください。' -ForegroundColor Green
}

function Restore-PreparedAdapter($Plan,$Image) {
    # Only the verified image supplies the address. Never replace an adapter,
    # accept free-form input, attach a switch or edit a source receipt.
    $source=$Image.header.source
    $saved=Get-IsolatedAdapterAddress $source
    $done=Read-PreparedReceipt $Plan $Image
    if ($Plan.Phase -cne 'ready' -or !$Plan.RestoredDriveId -or !$saved -or
        (Get-IsolatedAdapterAddress $done.source) -ne $saved -or $Plan.RecoveredStaticAdapter) {
        throw '検証済みイメージと読み戻し記録に一致する固定 MAC が必要です。'
    }
    $adapters=@(Get-VMNetworkAdapter -All -ErrorAction Stop) + @(Get-NetAdapter -IncludeHidden -ErrorAction Stop)
    foreach ($item in $adapters) {
        if (([string]$item.MacAddress -replace '[-:.\s]','') -eq $saved) {
            throw '元の固定 MAC がこの PC で既に使われています。'
        }
    }
    $current=Get-PreparedRegistration $source Attached $Plan
    if (!$current.Local.Dynamic -or $current.Adapter.Connected -or $current.VM.State -ne 'Off' -or
        (Get-PortableHost $current.VM -Quiet) -cne $Plan.Computer) {
        throw '同じ PC で EdgeBox を停止し、未接続で MAC アドレスが動的なネットワークアダプターを確認してください。'
    }
    Save-PreparedPlan $Plan 'restoringOriginalAdapter'
    Set-VMNetworkAdapter -VMNetworkAdapter $current.Adapter -StaticMacAddress $saved -ErrorAction Stop
    $Plan.Local.Dynamic=$false
    $Plan.Local.Address=$saved
    $Plan | Add-Member -NotePropertyName RecoveredStaticAdapter -NotePropertyValue $true
    $null=Get-PreparedRegistration $source Attached $Plan
    $null=Read-PreparedReceipt $Plan $Image
    Save-PreparedPlan $Plan 'ready'
    Write-Host '元の固定 MAC を現地のネットワークアダプターに引き継ぎました。LAN は未接続です。'
}

function Start-PreparedGuest($Plan,$Image) {
    $source=$Image.header.source
    $null=Read-PreparedReceipt $Plan $Image
    $current=Get-PreparedRegistration $source Attached $Plan
    if ((Get-PortableHost $current.VM) -cne $Plan.Computer) { throw '復元した PC と一致しません。' }
    Write-Host "対象  $($Plan.Computer)  登録名 $($Plan.Local.VMName)  SSD $($Plan.Spare.SerialNumber)"
    Write-Warning '起動すると復元した SSD が更新されます。元の PC は停止したままにしてください。現地のネットワークアダプターを未接続のまま使用します。'
    Confirm-PortableStep 'SOURCEOFF'
    $saved=Get-IsolatedAdapterAddress $source
    if ($saved -and $current.Local.Dynamic) {
        Write-Warning '元の EdgeBox に固定 MAC が 1 件あります。動的 MAC のまま起動すると、ライセンスの不一致が起きる場合があります。'
        Write-Host '同じ EdgeBox の移設で固定 MAC を引き継ぐ権限があり、元の EdgeBox が再開せず、ほかの機器と重複しない場合のみ STATIC を選べます。'
        $choice=Read-Host '元の固定 MAC を引き継ぐ場合は STATIC、現地の動的 MAC で起動する場合は BOOT'
        if ($choice -ceq 'STATIC') {
            Confirm-PortableStep 'BOOT'
            Restore-PreparedAdapter $Plan $Image
        } elseif ($choice -cne 'BOOT') { throw '入力が一致しないため中止しました。' }
    } else { Confirm-PortableStep 'BOOT' }
    $null=Read-PreparedReceipt $Plan $Image
    $current=Get-PreparedRegistration $source Attached $Plan
    Set-VMFirmware -VM $current.VM -FirstBootDevice $current.Drive -ErrorAction Stop
    $current=Get-PreparedRegistration $source Attached $Plan
    if ((Get-PortableHost $current.VM -Quiet) -cne $Plan.Computer) { throw '復元先の PC が変わりました。' }
    # One-shot receipt. Never retry an uncertain start automatically.
    Save-PreparedPlan $Plan 'starting'
    Start-VM -VM $current.VM -ErrorAction Stop | Out-Null
    $null=Get-PreparedRegistration $source Running $Plan
    Save-PreparedPlan $Plan 'started'
    $name=$Plan.Local.VMName
    try { Start-Process -FilePath $viewer -ArgumentList @('localhost',('"'+$name.Replace('"','')+'"')) -ErrorAction Stop }
    catch { Write-Warning 'EdgeBox の画面を開けません。Windows の管理ツールから接続してください。' }
    Wait-PortableGuest $Plan.Local
    $running=Get-PreparedRegistration $source Running $Plan
    $Plan.BootAddress=$running.Local.Address
    Save-PreparedPlan $Plan 'heartbeat'
    Write-Host 'OS の応答を確認しました。画面で EdgeBox の動作とライセンスを確認後、画面内の操作で正常終了してください。LAN と自動起動は保留中です。' -ForegroundColor Green
}

function Connect-PreparedGuest($Plan,$Image) {
    $source=$Image.header.source
    $null=Read-PreparedReceipt $Plan $Image
    $current=Get-PreparedRegistration $source Stopped $Plan
    if ((Get-PortableHost $current.VM) -cne $Plan.Computer) { throw '復元した PC と一致しません。' }
    $switch=Get-PreparedSwitch $Plan.Local
    if ($Plan.RecoveredStaticAdapter) { Write-Warning '元の固定 MAC を使用中です。元の EdgeBox の停止継続と MAC・IP の重複がないことを確認してください。' }
    Write-Host "接続先  $($Plan.Computer)  登録名 $($Plan.Local.VMName)  LAN $($switch.Name)  $($switch.Id)"
    Write-Warning '元の PC の停止、EdgeBox の正常終了と IP の重複がないことを確認してください。次の起動から設備との通信が再開する可能性があります。'
    Write-Host "復元した SSD（$($current.Disk.SerialNumber)）を今後のバックアップ対象として登録し、手順 04 の外部スイッチへの接続を戻します。"
    Write-Host '既存のディスク登録は上書きしません。ここでは EdgeBox の起動、自動起動や定期バックアップの設定は行いません。'
    Confirm-PortableStep 'SOURCEOFF'
    Confirm-PortableStep 'CONNECT'
    $null=Read-PreparedReceipt $Plan $Image
    $current=Get-PreparedRegistration $source Stopped $Plan
    if ((Get-PortableHost $current.VM -Quiet) -cne $Plan.Computer) { throw '復元先の PC が変わりました。' }
    $null=Get-PreparedSwitch $Plan.Local
    Assert-PreparedIdentity $current.Disk -Register
    $current=Get-PreparedRegistration $source Stopped $Plan
    $switch=Get-PreparedSwitch $Plan.Local
    Save-PreparedPlan $Plan 'connecting'
    Connect-VMNetworkAdapter -VMNetworkAdapter $current.Adapter -SwitchName $switch.Name -ErrorAction Stop
    $null=Get-PreparedRegistration $source Reconnected $Plan
    Save-PreparedPlan $Plan 'connected'
    Write-Host 'SSD のバックアップ対象登録を確認し、LAN の登録を戻しました。EdgeBox は停止、自動起動は保留中です。通常運用に移る際にセットアップの 06 と 07 を実行してください。' -ForegroundColor Green
}

function Invoke-PreparedRecovery {
    $ErrorActionPreference='Stop'
    $created=$false
    $guard=[Threading.Mutex]::new($true,'Global\EdgeBoxPhysicalBackup',[ref]$created)
    if (!$created) { $guard.Dispose(); throw '別のバックアップ処理が実行中です。' }
    $cpu=$setupLock=$null
    $planFile=Join-Path $store 'prepared.json'
    $receiptFile=Join-Path $store 'restored.json'
    try {
        Import-Module (Join-Path $PSScriptRoot 'spare.psm1') -Scope Local -DisableNameChecking -Force
        Import-Module (Join-Path $PSScriptRoot '..\windows-cpu-partition\cpu-tool.psm1') -Scope Local -Force
        $viewer=Join-Path $env:SystemRoot 'System32\vmconnect.exe'
        if (!(Test-Path -LiteralPath (Join-Path $project 'setup\settings.json') -PathType Leaf)) {
            throw '復元先でセットアップの手順 04 を完了してください。自動起動の設定は復元後に行ってください。'
        }
        try { $setupLock=[IO.File]::Open((Join-Path $project 'setup\setup.lock'),'OpenOrCreate','ReadWrite','None') }
        catch { throw 'セットアップとの排他を確認できません。セットアップが終了してからやり直してください。' }
        $cpu=Enter-EdgeBoxCpuPlanLock
        foreach ($other in 'exchange.json','portable.json') {
            if (Test-Path -LiteralPath (Join-Path $store $other)) { throw '別の復元手順が進行中です。' }
        }
        $selected=$Snapshot
        $resumeGrowth=$false
        if ($Action -in 'PreparedBoot','PreparedReconnect') {
            if (!(Test-Path -LiteralPath $planFile -PathType Leaf)) { throw '構築済みの EdgeBox への復元記録がありません。' }
            $plan=Get-Content -Raw -LiteralPath $planFile -Encoding UTF8 | ConvertFrom-Json
            $requiredPhase=if ($Action -eq 'PreparedBoot') { 'ready' } else { 'heartbeat' }
            if ($plan.Version -ne 1 -or $plan.Phase -cne $requiredPhase -or !$plan.RestoredDriveId -or
                !$plan.Computer -or ($selected -and $selected -cne $plan.Snapshot)) {
                if ($Action -eq 'PreparedReconnect') { throw 'この世代の隔離起動で EdgeBox の応答を確認した記録が必要です。' }
                throw '構築済みの EdgeBox への復元記録が未完了、起動済み、または指定の保存 ID と異なります。'
            }
            $selected=$plan.Snapshot
        } elseif ($Action -in 'PreparedCandidates','PreparedRestore') {
            if (Test-Path -LiteralPath $planFile -PathType Leaf) {
                $plan=Get-Content -Raw -LiteralPath $planFile -Encoding UTF8 | ConvertFrom-Json
                $resumeGrowth=($plan.Version -eq 1 -and $plan.Phase -ceq 'growing' -and $plan.Larger -ceq 'grow' -and
                    !$plan.RestoredDriveId -and !$plan.GrowthComplete -and $plan.Computer -and $selected -ceq $plan.Snapshot)
            }
            if (!$resumeGrowth -and ((Test-Path -LiteralPath $planFile) -or (Test-Path -LiteralPath $receiptFile))) {
                throw "前回の復元記録が存在します。再度上書きせず、状態を確認してください。$store"
            }
        } else { throw '構築済みの EdgeBox の復元操作を指定してください。' }
        if ($selected -cnotmatch '\A[0-9a-f]{64}\z') { throw '物理バックアップの保存 ID を 64 桁で指定してください。' }
        if (!$resumeGrowth -and $Action -in 'PreparedCandidates','PreparedRestore') {
            Test-PreparedSetup
        }
        $image=Get-VerifiedImage $selected
        if ($image.digest -cnotmatch '\A[0-9a-f]{64}\z') { throw '物理バックアップの検証記録を確認できません。' }
        if ($image.header.source.State -ne 'Off' -or $image.header.source.Generation -ne 2 -or
            $image.header.source.ProcessorCount -lt 1 -or $image.header.source.MemoryStartup -lt 512MB) {
            throw '正常停止した第 2 世代の EdgeBox の物理バックアップが必要です。'
        }
        if ($Action -in 'PreparedBoot','PreparedReconnect') {
            if ($Action -eq 'PreparedBoot') { Start-PreparedGuest $plan $image }
            else { Connect-PreparedGuest $plan $image }
            return
        }
        if ($resumeGrowth) {
            Complete-PreparedWrite $plan $image -Resume
            return
        }
        $current=Get-PreparedRegistration $image.header.source Original
        $computer=Get-PortableHost $current.VM
        Write-Host "構築済みの EdgeBox  $($current.Local.VMName)  $($current.Local.VMId)   外部スイッチ  $($current.Local.SwitchName)"
        $current.Disk | Format-List Number,FriendlyName,SerialNumber,Size,LogicalSectorSize,IsOffline | Out-Host
        if ($current.Disk.MbrSignature) {
            Write-Host ('手順 04 の SSD は MBR 初期化済みです。署名 0x{0:X8}、パーティション 0 件。' -f $current.Disk.MbrSignature)
        }
        $null=Test-PreparedBoundary $current.Disk
        Write-Warning '復元すると SSD 全体が上書きされます。パーティションがなくても、以前のデータが残っている可能性があります。'
        $layouts=Get-PreparedLayouts $image $current.Disk
        Show-PreparedLayouts $layouts $image $current.Disk
        if ($Action -eq 'PreparedCandidates') {
            Write-Host '確認完了。SSD への書き込みや EdgeBox の変更はありません。上書きが許可された専用 SSD か、番号・型番・シリアルを照合してください。' -ForegroundColor Green
            return
        }
        if (!$diskSelected -or $DiskNumber -ne $current.Disk.Number) { throw '確認した専用 SSD の番号を指定してください。' }
        $plan=[ordered]@{Version=1;Phase='';Computer=$computer;Snapshot=$selected;Digest=$image.digest;Larger=$null
            Spare=$current.Disk;Local=$current.Local;RestoredDriveId='';BootAddress='';Growth=$null;GrowthComplete=$false;Created=[datetime]::UtcNow.ToString('o')}
        Invoke-PreparedWrite $plan $image $layouts
    } catch {
        if ([IO.File]::Exists($planFile)) {
            Write-Warning "自動では接続・起動設定を戻しません。手順 04 や自動起動を再実行する前に EdgeBox・LAN・SSD と記録を確認してください。$planFile"
        }
        throw
    } finally {
        if ($cpu) { $cpu.ReleaseMutex(); $cpu.Dispose() }
        if ($setupLock) { $setupLock.Dispose() }
        $guard.ReleaseMutex()
        $guard.Dispose()
    }
}
