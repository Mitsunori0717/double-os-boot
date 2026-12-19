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
        $files = @('cpu-partition.ps1','cpu-tool.psm1','cpu-monitor.ps1')
        $pinned = Get-CpuKitHashes
        $versions = @('131','132','134','131-monitor-135','132-monitor-135','131-monitor-134','132-monitor-134',
                      '131-monitor','132-monitor','134-monitor')
        Check-KitFixture ($pinned.Count -eq 11) 'expected ten supported upgrades and the current kit'
        # Simulate each unique published payload with a small text fixture.
        $kits = @{}
        foreach ($version in $pinned.Keys) {
            $dir = Join-Path $fixture $version
            $null = New-Item -ItemType Directory -Path $dir
            $kits[$version] = @{}
            foreach ($file in $files) {
                $path = Join-Path $dir $file
                [IO.File]::WriteAllText($path,('# ' + $pinned[$version][$file]))
                $kits[$version][$file] = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
            }
        }
        $src = Join-Path $fixture 'current'
        Check-KitFixture ((Get-CpuKitVersion $src $kits) -eq 'current') 'recognize the incoming kit'
        foreach ($base in @('131','132','134')) {
            foreach ($name in @('cpu-partition.ps1','cpu-tool.psm1')) {
                Check-KitFixture ($kits["$base-monitor"][$name] -eq $kits[$base][$name]) 'standalone monitor keeps the original scripts'
            }
            Check-KitFixture ($kits["$base-monitor"]['cpu-monitor.ps1'] -eq $kits.current['cpu-monitor.ps1']) 'recognize the new monitor'
        }
        foreach ($base in @('131','132')) {
            foreach ($name in @('cpu-partition.ps1','cpu-tool.psm1')) {
                Check-KitFixture ($kits["$base-monitor-135"][$name] -eq $kits[$base][$name]) 'PR 135 changes only the monitor'
                Check-KitFixture ($kits["$base-monitor-134"][$name] -eq $kits[$base][$name]) 'PR 134 monitor keeps the original scripts'
            }
            Check-KitFixture ($pinned["$base-monitor-135"]['cpu-monitor.ps1'] -eq '597d9e7f8b9e63b2221ee6538c7600179b5173d722272baa1e3003b5b8df3291') 'recognize the PR 135 monitor'
            Check-KitFixture ($kits["$base-monitor-134"]['cpu-monitor.ps1'] -eq $kits['134']['cpu-monitor.ps1']) 'recognize the PR 134 monitor'
            $dst = Join-Path $fixture $base
            $monitor = Join-Path $dst 'cpu-monitor.ps1'
            $original = [IO.File]::ReadAllBytes($monitor)
            $other = if ($base -eq '131') { '132' } else { '131' }
            [IO.File]::Copy((Join-Path $fixture "$other\cpu-monitor.ps1"),$monitor,$true)
            Expect-KitRejection { Get-CpuKitVersion $dst $kits } 'reject a mix of original 131 and 132 scripts'
            [IO.File]::WriteAllBytes($monitor,$original)
        }

        foreach ($base in @('134','current')) {
            $dst = Join-Path $fixture $base
            $monitor = Join-Path $dst 'cpu-monitor.ps1'
            $original = [IO.File]::ReadAllBytes($monitor)
            [IO.File]::Copy((Join-Path $fixture '132-monitor-135\cpu-monitor.ps1'),$monitor,$true)
            Expect-KitRejection { Get-CpuKitVersion $dst $kits } 'reject a PR 135 monitor with newer scripts'
            [IO.File]::WriteAllBytes($monitor,$original)
        }

        foreach ($version in $versions) {
            $dst = Join-Path $fixture $version
            $bak = Join-Path $fixture "backup-$version"
            $null = New-Item -ItemType Directory -Path $bak
            $config = Join-Path $dst 'cpu-partition.json'
            [IO.File]::WriteAllText($config,'{"fixture":true}')
            $configHash = (Get-FileHash -LiteralPath $config -Algorithm SHA256).Hash
            Check-KitFixture ((Get-CpuKitVersion $dst $kits) -eq $version) "recognize $version"
            Expect-KitRejection { Install-CpuKitFiles $dst $src $bak $kits 'current' } 'refuse reversed versions'
            Expect-KitRejection { Install-CpuKitFiles $src $dst $bak $kits 'current' } 'detect a changed destination after preflight'

            $installed = Join-Path $dst 'cpu-tool.psm1'
            $incoming = Join-Path $src 'cpu-tool.psm1'
            $originalBytes = [IO.File]::ReadAllBytes($installed)
            $newBytes = [IO.File]::ReadAllBytes($incoming)
            [IO.File]::Delete($installed)
            Expect-KitRejection { Get-CpuKitVersion $dst $kits } 'reject a missing file'
            [IO.File]::WriteAllBytes($installed,$newBytes)
            Expect-KitRejection { Get-CpuKitVersion $dst $kits } 'reject mixed versions'
            Expect-KitRejection { Install-CpuKitFiles $src $dst $bak $kits $version } 'reject a mixed destination'
            [IO.File]::WriteAllText($installed,'# locally modified')
            Expect-KitRejection { Get-CpuKitVersion $dst $kits } 'reject an unexpected digest'
            Expect-KitRejection { Install-CpuKitFiles $src $dst $bak $kits $version } 'preserve local edits'
            Check-KitFixture ([IO.File]::ReadAllText($installed) -eq '# locally modified') 'local edits overwritten'
            [IO.File]::WriteAllBytes($installed,$originalBytes)
            [IO.File]::WriteAllText($incoming,'# damaged download')
            Expect-KitRejection { Install-CpuKitFiles $src $dst $bak $kits $version } 'reject altered source'
            Check-KitFixture ((Get-CpuKitVersion $dst $kits) -eq $version) 'rejected source changed installed files'
            [IO.File]::WriteAllBytes($incoming,$newBytes)

            # A collision on the last file forces rollback of the earlier replacements.
            $blocked = Join-Path $fixture "blocked-$version"
            $null = New-Item -ItemType Directory -Path $blocked
            [IO.File]::WriteAllText((Join-Path $blocked 'cpu-tool.psm1'),'preexisting')
            Expect-KitRejection { Install-CpuKitFiles $src $dst $blocked $kits $version } 'collision'
            Check-KitFixture ((Get-CpuKitVersion $dst $kits) -eq $version) 'restore after partial file replacement'
            Check-KitFixture ([IO.File]::ReadAllText((Join-Path $blocked 'cpu-tool.psm1')) -eq 'preexisting') 'existing backup was overwritten'
            Check-KitFixture (Test-Path -LiteralPath (Join-Path $blocked 'cpu-partition.ps1.rejected')) 'rollback did not run'

            # Identical files must be backed up without staging replacements.
            foreach ($file in $files) {
                if ($kits[$version][$file] -eq $kits.current[$file]) {
                    [IO.File]::WriteAllText((Join-Path $bak ($file + '.new')),'preexisting')
                }
            }
            Install-CpuKitFiles $src $dst $bak $kits $version
            Check-KitFixture ((Get-CpuKitVersion $dst $kits) -eq 'current') 'installed files must match the new kit'
            Check-KitFixture ((Get-CpuKitVersion $bak $kits) -eq $version) 'backup must match the old kit'
            Check-KitFixture ((Get-FileHash -LiteralPath $config -Algorithm SHA256).Hash -eq $configHash) 'unrelated configuration must survive'
            $again = Join-Path $fixture "repeat-$version"
            $null = New-Item -ItemType Directory -Path $again
            Expect-KitRejection { Install-CpuKitFiles $src $dst $again $kits $version } 'reject stale version on repeat'
            Install-CpuKitFiles $src $dst $again $kits 'current'
            Check-KitFixture (@(Get-ChildItem -LiteralPath $again -Force).Count -eq 0) 'current kit should not be replaced'
            Write-Host "PASS: $version rejection, upgrade, rollback, backup, configuration preservation and repeat"
        }

        # Only the test copy normalizes worktree CRLF to ZIP LF. Preserve the UTF-8 BOM.
        $zip = Join-Path $fixture 'zip'
        $null = New-Item -ItemType Directory -Path $zip
        $cpuDir = Join-Path $PSScriptRoot '..\..\console\windows-cpu-partition'
        foreach ($file in $files) {
            $text = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes((Join-Path $cpuDir $file)))
            [IO.File]::WriteAllBytes((Join-Path $zip $file),[Text.Encoding]::UTF8.GetBytes($text.Replace("`r`n","`n")))
        }
        Check-KitFixture ((Get-CpuKitVersion $zip $pinned) -eq 'current') 'update current CPU hashes for the ZIP files'
        Write-Host 'PASS: current ZIP payload hashes'
    } finally {
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
