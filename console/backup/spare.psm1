#requires -Version 5.1
# Disk writes and readback verification belong to the caller. No automatic
# selection, format, online operation, VM removal or guest shutdown here.

function Get-SpareInventory {
    param($Source, [switch]$Restored, [switch]$BeforeRefresh, [string]$TestId='')
    $ErrorActionPreference='Stop'
    $originalId=([string]$Source.UniqueId).Trim()
    $originalSerial=([string]$Source.SerialNumber).Trim()
    if (-not $originalId -or -not $originalSerial -or [guid]$Source.VMId -eq [guid]::Empty -or
        [guid]$Source.DiskGuid -eq [guid]::Empty -or [string]::IsNullOrWhiteSpace($Source.VMName) -or
        [uint64]$Source.Size -eq 0 -or $Source.LogicalSectorSize -notin 512,4096 -or $Source.Generation -ne 2) {
        throw 'バックアップ元の物理ディスク、GPT、VM の識別情報が不足しています。'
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

    $original=$null
    $owned=@()
    $vms=@(Get-VM -ErrorAction Stop)
    foreach ($vm in $vms) {
        $drives=@(Get-VMHardDiskDrive -VM $vm -ErrorAction Stop)
        if ([string]$vm.Id -eq $Source.VMId -or $vm.Name -eq $Source.VMName) {
            if ($original -or [string]$vm.Id -ne $Source.VMId -or $vm.Name -ne $Source.VMName -or
                $vm.State -ne 'Off' -or $vm.Generation -ne 2 -or $drives.Count -ne 0 -or
                $vm.AutomaticStartAction -ne 'Nothing') {
                throw '元の Edge Box の登録が異なるか停止を確認できません。'
            }
            $original=$vm
        } elseif (-not $TestId -or [string]$vm.Id -ne $TestId) {
            foreach ($drive in $drives) {
                if ($null -ne $drive.DiskNumber) { $owned += $drive.DiskNumber }
            }
        }
    }
    if (!$original) { throw '交換準備を済ませた元の VM が見つかりません。' }
    $active=@(Get-ScheduledTask -TaskPath '\' -ErrorAction Stop | Where-Object {
        $_.TaskName -in 'CpuPartition-Boot','CpuPartition-Pin','EdgeBox-Display-Kiosk','EdgeBox-PhysicalBackup' -and $_.State -ne 'Disabled'
    })
    if ($active.Count) { throw '元の Edge Box の自動起動保留を確認できません。' }
    $matchesFound=@()
    foreach ($disk in $all) {
        $id=([string]$disk.UniqueId).Trim()
        $serial=([string]$disk.SerialNumber).Trim()
        if (-not $id -or -not $serial -or $null -eq $disk.Number -or $disk.Number -eq $os[0].DiskNumber -or
            $disk.IsBoot -ne $false -or $disk.IsSystem -ne $false -or $disk.IsOffline -isnot [bool] -or
            $disk.IsReadOnly -ne $false -or $disk.IsClustered -ne $false -or $disk.Number -in $owned -or
            $disk.BusType -notin 'NVMe','SATA','ATA','SAS' -or $disk.Size -ne $Source.Size -or
            $disk.LogicalSectorSize -ne $Source.LogicalSectorSize) { continue }
        if (@($all | Where-Object { $_.Number -eq $disk.Number -or ([string]$_.UniqueId).Trim() -eq $id -or
            ([string]$_.SerialNumber).Trim() -eq $serial }).Count -ne 1) { continue }
        $ssd=@($physical | Where-Object { ([string]$_.SerialNumber).Trim() -eq $serial })
        if ($ssd.Count -ne 1 -or $ssd[0].MediaType -ne 'SSD' -or $ssd[0].BusType -ne $disk.BusType) { continue }
        $attached=@($parts | Where-Object DiskNumber -eq $disk.Number)
        if ($Restored -and -not $disk.IsOffline) { continue }
        if ($Restored -and -not ($BeforeRefresh -and $disk.PartitionStyle -eq 'RAW')) {
            if ($disk.PartitionStyle -ne 'GPT' -or [guid]$disk.Guid -ne [guid]$Source.DiskGuid -or
                $disk.NumberOfPartitions -lt 1 -or $attached.Count -ne $disk.NumberOfPartitions) { continue }
            foreach ($part in $attached) {
                if ($part.DriveLetter -and [int][char]$part.DriveLetter -ne 0) { throw '復元先にドライブ文字があります。' }
                foreach ($mount in @($part.AccessPaths)) {
                    if ($mount -and $mount -notmatch '^\\\\\?\\Volume\{[^}]+\}\\$') { throw '復元先がマウントされています。' }
                }
            }
        } elseif ($disk.PartitionStyle -ne 'RAW' -or $disk.NumberOfPartitions -ne 0 -or $attached.Count) { continue }
        $why=@()
        if (-not $disk.IsOffline) { $why+='予備 SSD をオフライン化' }
        $candidate=[pscustomobject]@{
            Number=$disk.Number; FriendlyName=$disk.FriendlyName; SerialNumber=$serial; UniqueId=$id
            Size=$disk.Size; LogicalSectorSize=$disk.LogicalSectorSize; IsOffline=$disk.IsOffline
            Ready=($why.Count -eq 0); Reason=($why -join '、')
        }
        $matchesFound+=[pscustomobject]@{Candidate=$candidate}
    }
    if ($matchesFound.Count -gt 1) { throw '予備 SSD の候補が複数あります。対象の 1 台だけを接続してください。' }
    $matchesFound
}

function Get-SpareCandidate {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Source,[ValidateRange(0,2147483647)][int]$DiskNumber)
    $ErrorActionPreference='Stop'
    $entry=Get-SpareInventory $Source
    if (-not $entry) { throw '同一バイト数・同一論理セクターサイズ・未初期化の内蔵 SSD を一意に確認できません。' }
    if ($PSBoundParameters.ContainsKey('DiskNumber')) {
        if ($entry.Candidate.Number -ne $DiskNumber) { throw '予備 SSD の番号が一致しません。' }
        if (-not $entry.Candidate.Ready) { throw "書き込み前の準備が必要です。$($entry.Candidate.Reason)" }
    }
    $entry.Candidate
}

function Get-CheckedSpare {
    param($Identity,[switch]$Restored,[switch]$BeforeRefresh,[string]$TestId='')
    $entry=Get-SpareInventory -Source $Identity.Source -Restored:$Restored -BeforeRefresh:$BeforeRefresh -TestId $TestId
    if (-not $entry -or $entry.Candidate.Number -ne $Identity.DiskNumber -or
        $entry.Candidate.SerialNumber -cne $Identity.SerialNumber -or $entry.Candidate.UniqueId -cne $Identity.UniqueId) {
        throw '予備 SSD の接続、番号、シリアル、ID、容量またはパーティション構成を再確認できません。'
    }
    if ($Restored -and -not $entry.Candidate.Ready) { throw '元 VM が復元先を使用する可能性があります。' }
    $entry
}

function Prepare-SpareCandidate {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Source,[Parameter(Mandatory)][ValidateRange(0,2147483647)][int]$DiskNumber,
          [Parameter(Mandatory)][string]$SerialNumber,[Parameter(Mandatory)][string]$UniqueId)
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

function Assert-TestVM($Id,$Name,$State) {
    $vms=@(Get-VM -Id $Id -ErrorAction Stop)
    if ($vms.Count -ne 1 -or [string]$vms[0].Id -ne $Id -or $vms[0].Name -ne $Name -or
        $vms[0].State -ne $State -or $vms[0].Generation -ne 2 -or $vms[0].AutomaticStartAction -ne 'Nothing' -or
        $vms[0].AutomaticStopAction -ne 'ShutDown' -or $vms[0].CheckpointType -ne 'Disabled' -or
        @(Get-VMNetworkAdapter -VM $vms[0] -ErrorAction Stop).Count -or
        (Get-VMFirmware -VM $vms[0] -ErrorAction Stop).SecureBoot -ne 'Off') {
        throw "試験 VM の識別情報、隔離設定または状態 ($State) を確認できません。"
    }
    $vms[0]
}

function Get-TestDrive($VM,$Number) {
    $drives=@(Get-VMHardDiskDrive -VM $VM -ErrorAction Stop)
    if ($drives.Count -ne 1 -or $drives[0].Path -or $null -eq $drives[0].DiskNumber -or $drives[0].DiskNumber -ne $Number) {
        throw '試験 VM の接続先が予備 SSD 1 台だけであることを確認できません。'
    }
    $drives[0]
}

function Start-SpareBootTest {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Source,[Parameter(Mandatory)][ValidateRange(0,2147483647)][int]$DiskNumber,
          [Parameter(Mandatory)][string]$SerialNumber,[Parameter(Mandatory)][string]$UniqueId)
    $ErrorActionPreference='Stop'
    if ($Source.MemoryStartup -lt 512MB -or $Source.ProcessorCount -lt 1) { throw '元 VM のメモリまたは CPU 数が不明です。' }
    # 書き戻し後の Windows のパーティション情報を更新。オンライン化はしない。
    $null=Get-CheckedSpare $PSBoundParameters -Restored -BeforeRefresh
    Update-Disk -UniqueId $UniqueId -ErrorAction Stop
    $null=Get-CheckedSpare $PSBoundParameters -Restored
    $name='EdgeBox-Isolated-'+[guid]::NewGuid().ToString('N')
    Write-Warning "起動で予備 SSD の内容が変わります。試験 VM $name にはネットワークを接続しません。"
    try {
        $vm=New-VM -Name $name -Generation 2 -NoVHD -MemoryStartupBytes $Source.MemoryStartup -ErrorAction Stop
        $id=[string]$vm.Id
        if (-not $id -or $id -eq $Source.VMId -or $vm.Name -ne $name -or $vm.State -ne 'Off') { throw '新規 VM の登録情報が不正です。' }
        Set-VM -VM $vm -ProcessorCount $Source.ProcessorCount -AutomaticStartAction Nothing -AutomaticStopAction ShutDown `
            -CheckpointType Disabled -AutomaticCheckpointsEnabled $false -ErrorAction Stop
        foreach ($nic in @(Get-VMNetworkAdapter -VM $vm -ErrorAction Stop)) {
            Remove-VMNetworkAdapter -VMNetworkAdapter $nic -ErrorAction Stop
        }
        Set-VMFirmware -VM $vm -EnableSecureBoot Off -ErrorAction Stop
        $vm=Assert-TestVM $id $name Off
        if (@(Get-VMHardDiskDrive -VM $vm -ErrorAction Stop).Count) { throw '試験 VM に既存の接続があります。' }
        $null=Get-CheckedSpare $PSBoundParameters -Restored
        Add-VMHardDiskDrive -VM $vm -DiskNumber $DiskNumber -ErrorAction Stop
        $drive=Get-TestDrive $vm $DiskNumber
        Set-VMFirmware -VM $vm -FirstBootDevice $drive -ErrorAction Stop
        $null=Get-CheckedSpare $PSBoundParameters -Restored -TestId $id
        $vm=Assert-TestVM $id $name Off
        $null=Get-TestDrive $vm $DiskNumber
        Start-VM -VM $vm -ErrorAction Stop | Out-Null
        $vm=Assert-TestVM $id $name Running
        $null=Get-TestDrive $vm $DiskNumber
        [pscustomobject]@{VMName=$name;VMId=$id;State='Running';NetworkAdapters=0;DiskNumber=$DiskNumber}
    } catch {
        throw "試験 VM $name の作業を中止しました。登録と状態を確認してください。強制終了・削除は行いません。$($_.Exception.Message)"
    }
}

Export-ModuleMember -Function Get-SpareCandidate,Prepare-SpareCandidate,Start-SpareBootTest
