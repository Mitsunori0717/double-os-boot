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
        $config = Join-Path $dst 'cpu-partition.json'
        [IO.File]::WriteAllText($config,'{"fixture":true}')
        $configHash = (Get-FileHash -LiteralPath $config -Algorithm SHA256).Hash
        Check-KitFixture ((Get-CpuKitVersion $dst $oldHashes $newHashes) -eq '131') 'recognize the old kit'
        Check-KitFixture ((Get-CpuKitVersion $src $oldHashes $newHashes) -eq '132') 'recognize the incoming kit'
        Expect-KitRejection { Install-CpuKitFiles $dst $src $bak $oldHashes $newHashes } 'refuse reversed versions'

        $installed = Join-Path $dst 'cpu-tool.psm1'
        $incoming = Join-Path $src 'cpu-tool.psm1'
        $originalBytes = [IO.File]::ReadAllBytes($installed)
        $newBytes = [IO.File]::ReadAllBytes($incoming)
        [IO.File]::Delete($installed)
        Expect-KitRejection { Get-CpuKitVersion $dst $oldHashes $newHashes } 'reject a missing file'
        [IO.File]::WriteAllBytes($installed,$newBytes)
        Expect-KitRejection { Get-CpuKitVersion $dst $oldHashes $newHashes } 'reject mixed versions'
        Expect-KitRejection { Install-CpuKitFiles $src $dst $bak $oldHashes $newHashes } 'reject a mixed destination'
        [IO.File]::WriteAllText($installed,'# locally modified')
        Expect-KitRejection { Get-CpuKitVersion $dst $oldHashes $newHashes } 'reject an unexpected digest'
        Expect-KitRejection { Install-CpuKitFiles $src $dst $bak $oldHashes $newHashes } 'preserve local edits'
        Check-KitFixture ([IO.File]::ReadAllText($installed) -eq '# locally modified') 'local edits overwritten'
        [IO.File]::WriteAllBytes($installed,$originalBytes)
        [IO.File]::WriteAllText($incoming,'# damaged download')
        Expect-KitRejection { Install-CpuKitFiles $src $dst $bak $oldHashes $newHashes } 'reject altered source'
        Check-KitFixture ((Get-CpuKitVersion $dst $oldHashes $newHashes) -eq '131') 'rejected source changed installed files'
        [IO.File]::WriteAllBytes($incoming,$newBytes)

        # A collision on the last file forces rollback of the other two.
        $blocked = Join-Path $fixture 'blocked'
        $null = New-Item -ItemType Directory -Path $blocked
        [IO.File]::WriteAllText((Join-Path $blocked 'cpu-tool.psm1'),'preexisting')
        Expect-KitRejection { Install-CpuKitFiles $src $dst $blocked $oldHashes $newHashes } 'collision'
        Check-KitFixture ((Get-CpuKitVersion $dst $oldHashes $newHashes) -eq '131') 'restore after partial file replacement'
        Check-KitFixture ([IO.File]::ReadAllText((Join-Path $blocked 'cpu-tool.psm1')) -eq 'preexisting') 'existing backup was overwritten'

        Install-CpuKitFiles $src $dst $bak $oldHashes $newHashes
        Check-KitFixture ((Get-CpuKitVersion $dst $oldHashes $newHashes) -eq '132') 'installed files must match the new kit'
        Check-KitFixture ((Get-CpuKitVersion $bak $oldHashes $newHashes) -eq '131') 'backup must match the old kit'
        Check-KitFixture ((Get-FileHash -LiteralPath $config -Algorithm SHA256).Hash -eq $configHash) 'unrelated configuration must survive'
        $again = Join-Path $fixture 'repeat'
        $null = New-Item -ItemType Directory -Path $again
        Expect-KitRejection { Install-CpuKitFiles $src $dst $again $oldHashes $newHashes } 'reject refresh of an already updated destination'
        Write-Host 'PASS: CPU kit identity, rejection before replacement, verified update, backup and configuration preservation'
    } finally {
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
