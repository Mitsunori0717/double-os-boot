#requires -Version 5.1
# BIOS 手順の判定ロジック (ネット・WMI なし) を確かめる
$ErrorActionPreference='Stop'
function Assert($Condition,[string]$Message) { if (-not $Condition) { throw "TEST FAILED: $Message" } }
$project=Split-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Parent
$file=Join-Path $project 'setup\windows-host\14-bios-update.ps1'
$ast=[System.Management.Automation.Language.Parser]::ParseFile($file,[ref]$null,[ref]$null)
foreach ($name in @('Get-BiosAsusSlug','Compare-BiosVersion','Test-BiosRaptorLakeDesktop','Get-BiosVendor','Get-BiosMicrocodeProblem')) {
    $f=$ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name },$true)
    Assert $f "function $name must exist"
    . ([scriptblock]::Create($f.Extent.Text))
}
$IntelMinMicrocode=0x12F
Assert ((Get-BiosAsusSlug 'TUF GAMING B760-PLUS WIFI D4') -eq 'TUF-GAMING-B760-PLUS-WIFI-D4') 'WiFi board slug'
Assert ((Get-BiosAsusSlug 'TUF GAMING B760-PLUS D4') -eq 'TUF-GAMING-B760-PLUS-D4') 'non-WiFi board slug'
# 取り違え防止: WiFi なしの名前は WiFi ありのファイルに一致しない
$slug=Get-BiosAsusSlug 'TUF GAMING B760-PLUS D4'
Assert (-not ('TUF-GAMING-B760-PLUS-WIFI-D4-ASUS-1820.ZIP' -match ('^(?i)'+[regex]::Escape($slug)+'-ASUS-'))) 'non-WiFi must not accept WiFi BIOS'
Assert ('TUF-GAMING-B760-PLUS-D4-ASUS-1820.ZIP' -match ('^(?i)'+[regex]::Escape($slug)+'-ASUS-')) 'non-WiFi accepts its own BIOS'
Assert ((Compare-BiosVersion '1663' '1820') -lt 0) 'older numeric version'
Assert ((Compare-BiosVersion '1820' '1820') -eq 0) 'same version'
Assert ((Compare-BiosVersion '2001' '1820') -gt 0) 'newer numeric version'
Assert ((Compare-BiosVersion 'A12' 'A13') -lt 0) 'non-numeric different versions are treated as older'
Assert (Test-BiosRaptorLakeDesktop 'Intel(R) Core(TM) i7-14700') 'i7-14700 is affected'
Assert (Test-BiosRaptorLakeDesktop 'Intel(R) Core(TM) i9-13900KF') 'i9-13900KF is affected'
Assert (-not (Test-BiosRaptorLakeDesktop 'Intel(R) Core(TM) i7-13700H')) 'mobile H is not targeted'
Assert (-not (Test-BiosRaptorLakeDesktop 'AMD Ryzen 7 7700')) 'AMD is not targeted'
Assert ((Get-BiosVendor 'ASUSTeK COMPUTER INC.') -eq 'ASUS') 'ASUS vendor'
Assert ((Get-BiosVendor 'Micro-Star International Co., Ltd.') -eq 'MSI') 'MSI vendor'
Assert (Get-BiosMicrocodeProblem ([pscustomobject]@{Cpu='Intel(R) Core(TM) i7-14700';Microcode=0x129})) 'old microcode must be reported'
Assert (-not (Get-BiosMicrocodeProblem ([pscustomobject]@{Cpu='Intel(R) Core(TM) i7-14700';Microcode=0x12F}))) 'current microcode is fine'
Write-Host 'BIOS TESTS PASS'
