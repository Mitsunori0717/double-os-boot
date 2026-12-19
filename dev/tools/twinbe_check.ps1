#requires -Version 5.1
<#
  展開した診断キットから動かす。指定した運用フォルダーのスクリプトは実行しない。
  検査の出力先はこのスクリプトと同じフォルダー。外部への送信は行わない。
#>
[CmdletBinding()]
param(
    [string]$Directory = 'C:\double-os-boot\console\windows-cpu-partition',
    [ValidateRange(1,3600)][int]$Seconds = 30,
    [switch]$Monitor
)
$ErrorActionPreference = 'Stop'
$cpu = Join-Path $PSScriptRoot 'console\windows-cpu-partition'
if (-not (Test-Path -LiteralPath $cpu -PathType Container)) {
    $cpu = Join-Path $PSScriptRoot '..\..\console\windows-cpu-partition'
}
function Get-InstalledCpuDirectory {
    if (-not (Test-Path -LiteralPath (Join-Path $Directory 'cpu-partition.json') -PathType Leaf)) {
        throw "CPU 計画がありません ($Directory)。運用中の cpu-partition.json があるフォルダーを -Directory で指定してください。"
    }
    return (Get-Item -LiteralPath $Directory -ErrorAction Stop).FullName
}
if ($Monitor) {
    $global:LASTEXITCODE = 0
    & (Join-Path $cpu 'cpu-monitor.ps1') -InspectDirectory (Get-InstalledCpuDirectory)
    exit $LASTEXITCODE
}

$report = Join-Path $PSScriptRoot ('cpu-check-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,6) + '.txt')
$lines = [Collections.Generic.List[string]]::new()
$lines.Add("Edge Box   $(Get-Date -Format o)")
$code = 1
try {
    $installed = Get-InstalledCpuDirectory
    $global:LASTEXITCODE = 1
    & (Join-Path $cpu 'cpu-partition.ps1') -Verify -VerifyDirectory $installed -Seconds $Seconds *>&1 |
        ForEach-Object {
            $lines.Add([string]$_)
            Write-Host ([string]$_)
        }
    $code = $LASTEXITCODE
} catch {
    $lines.Add($_.Exception.Message)
    Write-Host $_.Exception.Message -ForegroundColor Yellow
}
$lines.Add("ExitCode=$code")
[IO.File]::WriteAllLines($report, $lines.ToArray(), [Text.Encoding]::UTF8)
Write-Host "診断結果を保存しました  $report"
exit $code
