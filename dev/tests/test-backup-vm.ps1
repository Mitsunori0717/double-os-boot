#requires -Version 5.1
# No VM, CPU, disk or shutdown command may run against the actual machine.
$ErrorActionPreference = 'Stop'
$module = Import-Module (Join-Path $PSScriptRoot '..\..\console\backup\vm-guard.psm1') -Force -PassThru
try {
    & $module {
        $PSModuleAutoLoadingPreference = 'None'
        $root = 'C:\BackupFixture'
        $script:backupLockName = 'Local\EdgeBoxBackupTest-' + [guid]::NewGuid().ToString('N')
        $script:checks = 0
        function Check($value,$label) {
            if (-not $value) { throw "Backup VM test failed: $label" }
            $script:checks++
        }
        function Reject([scriptblock]$action, $pattern) {
            $reason = ''
            try { & $action | Out-Null } catch { $reason = $_.Exception.Message }
            Check ($reason -match $pattern) "expected '$pattern', got '$reason'"
        }
        function Reset-Fixture {
            $script:registry = @{
                "$root\windows-host\field-disk.identity.json" = '{"SchemaVersion":1,"UniqueId":"disk-A","SerialNumber":"serial","Size":8192}'
                "$root\windows-cpu-partition\cpu-partition.json" = '{"VMName":"EdgeBox","VMId":"idA","Mode":"full","GuestLps":[2,3]}'
            }
            $script:guest = [pscustomobject]@{ Id='idA'; Name='EdgeBox'; State='Running'; Generation=2; Heartbeat='OkApplicationsUnknown' }
            $script:other = [pscustomobject]@{ Id='idB'; Name='Other'; State='Off' }
            $script:disks = @([pscustomobject]@{
                Number=0; UniqueId='disk-A'; Size=8192; SerialNumber=' serial  '
                IsOffline=$true; PartitionStyle='GPT'; LogicalSectorSize=512; Guid='gpt-A'
            })
            $script:drives = @{
                idA = @([pscustomobject]@{DiskNumber=0;ControllerType='SCSI'})
                idB = @([pscustomobject]@{DiskNumber=$null})
            }
            $script:events = @()
            $script:mode = ''
        }
        function Import-Module($Name, $Scope) {
            Check ($Name -match 'windows-host\\cpu-boot.psm1$' -and $Scope -eq 'Local') 'only import CPU startup'
        }
        function Test-Path($LiteralPath, $PathType) {
            $script:registry.ContainsKey($LiteralPath) -or $LiteralPath -match 'cpu-partition.ps1$|cpu-tool.psm1$|CpuGroups.exe$'
        }
        function Get-Content($LiteralPath, [switch]$Raw, $Encoding) { $script:registry[$LiteralPath] }
        function Get-VM($Id) {
            if ($script:mode -eq 'denied') { throw 'permission denied' }
            if ($Id) { $script:guest } else { $script:guest; $script:other }
        }
        function Get-VMHardDiskDrive($VM) { $script:drives[$VM.Id] }
        function Get-VMNetworkAdapter($VM) { [pscustomobject]@{ Name='adapter'; SwitchName='line' } }
        function Get-Disk { $script:disks }
        function Get-EdgeBoxHostDisk($DiskNumber,$ExpectedSize,$ExpectedUniqueId,$ExpectedSerialNumber) {
            Check ($DiskNumber -eq 0 -and $ExpectedSize -eq 8192 -and
                $ExpectedUniqueId -eq 'disk-A' -and $ExpectedSerialNumber -eq 'serial') 'disk safety inputs'
            if ($script:mode -eq 'host') { throw 'Windows boot disk' }
            $script:disks[0]
        }
        function Assert-EdgeBoxCpuTool($Path) { if ($script:mode -eq 'tool') { throw 'CPU tool invalid' } }
        function Enter-EdgeBoxCpuPlanLock {
            $script:mutex = [Threading.Mutex]::new($true)
            $script:handle = $script:mutex.SafeWaitHandle
            return $script:mutex
        }
        function Wait-EdgeBoxShutdown($VMName,$ExpectedVmId,$TimeoutSec,$RequestIssued) {
            Check ($VMName -eq 'EdgeBox' -and $ExpectedVmId -eq 'idA' -and $TimeoutSec -eq 180) 'guarded shutdown'
            Check (-not $script:handle.IsClosed) 'CPU lock before shutdown'
            $script:events += 'shutdown'
            if ($script:mode -eq 'already') { $script:guest.State='Off'; return }
            $RequestIssued.Value=$true
            if ($script:mode -eq 'timeout') { $script:guest.State='Stopping'; throw 'timeout' }
            if ($script:mode -eq 'still-running') { return }
            $script:guest.State = 'Off'
            if ($script:mode -eq 'late-off') { throw 'late-off' }
        }
        function Invoke-EdgeBoxCpuPreparation($VMName) {
            Check ($script:guest.State -eq 'Off' -and $VMName -eq $script:guest.Name) 'prepare only after shutdown'
            Check $script:handle.IsClosed 'CPU lock released before subprocess'
            $script:events += 'prepare'
            if ($script:mode -eq 'replace') { $script:disks[0].UniqueId='replacement' }
            return ($script:mode -ne 'cpu')
        }
        function Start-VM($VM) {
            Check ($VM.Id -eq 'idA' -and $VM.State -eq 'Off') 'start same stopped VM only'
            $script:events += 'start'
            if ($script:mode -ne 'start-failed') { $script:guest.State='Running' }
            if ($script:mode -eq 'heartbeat') { $script:guest.Heartbeat='NoContact' }
        }
        function Start-Sleep { }
        function Stop-VM { throw 'must use Wait-EdgeBoxShutdown' }
        function Set-Disk { throw 'must never change disk' }

        Reset-Fixture
        $target = Get-BackupTarget $root
        Check ($target.HostDir -eq "$root\windows-host" -and $target.VMId -eq 'idA' -and $target.DiskNumber -eq 0) 'legacy CPU plan'
        Check ($target.Networks.Count -eq 1 -and $target.Controller.Type -eq 'SCSI') 'VM inventory'
        Check (-not $script:events.Count) 'discovery is read-only'
        $script:registry["$root\console\backup\field-disk.identity.json"] = $script:registry["$root\windows-host\field-disk.identity.json"]
        $script:registry["$root\console\windows-cpu-partition\cpu-partition.json"] = $script:registry["$root\windows-cpu-partition\cpu-partition.json"]
        Check ((Get-BackupTarget $root).HostDir -eq "$root\console\windows-host") 'identical migrated settings'
        $script:registry["$root\windows-cpu-partition\cpu-partition.json"] = '{"VMName":"EdgeBox","VMId":"idA","Mode":"runtime"}'
        Reject { Get-BackupTarget $root } '新旧'
        $script:registry.Remove("$root\windows-cpu-partition\cpu-partition.json")
        $script:registry["$root\windows-host\field-disk.identity.json"] = '{"SchemaVersion":1,"UniqueId":"disk-B","SerialNumber":"serial","Size":8192}'
        Reject { Get-BackupTarget $root } '複数'
        $script:registry.Remove("$root\windows-host\field-disk.identity.json")
        Check ((Get-BackupTarget $root).DiskNumber -eq 0) 'backup identity survives setup cleanup'
        $script:registry.Clear()
        Reject { Get-BackupTarget $root } 'identity.json'
        Reset-Fixture; $script:mode='denied'; Reject {Get-BackupTarget $root} 'permission denied'
        Reset-Fixture; $script:mode='host'; Reject {Get-BackupTarget $root} 'Windows boot'
        Reset-Fixture; $script:guest.Id='changed'; Reject {Get-BackupTarget $root} '一意'
        Reset-Fixture; $script:disks[0].IsOffline=$false; Reject {Get-BackupTarget $root} 'オフライン'
        Reset-Fixture; $script:disks[0].SerialNumber='other'; Reject {Get-BackupTarget $root} '登録と一致'
        Reset-Fixture; $script:disks+=$script:disks[0]; Reject {Get-BackupTarget $root} '登録と一致'
        Reset-Fixture; $script:drives.idB=$script:drives.idA; Reject {Get-BackupTarget $root} '重複接続'
        Reset-Fixture; $script:drives.idA+=$script:drives.idB; Reject {Get-BackupTarget $root} '別のディスク'
        Reset-Fixture; $script:guest.Name='Edge*'; Reject {Get-BackupTarget $root} '一意'
        Reset-Fixture; $script:guest.Name='Different'; Reject {Get-BackupTarget $root} 'CPU 計画'

        $read = {
            param($stopped)
            Check ($stopped.State -eq 'Off' -and $script:guest.State -eq 'Off' -and -not $script:handle.IsClosed) 'exclusive stopped operation'
            $script:events += 'read'
            if ($script:mode -eq 'io') { throw 'read error' }
            if ($script:mode -eq 'space') { throw 'space-aborted' }
            if ($script:mode -eq 'reformat') { $script:disks[0].Guid='gpt-B' }
            if ($script:mode -eq 'changed') { $script:disks[0].SerialNumber='changed' }
            if ($script:mode -eq 'conflict') { $script:guest.State='Running' }
            if ($script:mode -eq 'nested') { Reject {Invoke-BackupWindow $root $stopped $read -AllowStop} '実行中' }
            'result'
        }
        Reset-Fixture
        Reject {Invoke-BackupWindow $root $target $read} '許可'
        $script:guest.State='Paused'
        Reject {Invoke-BackupWindow $root (Get-BackupTarget $root) $read -AllowStop} '状態'
        $script:guest.State='Off'
        Reject {Invoke-BackupWindow $root $target $read -AllowStop} '状態'
        Check (-not $script:events.Count) 'no stop on refusals'
        Invoke-BackupWindow $root (Get-BackupTarget $root) $read -AllowStop | Out-Null
        Check (($script:events -join ',') -eq 'read' -and $script:guest.State -eq 'Off') 'previously off stays off'
        Reset-Fixture; $script:mode='nested'
        $result = @(Invoke-BackupWindow $root $target $read -AllowStop)
        Check ($result.Count -eq 1 -and $result[0] -eq 'result') 'operation output'
        Check (($script:events -join ',') -eq 'shutdown,read,prepare,start' -and $script:guest.State -eq 'Running') 'resume success'
        foreach ($case in @(
            @('tool','CPU tool',''),
            @('already','別の処理','shutdown'),
            @('timeout','Stopping','shutdown'),
            @('still-running','停止を確認','shutdown'),
            @('late-off','late-off','shutdown,prepare,start'),
            @('io','read error','shutdown,read,prepare,start'),
            @('space','space-aborted','shutdown,read,prepare,start'),
            @('cpu','CPU 固定','shutdown,read,prepare'),
            @('replace','登録と一致','shutdown,read,prepare'),
            @('changed','登録と一致','shutdown,read'),
            @('conflict','取得中','shutdown,read'),
            @('reformat','DiskGuid','shutdown,read'),
            @('heartbeat','90秒','shutdown,read,prepare,start'),
            @('start-failed','稼働復帰','shutdown,read,prepare,start')
        )) {
            Reset-Fixture; $script:mode= $case[0]
            Reject {Invoke-BackupWindow $root $target $read -AllowStop} $case[1]
            Check (($script:events -join ',') -eq $case[2]) "unexpected events for $script:mode / $script:events"
            Check $script:handle.IsClosed "CPU lock released after $script:mode"
        }
        "PASS backup VM checks=$checks (mock devices only)"
    }
} finally { Remove-Module $module -Force }

# Confirm ownership of a normal shutdown even if State changes during Stop-VM.
$shutdown = Import-Module (Join-Path $PSScriptRoot '..\..\console\windows-host\vm-shutdown.psm1') -Force -PassThru
try {
    & $shutdown {
        $PSModuleAutoLoadingPreference = 'None'
        function Get-VM($Id) { $script:guest }
        function Remove-Job { }
        function Stop-VM {
            param($VM, [switch]$AsJob, [switch]$Confirm)
            if (-not $AsJob -or $Confirm) { throw 'unsafe shutdown' }
            $VM.State='Off'
            [pscustomobject]@{ State='Completed' }
        }
        $script:guest=[pscustomobject]@{Id='test';Name='EdgeBox';State='Running'}
        $requested=$false
        Wait-EdgeBoxShutdown -VMName EdgeBox -ExpectedVmId test -Log {} -RequestIssued ([ref]$requested)
        if (-not $requested) { throw 'lost shutdown request after State changed' }
        Wait-EdgeBoxShutdown -VMName EdgeBox -ExpectedVmId test -Log {} -RequestIssued ([ref]$requested)
        if ($requested) { throw 'already stopped VM must not be restarted' }
    }
} finally { Remove-Module $shutdown -Force }
