#requires -Version 5.1
<#
.SYNOPSIS
    Offline CPU-only maintenance for a running full plan (PR 131, PR 132, PR 135, PR 134 or current).
    Use an elevated Windows PowerShell session. No downloads, boot changes or EdgeBox operations.
    Inputs are local identities, never credentials. Keep the backup and log private.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ExpectedComputerName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string[]]$AllowedIPv4
)
$ErrorActionPreference = 'Stop'

function Assert-KitPath([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    while ($item) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked path rejected: $Path" }
        if ($item -is [IO.FileInfo]) { $item = $item.Directory } else { $item = $item.Parent }
    }
}

function Get-CpuKitHashes {
    # Exact ZIP bytes, including UTF-8 BOM and LF line endings.
    $kits = @{
        '131' = @{ # 0e33a7c
            'cpu-partition.ps1'='2b5be46f77107ddfe431df541f34516758c0fba1b71b76cfff04340c1480cf5e'
            'cpu-tool.psm1'='3f6c2d0bf52a4f86f86c38b0a8c672c15a56a8168d62f39ddb553f88d9c052e7'
            'cpu-monitor.ps1'='1c8551f3b89a06616ec8b4262045c76f53c9fa0d7061db479f24c2f43376fcdb'
        }
        '132' = @{ # e0b80b6
            'cpu-partition.ps1'='586da2edd80874e41d5eb4fcd769e64dc2fbdeb8b879dddfb285532f271a9582'
            'cpu-tool.psm1'='baff2b9f518f3bc818e6d383a8409af53a89178a6b8bd299f73524df51ee3be4'
            'cpu-monitor.ps1'='a079afb70806a5145af1f282303918ee237a0fac92cdde0cb1568afa8ee36c24'
        }
        '134' = @{ # 6bfe117
            'cpu-partition.ps1'='d26175239a4e19b002257edebf6e49ad6a4d12079949a6591e2303af07e56ecc'
            'cpu-tool.psm1'='880865511e534cb3220b86f79f8840b9fa211dec42f481134959ebfc41becc81'
            'cpu-monitor.ps1'='f87f9c2e56407d6c191ce78d9501b35fb39cf0d7716072ae7dd8620aed1f0faa'
        }
        'current' = @{
            'cpu-partition.ps1'='3f292189ca4d5f77dc646a9ad1794a6b12dc0c877e867657a5964514b896ff8d'
            'cpu-tool.psm1'='61946432ba2276ca1b49e15816e1855897a9cdeb2f4f473392d3e816d7cd9082'
            'cpu-monitor.ps1'='41effd29483f5543e798f6b464571939c0af29ada7fcf7f2e6b9034dc1181d94'
        }
    }
    # Monitor-only releases must keep the other two files from the same base kit.
    foreach ($base in @('131','132')) {
        $kits["$base-monitor-135"] = $kits[$base].Clone()
        $kits["$base-monitor-135"]['cpu-monitor.ps1'] = '597d9e7f8b9e63b2221ee6538c7600179b5173d722272baa1e3003b5b8df3291'
        $kits["$base-monitor-134"] = $kits[$base].Clone()
        $kits["$base-monitor-134"]['cpu-monitor.ps1'] = $kits['134']['cpu-monitor.ps1']
    }
    foreach ($base in @('131','132','134')) {
        $kits["$base-monitor"] = $kits[$base].Clone()
        $kits["$base-monitor"]['cpu-monitor.ps1'] = $kits['current']['cpu-monitor.ps1']
    }
    return $kits
}

function Get-CpuKitVersion([string]$Directory,[hashtable]$Kits) {
    $versions = @($Kits.Keys)
    foreach ($name in $Kits['current'].Keys) {
        $file = Join-Path $Directory $name
        Assert-KitPath $file
        $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256 -ErrorAction Stop).Hash
        $versions = @($versions | Where-Object { $Kits[$_][$name] -eq $hash })
        if (-not $versions.Count) { throw "Unknown or mixed CPU files at $file. Preserve local changes." }
    }
    if ($versions.Count -ne 1) { throw 'Ambiguous CPU kit version.' }
    return $versions[0]
}

function Install-CpuKitFiles([string]$Source,[string]$Destination,[string]$Backup,[hashtable]$Kits,[string]$Version) {
    if ((Get-CpuKitVersion $Source $Kits) -ne 'current') { throw 'Expected the current CPU payload.' }
    if ((Get-CpuKitVersion $Destination $Kits) -ne $Version) { throw 'Installed files changed.' }
    if ($Version -eq 'current') { return }
    $Old = $Kits[$Version]
    $New = $Kits['current']
    Assert-KitPath $Backup
    $changed = @()
    try {
        foreach ($name in ($New.Keys | Sort-Object)) {
            $inputPath = Join-Path $Source $name
            $target = Join-Path $Destination $name
            $saved = Join-Path $Backup $name
            $stage = Join-Path $Backup ($name + '.new')
            if (Test-Path -LiteralPath $saved) { throw "Backup exists: $saved" }
            if ($Old[$name] -eq $New[$name]) {
                # Keep a complete, verifiable backup without replacing identical files.
                [IO.File]::Copy($target,$saved,$false)
                continue
            }
            [IO.File]::Copy($inputPath,$stage,$false)
            if ((Get-FileHash -LiteralPath $stage).Hash -ne $New[$name] -or
                (Get-FileHash -LiteralPath $target).Hash -ne $Old[$name]) { throw "File changed: $name" }
            [IO.File]::Replace($stage,$target,$saved)
            $changed += $name
        }
        if ((Get-CpuKitVersion $Destination $Kits) -ne 'current' -or
            (Get-CpuKitVersion $Backup $Kits) -ne $Version) { throw 'Replacement verification failed.' }
    } catch {
        $reason = $_.Exception.Message
        foreach ($name in $changed) {
            try {
                $target = Join-Path $Destination $name
                $saved = Join-Path $Backup $name
                if ((Get-FileHash -LiteralPath $saved).Hash -ne $Old[$name] -or
                    (Get-FileHash -LiteralPath $target).Hash -ne $New[$name]) { throw 'Concurrent change.' }
                [IO.File]::Replace($saved,$target,($saved + '.rejected'))
            } catch { $reason += " Manual recovery required for $name from $Backup." }
        }
        throw $reason
    }
}

function Assert-KitTarget([string]$Expected,[string[]]$Allowed) {
    if (-not $Expected -or $Expected -ne [Environment]::MachineName) { throw 'Wrong computer. Run on the intended Windows host.' }
    $ip = @(Get-NetIPAddress -AddressFamily IPv4 -AddressState Preferred -ErrorAction Stop |
        Where-Object { $_.IPAddress -in $Allowed } | Select-Object -ExpandProperty IPAddress)
    if ($ip.Count -ne 1) { throw "Expected exactly one matching Windows host IP. Found $($ip.Count)." }
    return $ip[0]
}

function Write-KitEvent([string]$Event,[string]$Detail) {
    $entry = [ordered]@{AtUtc=[datetime]::UtcNow.ToString('o');Computer=[Environment]::MachineName;Event=$Event;Detail=$Detail}
    $entry | ConvertTo-Json -Compress | Add-Content -LiteralPath $logPath -Encoding UTF8
    # Keep the machine-readable event name and fields in result.jsonl.
    if ($Event -eq 'vm') { Write-Host ("[EdgeBox] " + $Detail.Replace('vcpu=', 'CPU 数=')) }
    else { Write-Host "[$Event] $Detail" }
}

$kits = Get-CpuKitHashes
$dir = 'C:\double-os-boot\console\windows-cpu-partition'
$source = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\console\windows-cpu-partition'))
$main = Join-Path $dir 'cpu-partition.ps1'
$module = Join-Path $dir 'cpu-tool.psm1'
$planPath = Join-Path $dir 'cpu-partition.json'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run from an elevated Windows PowerShell session.'
}
$address = Assert-KitTarget $ExpectedComputerName $AllowedIPv4
Assert-KitPath $dir
$case = Join-Path $dir ('cpu-maintenance-' + [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8))
$null = New-Item -ItemType Directory -Path $case -ErrorAction Stop
$logPath = Join-Path $case 'result.jsonl'
Write-Host "Report: $logPath"
$lock = $null
try {
    Write-KitEvent 'host' $address
    if ((Get-CpuKitVersion $source $kits) -ne 'current') { throw 'Expected the current CPU payload.' }
    $version = Get-CpuKitVersion $dir $kits
    Write-KitEvent 'installed' $version
    Import-Module $module -Force -ErrorAction Stop
    $lock = Enter-EdgeBoxCpuPlanLock
    if ((Get-CpuKitVersion $dir $kits) -ne $version) { throw 'Installed files changed.' }
    Assert-KitPath $planPath
    $plan = Get-Content -LiteralPath $planPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $boot = Get-EdgeBoxCpuHostBootId
    Write-KitEvent 'plan' "mode=$($plan.Mode) boot=$boot scheduler=$($plan.Scheduler)"
    if ($plan.Mode -ne 'full' -or -not $plan.VMId -or -not $plan.VMName -or -not $plan.ManageVmStart -or
        $plan.PendingReboot -or $plan.PendingVM -or $plan.Scheduler -notin 'core','classic' -or
        $plan.ManualStopBootId -eq $boot) { throw 'A running, managed full plan without pending changes is required.' }
    $active = @(Get-VM -ErrorAction Stop | Where-Object { [string]$_.State -ne 'Off' })
    if ($active.Count -ne 1 -or $active[0].Name -ne $plan.VMName -or [string]$active[0].Id -ne $plan.VMId -or
        [string]$active[0].State -ne 'Running' -or [string]$active[0].AutomaticStartAction -ne 'Nothing' -or
        $active[0].ProcessorCount -ne $plan.GuestLps.Count) { throw 'EdgeBox の登録、単独稼働、自動起動設定、CPU 数のいずれかが一致しません。' }
    Write-KitEvent 'vm' "running id=$($plan.VMId) vcpu=$($active[0].ProcessorCount)"
    $tool = Join-Path $dir 'tools\CpuGroups.exe'
    Assert-KitPath $tool
    Assert-EdgeBoxCpuTool $tool
    $task = Get-ScheduledTask -TaskName 'CpuPartition-Boot' -TaskPath '\' -ErrorAction Stop
    $expectedArgs = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $main + '" -BootApply -Quiet'
    if ([string]$task.State -ne 'Ready' -or @($task.Actions).Count -ne 1 -or
        $task.Actions[0].Execute -ne 'powershell.exe' -or $task.Actions[0].Arguments -ne $expectedArgs -or
        $task.Principal.UserId -notin 'SYSTEM','NT AUTHORITY\SYSTEM','S-1-5-18') { throw 'Unexpected or busy CpuPartition-Boot task.' }
    $xml = Export-ScheduledTask -TaskName 'CpuPartition-Boot' -TaskPath '\' -ErrorAction Stop
    if (-not $xml) { throw 'Could not export the existing task.' }
    [IO.File]::WriteAllText((Join-Path $case 'CpuPartition-Boot.xml'),$xml,[Text.Encoding]::Unicode)
    [IO.File]::Copy($planPath,(Join-Path $case 'cpu-partition.json'))
    $status = Join-Path $dir 'cpu-full-status.json'
    if (Test-Path -LiteralPath $status) {
        Assert-KitPath $status
        [IO.File]::Copy($status,(Join-Path $case 'cpu-full-status.json'))
    }
    Write-KitEvent 'backup' $case
    if ((Assert-KitTarget $ExpectedComputerName $AllowedIPv4) -ne $address) { throw 'Host address changed.' }
    Install-CpuKitFiles $source $dir $case $kits $version
    if ($version -ne 'current') { Write-KitEvent 'updated' "CPU scripts from $version to current" }
    if ((Get-CpuKitVersion $dir $kits) -ne 'current') { throw 'Cannot verify installed CPU scripts.' }
    # Nested invocation uses the same thread and re-enters the named mutex.
    Import-Module $module -Force -ErrorAction Stop
    $global:LASTEXITCODE = 1
    & $main -RefreshFull -ExpectedComputerName $ExpectedComputerName -AllowedIPv4 $AllowedIPv4
    if ($LASTEXITCODE -ne 0) { throw 'Refresh failed. Check cpu-audit-*.jsonl and task state. Verified script updates remain installed.' }
    Write-KitEvent 'registered' 'PT5M. Verify the next same-boot audit entry in 5 minutes. Timing is not measured.'
} catch {
    Write-KitEvent 'error' $_.Exception.Message
    throw
} finally {
    if ($lock) { $lock.ReleaseMutex(); $lock.Dispose() }
}
