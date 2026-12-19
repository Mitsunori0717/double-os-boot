#requires -Version 5.1
# Exercise only the file operations in a private fixture. Never run the installer entry point.
$ErrorActionPreference = 'Stop'
& {
    $path = Join-Path $PSScriptRoot '..\tools\twinbe_refresh.ps1'
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$parseErrors)
    if ($parseErrors.Count) { throw ($parseErrors | Out-String) }
    foreach ($node in $ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
        . ([scriptblock]::Create($node.Extent.Text))
    }
    function Check-KitFixture($Ok,[string]$Reason) { if (-not $Ok) { throw $Reason } }
    function Expect-KitRejection([scriptblock]$Action,[string]$Reason) {
        $rejected = $false
        try { $null = & $Action } catch { $rejected = $true }
        Check-KitFixture $rejected $Reason
    }
    function Get-NetIPAddress($AddressFamily,$AddressState,$ErrorAction) {
        [pscustomobject]@{IPAddress='192.0.2.10'}
        [pscustomobject]@{IPAddress='192.0.2.20'}
    }
    $pc = [Environment]::MachineName
    Check-KitFixture ((Assert-KitTarget $pc @('192.0.2.10','192.0.2.11')) -eq '192.0.2.10') 'matched a single preferred IP'
    Expect-KitRejection { Assert-KitTarget 'invalid machine' @('192.0.2.10') } 'wrong computer'
    Expect-KitRejection { Assert-KitTarget $pc @('192.0.2.11') } 'unmatched IP'
    Expect-KitRejection { Assert-KitTarget $pc @('192.0.2.10','192.0.2.20') } 'ambiguous IP'
    $fixture = Join-Path ([IO.Path]::GetTempPath()) ('TwinbeRefresh_' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $fixture
    try {
        $src = Join-Path $fixture 'source'
        $dst = Join-Path $fixture 'destination'
        $bak = Join-Path $fixture 'backup'
        $null = New-Item -ItemType Directory -Path @($src,$dst,$bak)
        $oldHashes = @{}
        $newHashes = @{}
        foreach ($file in @('cpu-partition.ps1','cpu-tool.psm1','cpu-monitor.ps1')) {
            $installed = Join-Path $dst $file
            $incoming = Join-Path $src $file
            [IO.File]::WriteAllText($installed,"# previous $file")
            [IO.File]::WriteAllText($incoming,"# updated $file")
            $oldHashes[$file] = (Get-FileHash -LiteralPath $installed -Algorithm SHA256).Hash
            $newHashes[$file] = (Get-FileHash -LiteralPath $incoming -Algorithm SHA256).Hash
        }
        $previousMonitor = Join-Path $fixture 'monitor-132.ps1'
        [IO.File]::WriteAllText($previousMonitor,'# monitor from PR 132')
        $previousHashes = $newHashes.Clone()
        $previousHashes['cpu-monitor.ps1'] = (Get-FileHash -LiteralPath $previousMonitor).Hash
        $oldWithMonitor = $oldHashes.Clone()
        $oldWithMonitor['cpu-monitor.ps1'] = $newHashes['cpu-monitor.ps1']
        $kits = @{ '131'=$oldHashes; '131-monitor'=$oldWithMonitor; '132'=$previousHashes; 'current'=$newHashes }
        $config = Join-Path $dst 'cpu-partition.json'
        [IO.File]::WriteAllText($config,'{"fixture":true}')
        $configHash = (Get-FileHash -LiteralPath $config -Algorithm SHA256).Hash
        Check-KitFixture ((Get-CpuKitVersion $dst $kits) -eq '131') 'recognize the old kit'
        Check-KitFixture ((Get-CpuKitVersion $src $kits) -eq 'current') 'recognize the incoming kit'
        Expect-KitRejection { Install-CpuKitFiles $dst $src $bak $kits '131' } 'refuse reversed versions'

        $installed = Join-Path $dst 'cpu-tool.psm1'
        $incoming = Join-Path $src 'cpu-tool.psm1'
        $originalBytes = [IO.File]::ReadAllBytes($installed)
        $newBytes = [IO.File]::ReadAllBytes($incoming)
        [IO.File]::Delete($installed)
        Expect-KitRejection { Get-CpuKitVersion $dst $kits } 'reject a missing file'
        [IO.File]::WriteAllBytes($installed,$newBytes)
        Expect-KitRejection { Get-CpuKitVersion $dst $kits } 'reject mixed versions'
        Expect-KitRejection { Install-CpuKitFiles $src $dst $bak $kits '131' } 'reject a mixed destination'
        [IO.File]::WriteAllText($installed,'# locally modified')
        Expect-KitRejection { Get-CpuKitVersion $dst $kits } 'reject an unexpected digest'
        Expect-KitRejection { Install-CpuKitFiles $src $dst $bak $kits '131' } 'preserve local edits'
        Check-KitFixture ([IO.File]::ReadAllText($installed) -eq '# locally modified') 'local edits overwritten'
        [IO.File]::WriteAllBytes($installed,$originalBytes)
        [IO.File]::WriteAllText($incoming,'# damaged download')
        Expect-KitRejection { Install-CpuKitFiles $src $dst $bak $kits '131' } 'reject altered source'
        Check-KitFixture ((Get-CpuKitVersion $dst $kits) -eq '131') 'rejected source changed installed files'
        [IO.File]::WriteAllBytes($incoming,$newBytes)

        # A collision on the last file forces rollback of the other two.
        $blocked = Join-Path $fixture 'blocked'
        $null = New-Item -ItemType Directory -Path $blocked
        [IO.File]::WriteAllText((Join-Path $blocked 'cpu-tool.psm1'),'preexisting')
        Expect-KitRejection { Install-CpuKitFiles $src $dst $blocked $kits '131' } 'collision'
        Check-KitFixture ((Get-CpuKitVersion $dst $kits) -eq '131') 'restore after partial file replacement'
        Check-KitFixture ([IO.File]::ReadAllText((Join-Path $blocked 'cpu-tool.psm1')) -eq 'preexisting') 'existing backup was overwritten'

        Install-CpuKitFiles $src $dst $bak $kits '131'
        Check-KitFixture ((Get-CpuKitVersion $dst $kits) -eq 'current') 'installed files must match the new kit'
        Check-KitFixture ((Get-CpuKitVersion $bak $kits) -eq '131') 'backup must match the old kit'
        Check-KitFixture ((Get-FileHash -LiteralPath $config -Algorithm SHA256).Hash -eq $configHash) 'unrelated configuration must survive'
        $again = Join-Path $fixture 'repeat'
        $null = New-Item -ItemType Directory -Path $again
        Expect-KitRejection { Install-CpuKitFiles $src $dst $again $kits '131' } 'reject refresh of an already updated destination'

        # Only the monitor changes between PR 132 and current.
        [IO.File]::Copy($previousMonitor,(Join-Path $dst 'cpu-monitor.ps1'),$true)
        Check-KitFixture ((Get-CpuKitVersion $dst $kits) -eq '132') 'recognize the PR 132 kit'
        Expect-KitRejection { Install-CpuKitFiles $dst $bak $again $kits '131' } 'reject PR 132 as an update source'
        Expect-KitRejection { Install-CpuKitFiles $src $dst $again $kits '131' } 'detect a changed destination after preflight'
        $blocked132 = Join-Path $fixture 'blocked-132'
        $null = New-Item -ItemType Directory -Path $blocked132
        [IO.File]::WriteAllText((Join-Path $blocked132 'cpu-tool.psm1'),'preexisting')
        Expect-KitRejection { Install-CpuKitFiles $src $dst $blocked132 $kits '132' } 'backup collision after monitor replacement'
        Check-KitFixture ((Get-CpuKitVersion $dst $kits) -eq '132') 'restore the PR 132 monitor'
        # Block staging of either identical file. Both must still be backed up.
        foreach ($name in @('cpu-tool.psm1','cpu-partition.ps1')) {
            [IO.File]::WriteAllText((Join-Path $again ($name + '.new')),'preexisting')
        }
        Install-CpuKitFiles $src $dst $again $kits '132'
        Check-KitFixture ((Get-CpuKitVersion $dst $kits) -eq 'current') 'install only the updated monitor'
        Check-KitFixture ((Get-CpuKitVersion $again $kits) -eq '132') 'keep a complete PR 132 backup'
        Check-KitFixture ((Get-FileHash -LiteralPath $config).Hash -eq $configHash) 'keep configuration on monitor update'

        # A monitor-only update on PR 131 leaves the two original scripts in place.
        $afterMonitor = Join-Path $fixture 'after-monitor'
        $null = New-Item -ItemType Directory -Path $afterMonitor
        foreach ($name in @('cpu-tool.psm1','cpu-partition.ps1')) {
            [IO.File]::Copy((Join-Path $bak $name),(Join-Path $dst $name),$true)
        }
        [IO.File]::Copy($previousMonitor,(Join-Path $dst 'cpu-monitor.ps1'),$true)
        Expect-KitRejection { Get-CpuKitVersion $dst $kits } 'reject PR 131 with the PR 132 monitor'
        [IO.File]::Copy((Join-Path $src 'cpu-monitor.ps1'),(Join-Path $dst 'cpu-monitor.ps1'),$true)
        Check-KitFixture ((Get-CpuKitVersion $dst $kits) -eq '131-monitor') 'recognize the monitor-only update'
        [IO.File]::WriteAllText((Join-Path $afterMonitor 'cpu-monitor.ps1.new'),'preexisting')
        Install-CpuKitFiles $src $dst $afterMonitor $kits '131-monitor'
        Check-KitFixture ((Get-CpuKitVersion $dst $kits) -eq 'current') 'update the remaining two files'
        Check-KitFixture ((Get-CpuKitVersion $afterMonitor $kits) -eq '131-monitor') 'retain a complete monitor-only backup'
        Check-KitFixture ((Get-FileHash -LiteralPath $config).Hash -eq $configHash) 'preserve configuration after monitor-only update'
        Write-Host 'PASS: CPU kit identity, rejection before replacement, verified update, backup and configuration preservation'
    } finally {
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
