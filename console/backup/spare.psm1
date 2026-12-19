#requires -Version 5.1
# Disk writes and readback verification belong to the caller. No automatic
# selection, format, online operation, VM removal or guest shutdown here.

function Get-IsolatedAdapterAddress($Source) {
    # Only a single static address recorded with the source VM can be carried
    # over. Never accept a caller-supplied address or preserve a switch binding.
    $saved=@($Source.Networks)
    if ($saved.Count -ne 1 -or $saved[0].DynamicMacAddressEnabled -isnot [bool] -or
        $saved[0].DynamicMacAddressEnabled) { return '' }
    $value=[string]$saved[0].MacAddress
    if ($value -notmatch '\A[0-9a-f][02468ace][0-9a-f]{10}\z' -or $value -eq '000000000000') {
        throw 'ネットワークアダプターに保存された固定 MAC アドレスが無効です。'
    }
    $value.ToUpperInvariant()
}

function Get-SpareOwners {
    param($Source,[switch]$NewHost,[string]$TestId='',$Prepared)
    $address=Get-IsolatedAdapterAddress $Source
    if ($Prepared) {
        if (!$NewHost -or $TestId -or !$Prepared.VMId -or $Prepared.VMId -eq $Source.VMId -or
            !$Prepared.VMName -or $Prepared.VMName -like 'EdgeBox-Isolated-*') { throw '構築済みの EdgeBox の指定が不正です。' }
        # Check the actual local adapter, including any verified static setting
        # already restored at the operator's request before isolated boot.
        $address=$Prepared.Address
        if ($Prepared.Dynamic -and $address -eq '000000000000') { $address='' }
    }
    $original=$null
    $owned=@()
    foreach ($vm in @(Get-VM -ErrorAction Stop)) {
        $drives=@(Get-VMHardDiskDrive -VM $vm -ErrorAction Stop)
        if ($Prepared -and ([string]$vm.Id -eq $Prepared.VMId -or $vm.Name -eq $Prepared.VMName)) {
            if ($original -or [string]$vm.Id -cne $Prepared.VMId -or $vm.Name -cne $Prepared.VMName -or
                $vm.Generation -ne 2 -or $vm.State -ne $Prepared.State -or
                $vm.AutomaticStartAction -ne $Prepared.Auto -or
                $drives.Count -ne [int][bool]$Prepared.DriveId -or
                ($drives.Count -and ([string]$drives[0].Id -cne $Prepared.DriveId -or
                    !(Test-EdgeBoxPhysicalAttachment $drives[0] $Prepared.DiskNumber)))) {
                throw '構築済みの EdgeBox の登録、起動設定または物理ディスクの接続が変わりました。'
            }
            $original=$vm
        } elseif ([string]$vm.Id -eq $Source.VMId -or $vm.Name -eq $Source.VMName) {
            if ($NewHost) { throw 'この PC に元の EdgeBox と同じ名前または ID の登録があります。別 PC への復元はできません。' }
            if ($original -or [string]$vm.Id -ne $Source.VMId -or $vm.Name -ne $Source.VMName -or
                $vm.State -ne 'Off' -or $vm.Generation -ne 2 -or $drives.Count -ne 0 -or
                $vm.AutomaticStartAction -ne 'Nothing') {
                throw '元の Edge Box の登録が異なるか停止を確認できません。'
            }
            $original=$vm
        } elseif (-not $TestId -or [string]$vm.Id -ne $TestId) {
            if ($NewHost -and $vm.Name -like 'EdgeBox-Isolated-*') {
                throw '別の隔離試験用の EdgeBox が残っています。登録と起動状態を確認してください。'
            }
            if ($address) {
                foreach ($nic in @(Get-VMNetworkAdapter -VM $vm -ErrorAction Stop)) {
                    if (([string]$nic.MacAddress -replace '[-:.\s]','') -eq $address) {
                        throw '保存済みのネットワークアダプターと同じ MAC アドレスが別のシステムに登録されています。'
                    }
                }
            }
            foreach ($drive in $drives) {
                if ($null -ne $drive.DiskNumber) { $owned += $drive.DiskNumber }
            }
        }
    }
    if ($Prepared -and !$original) { throw '構築済みの EdgeBox を確認できません。' }
    if (!$NewHost -and !$original) { throw '交換準備を済ませた元の EdgeBox が見つかりません。' }
    # A newly installed host may have no tasks directly in the root folder.
    $active=@(Get-ScheduledTask -ErrorAction Stop | Where-Object {
        ($_.TaskName -in 'CpuPartition-Boot','CpuPartition-Pin','EdgeBox-Display-Kiosk','EdgeBox-PhysicalBackup' -or
            ($Prepared -and $_.TaskName -eq 'EdgeBox-Setup-Resume')) -and $_.State -ne 'Disabled'
    })
    if ($Prepared -and $active.Count) {
        throw "起動・バックアップのタスクが有効です。実行中は完了を待ち、タスク スケジューラで無効化してください。対象 $($active.TaskName -join ', ')"
    }
    if ($active.Count) { throw 'Edge Box の自動起動保留を確認できません。' }
    $owned
}

function Get-SpareInventory {
    param($Source, [switch]$Restored, [switch]$BeforeRefresh, [string]$TestId='', [switch]$NewHost, $Prepared, $ExpectedSpare)
    $ErrorActionPreference='Stop'
    $originalId=([string]$Source.UniqueId).Trim()
    $originalSerial=([string]$Source.SerialNumber).Trim()
    if (-not $originalId -or -not $originalSerial -or [guid]$Source.VMId -eq [guid]::Empty -or
        [guid]$Source.DiskGuid -eq [guid]::Empty -or [string]::IsNullOrWhiteSpace($Source.VMName) -or
        [uint64]$Source.Size -eq 0 -or $Source.LogicalSectorSize -notin 512,4096 -or $Source.Generation -ne 2) {
        throw 'バックアップ元の物理ディスク、GPT、EdgeBox の識別情報が不足しています。'
    }
    $all=@(Get-Disk -ErrorAction Stop)
    $physical=@(Get-PhysicalDisk -ErrorAction Stop)
    if (-not $all.Count -or -not $physical.Count) { throw '物理ディスクの一覧を取得できません。' }
    foreach ($item in $all + $physical) {
        if (([string]$item.UniqueId).Trim() -eq $originalId -or ([string]$item.SerialNumber).Trim() -eq $originalSerial) {
            throw '元の SSD が接続されています。Windows を正常終了してから取り外してください。'
        }
    }
    $copies=@($all | Where-Object { $_.Guid -and [guid]$_.Guid -eq [guid]$Source.DiskGuid })
    if ($copies.Count -gt [int][bool]$Restored) { throw 'バックアップと同じ GPT 識別子のディスクが接続されています。' }
    if ($env:SystemDrive -notmatch '^[A-Za-z]:$') { throw 'Windows の起動ドライブを確認できません。' }
    $os=@(Get-Partition -DriveLetter $env:SystemDrive[0] -ErrorAction Stop)
    if ($os.Count -ne 1 -or $null -eq $os[0].DiskNumber) { throw 'Windows のディスクを特定できません。' }
    $parts=@(Get-Partition -ErrorAction Stop)
    if (-not @($parts | Where-Object DiskNumber -eq $os[0].DiskNumber).Count) { throw 'パーティション一覧を確認できません。' }

    $owned=@(Get-SpareOwners -Source $Source -NewHost:$NewHost -TestId $TestId -Prepared $Prepared)
    $matchesFound=@()
    foreach ($disk in $all) {
        $id=([string]$disk.UniqueId).Trim()
        $serial=([string]$disk.SerialNumber).Trim()
        if (-not $id -or -not $serial -or $null -eq $disk.Number -or $disk.Number -eq $os[0].DiskNumber -or
            $disk.IsBoot -ne $false -or $disk.IsSystem -ne $false -or $disk.IsOffline -isnot [bool] -or
            $disk.IsReadOnly -ne $false -or $disk.IsClustered -ne $false -or $disk.Number -in $owned -or
            $disk.BusType -notin 'NVMe','SATA','ATA','SAS' -or
            $disk.LogicalSectorSize -ne $Source.LogicalSectorSize) { continue }
        # Only the disk bound during step 04 may use a different geometry.
        # The layout and filesystem must still fit before any VM changes.
        $registered=$Prepared -and $NewHost -and $disk.Number -eq $Prepared.DiskNumber -and $id -ceq $Prepared.UniqueId
        if ($disk.Size -ne $Source.Size) {
            if (!$registered -or [int64]$disk.Size -le 0 -or
                [int64]$disk.Size % $Source.LogicalSectorSize -ne 0) { continue }
        }
        if (@($all | Where-Object { $_.Number -eq $disk.Number -or ([string]$_.UniqueId).Trim() -eq $id -or
            ([string]$_.SerialNumber).Trim() -eq $serial }).Count -ne 1) { continue }
        $ssd=@($physical | Where-Object { ([string]$_.SerialNumber).Trim() -eq $serial })
        if ($ssd.Count -ne 1 -or $ssd[0].MediaType -ne 'SSD' -or $ssd[0].BusType -ne $disk.BusType) { continue }
        $attached=@($parts | Where-Object DiskNumber -eq $disk.Number)
        if ($Restored -and -not $disk.IsOffline) { continue }
        $mbrSignature=$null
        if ($Restored -and (!$BeforeRefresh -or $disk.PartitionStyle -eq 'GPT')) {
            if ($disk.PartitionStyle -ne 'GPT' -or [guid]$disk.Guid -ne [guid]$Source.DiskGuid -or
                $disk.NumberOfPartitions -lt 1 -or $attached.Count -ne $disk.NumberOfPartitions) { continue }
            foreach ($part in $attached) {
                if ($part.DriveLetter -and [int][char]$part.DriveLetter -ne 0) { throw '復元先にドライブ文字があります。' }
                foreach ($mount in @($part.AccessPaths)) {
                    if ($mount -and $mount -notmatch '^\\\\\?\\Volume\{[^}]+\}\\$') { throw '復元先がマウントされています。' }
                }
            }
        } else {
            if ($disk.NumberOfPartitions -ne 0 -or $attached.Count) { continue }
            if ($disk.PartitionStyle -eq 'MBR' -and $registered -and $disk.IsOffline -and
                $disk.Signature -is [uint32] -and $disk.Signature -gt 0 -and $disk.Signature -lt [uint32]::MaxValue) {
                $mbrSignature=$disk.Signature
            } elseif ($disk.PartitionStyle -ne 'RAW') { continue }
            # Before Update-Disk Windows can still report the original layout.
            # Never accept a transition between RAW and MBR or another signature.
            if (($ExpectedSpare -or $Restored) -and [string]$ExpectedSpare.MbrSignature -cne [string]$mbrSignature) { continue }
        }
        $why=@()
        if (-not $disk.IsOffline) { $why+='予備 SSD をオフライン化' }
        $candidate=[pscustomobject]@{
            Number=$disk.Number; FriendlyName=$disk.FriendlyName; SerialNumber=$serial; UniqueId=$id
            Size=$disk.Size; LogicalSectorSize=$disk.LogicalSectorSize; IsOffline=$disk.IsOffline
            Ready=($why.Count -eq 0); Reason=($why -join '、')
        }
        if ($mbrSignature) { $candidate | Add-Member -NotePropertyName MbrSignature -NotePropertyValue $mbrSignature }
        $matchesFound+=[pscustomobject]@{Candidate=$candidate}
    }
    if ($matchesFound.Count -gt 1) { throw '予備 SSD の候補が複数あります。対象の 1 台だけを接続してください。' }
    $matchesFound
}

function Get-PreparedSpare {
    param([Parameter(Mandatory)]$Source,[Parameter(Mandatory)]$Prepared,[switch]$Restored,[switch]$BeforeRefresh,$ExpectedSpare)
    if ($Prepared.State -ne 'Off' -and !($Restored -and $Prepared.DriveId -and $Prepared.State -eq 'Running')) {
        throw '構築済みの EdgeBox の状態を確認できません。'
    }
    $entry=Get-SpareInventory -Source $Source -NewHost -Prepared $Prepared -Restored:$Restored -BeforeRefresh:$BeforeRefresh -ExpectedSpare $ExpectedSpare
    if (!$entry -or !$entry.Candidate.Ready -or $entry.Candidate.Number -ne $Prepared.DiskNumber -or
        $entry.Candidate.UniqueId -cne $Prepared.UniqueId) {
        throw '構築時と同じ専用 SSD を確認できません。書き込み前は元と同じ論理セクターサイズの内蔵 SSD（未初期化 RAW またはパーティションのない空の MBR）をオフラインで使用してください。'
    }
    $entry.Candidate
}

function Get-SpareCandidate {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Source,[ValidateRange(0,2147483647)][int]$DiskNumber,[switch]$NewHost)
    $ErrorActionPreference='Stop'
    $entry=Get-SpareInventory $Source -NewHost:$NewHost
    if (-not $entry) { throw '同一バイト数・同一論理セクターサイズ・未初期化の内蔵 SSD を一意に確認できません。' }
    if ($PSBoundParameters.ContainsKey('DiskNumber')) {
        if ($entry.Candidate.Number -ne $DiskNumber) { throw '予備 SSD の番号が一致しません。' }
        if (-not $entry.Candidate.Ready) { throw "書き込み前の準備が必要です。$($entry.Candidate.Reason)" }
    }
    $entry.Candidate
}

function Get-CheckedSpare {
    param($Identity,[switch]$Restored,[switch]$BeforeRefresh,[string]$TestId='')
    $entry=Get-SpareInventory -Source $Identity.Source -Restored:$Restored -BeforeRefresh:$BeforeRefresh -TestId $TestId -NewHost:([bool]$Identity.NewHost)
    if (-not $entry -or $entry.Candidate.Number -ne $Identity.DiskNumber -or
        $entry.Candidate.SerialNumber -cne $Identity.SerialNumber -or $entry.Candidate.UniqueId -cne $Identity.UniqueId) {
        throw '予備 SSD の接続、番号、シリアル、ID、容量またはパーティション構成を再確認できません。'
    }
    if ($Restored -and -not $entry.Candidate.Ready) { throw '元の EdgeBox が復元先を使用する可能性があります。' }
    $entry
}

function Prepare-SpareCandidate {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Source,[Parameter(Mandatory)][ValidateRange(0,2147483647)][int]$DiskNumber,
          [Parameter(Mandatory)][string]$SerialNumber,[Parameter(Mandatory)][string]$UniqueId,[switch]$NewHost)
    $ErrorActionPreference='Stop'
    # 呼び出し側の明示確認後だけ実行。ディスクの初期化やデータ削除は行わない。
    $entry=Get-CheckedSpare $PSBoundParameters
    if (-not $entry.Candidate.Ready) { Write-Warning $entry.Candidate.Reason }
    if (-not $entry.Candidate.IsOffline) {
        Set-Disk -UniqueId $UniqueId -IsOffline $true -ErrorAction Stop
    }
    $ready=(Get-CheckedSpare $PSBoundParameters).Candidate
    if (-not $ready.Ready) { throw '予備 SSD の独占使用の準備を確認できません。' }
    $ready
}

function Assert-TestVM($Id,$Name,$State,$Address) {
    $vms=@(Get-VM -Id $Id -ErrorAction Stop)
    if ($vms.Count -ne 1 -or [string]$vms[0].Id -ne $Id -or $vms[0].Name -ne $Name -or
        $vms[0].State -ne $State -or $vms[0].Generation -ne 2 -or $vms[0].AutomaticStartAction -ne 'Nothing' -or
        $vms[0].AutomaticStopAction -ne 'ShutDown' -or $vms[0].CheckpointType -ne 'Disabled' -or
        (Get-VMFirmware -VM $vms[0] -ErrorAction Stop).SecureBoot -ne 'Off') {
        throw "試験用の EdgeBox の識別情報、隔離設定または状態 ($State) を確認できません。"
    }
    $cards=@(Get-VMNetworkAdapter -VM $vms[0] -ErrorAction Stop)
    if (!$Address) {
        if ($cards.Count) { throw '試験用の EdgeBox に予期しないネットワークアダプターがあります。' }
    } elseif ($cards.Count -ne 1 -or $cards[0].MacAddress -ne $Address -or
        $cards[0].DynamicMacAddressEnabled -ne $false -or $cards[0].Connected -ne $false -or
        $cards[0].SwitchName -or ($cards[0].SwitchId -and [guid]$cards[0].SwitchId -ne [guid]::Empty) -or
        [string]$cards[0].MacAddressSpoofing -ne 'Off') {
        throw '試験用の EdgeBox のネットワークアダプターの固定 MAC、未接続状態、MAC スプーフィング無効を確認できません。'
    }
    $vms[0]
}

function Test-EdgeBoxPhysicalAttachment($Drive,$Number) {
    # The physical disk number is required even if Hyper-V returns a display label in Path.
    if ([string]$Number -cnotmatch '\A(?:0|[1-9][0-9]{0,9})\z' -or
        $null -eq $Drive.DiskNumber -or [string]$Drive.DiskNumber -cne [string]$Number) { return $false }
    if ($null -eq $Drive.Path) { return $true }
    if ($Drive.Path -isnot [string]) { return $false }
    if ($Drive.Path.Length -eq 0) { return $true }
    # Accept only complete physical labels. Paths, partial matches and other disks fail closed.
    $ja='\Aディスク {0} [0-9]+(?:\.[0-9]+)? [MGT]B バス [0-9]+ LUN [0-9]+ ターゲット [0-9]+\z'
    $en='\ADisk {0} [0-9]+(?:\.[0-9]+)? [MGT]B Bus [0-9]+ LUN [0-9]+ Target [0-9]+\z'
    return ($Drive.Path -cmatch ($ja -f $Number) -or $Drive.Path -cmatch ($en -f $Number))
}

function Get-TestDrive($VM,$Number) {
    $drives=@(Get-VMHardDiskDrive -VM $VM -ErrorAction Stop)
    if ($drives.Count -ne 1 -or !(Test-EdgeBoxPhysicalAttachment $drives[0] $Number)) {
        throw '試験用の EdgeBox の接続先が予備 SSD 1 台だけであることを確認できません。'
    }
    $drives[0]
}

function Start-SpareBootTest {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Source,[Parameter(Mandatory)][ValidateRange(0,2147483647)][int]$DiskNumber,
          [Parameter(Mandatory)][string]$SerialNumber,[Parameter(Mandatory)][string]$UniqueId,[switch]$NewHost)
    $ErrorActionPreference='Stop'
    if ($Source.MemoryStartup -lt 512MB -or $Source.ProcessorCount -lt 1) { throw '元の EdgeBox のメモリまたは CPU 数が不明です。' }
    $address=Get-IsolatedAdapterAddress $Source
    # 書き戻し後の Windows のパーティション情報を更新。オンライン化はしない。
    $null=Get-CheckedSpare $PSBoundParameters -Restored -BeforeRefresh
    Update-Disk -UniqueId $UniqueId -ErrorAction Stop
    $null=Get-CheckedSpare $PSBoundParameters -Restored
    $name='EdgeBox-Isolated-'+[guid]::NewGuid().ToString('N')
    Write-Warning "起動で予備 SSD の内容が変わります。試験用の EdgeBox $name にはネットワークを接続しません。"
    try {
        $vm=New-VM -Name $name -Generation 2 -NoVHD -MemoryStartupBytes $Source.MemoryStartup -ErrorAction Stop
        $id=[string]$vm.Id
        if (-not $id -or $id -eq $Source.VMId -or $vm.Name -ne $name -or $vm.State -ne 'Off') { throw '新しい EdgeBox の登録情報が不正です。' }
        Set-VM -VM $vm -ProcessorCount $Source.ProcessorCount -AutomaticStartAction Nothing -AutomaticStopAction ShutDown `
            -CheckpointType Disabled -AutomaticCheckpointsEnabled $false -ErrorAction Stop
        foreach ($nic in @(Get-VMNetworkAdapter -VM $vm -ErrorAction Stop)) {
            Remove-VMNetworkAdapter -VMNetworkAdapter $nic -ErrorAction Stop
        }
        if (@(Get-VMNetworkAdapter -VM $vm -ErrorAction Stop).Count) { throw '既定のネットワークアダプターが残っています。' }
        if ($address) {
            $null=Get-CheckedSpare $PSBoundParameters -Restored -TestId $id
            Add-VMNetworkAdapter -VM $vm -Name 'EdgeBox-Isolated' -StaticMacAddress $address -ErrorAction Stop
            $cards=@(Get-VMNetworkAdapter -VM $vm -ErrorAction Stop)
            if ($cards.Count -ne 1 -or $cards[0].SwitchName -or $cards[0].Connected -ne $false) {
                throw '引き継いだネットワークアダプターの未接続状態を確認できません。'
            }
            Set-VMNetworkAdapter -VMNetworkAdapter $cards[0] -MacAddressSpoofing Off -ErrorAction Stop
        }
        Set-VMFirmware -VM $vm -EnableSecureBoot Off -ErrorAction Stop
        $vm=Assert-TestVM $id $name Off $address
        if (@(Get-VMHardDiskDrive -VM $vm -ErrorAction Stop).Count) { throw '試験用の EdgeBox に既存の接続があります。' }
        $null=Get-CheckedSpare $PSBoundParameters -Restored -TestId $id
        Add-VMHardDiskDrive -VM $vm -DiskNumber $DiskNumber -ErrorAction Stop
        $drive=Get-TestDrive $vm $DiskNumber
        Set-VMFirmware -VM $vm -FirstBootDevice $drive -ErrorAction Stop
        $null=Get-CheckedSpare $PSBoundParameters -Restored -TestId $id
        $vm=Assert-TestVM $id $name Off $address
        $null=Get-TestDrive $vm $DiskNumber
        Start-VM -VM $vm -ErrorAction Stop | Out-Null
        $vm=Assert-TestVM $id $name Running $address
        $null=Get-TestDrive $vm $DiskNumber
        if ($DiskNumber -in @(Get-SpareOwners -Source $Source -NewHost:$NewHost -TestId $id)) {
            throw '起動したディスクが別のシステムにも登録されています。'
        }
        [pscustomobject]@{VMName=$name;VMId=$id;State='Running';NetworkAdapters=[int][bool]$address;DiskNumber=$DiskNumber}
    } catch {
        throw "試験用の EdgeBox $name の作業を中止しました。登録と状態を確認してください。強制終了・削除は行いません。$($_.Exception.Message)"
    }
}

Export-ModuleMember -Function Get-SpareCandidate,Prepare-SpareCandidate,Start-SpareBootTest,Test-EdgeBoxPhysicalAttachment,Get-PreparedSpare,Get-IsolatedAdapterAddress
