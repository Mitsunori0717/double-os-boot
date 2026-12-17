#requires -Version 5.1
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '..\fsbp.ps1')

function Assert-Rejected([scriptblock]$Action) {
    try { & $Action } catch { return }
    throw "Expected rejection: $Action"
}
$tmp=Join-Path ([IO.Path]::GetTempPath()) ('fsbp-'+[guid]::NewGuid().ToString('N'))
$file=Join-Path $tmp 'fsbp-ip.txt'
try {
    if ((Read-FsAddress $file) -cne '192.168.0.205' -or (Test-Path -LiteralPath $file)) { throw 'default' }
    $null=Save-FsAddress $file ' 10.20.30.40 '
    if ((Read-FsAddress $file) -cne '10.20.30.40') { throw 'save' }
    foreach ($bad in @('','10.1','1','0.0.0.0','127.0.0.1','224.1.2.3','255.255.255.255','10.0.0.256',
                       '010.0.0.1','::1','https://10.0.0.1/','10.0.0.1:443','10.0.0.1/x','10.0.0.1&cmd')) {
        Assert-Rejected { Save-FsAddress $file $bad }
    }
    if ((Read-FsAddress $file) -cne '10.20.30.40') { throw 'invalid input replaced settings' }
    [IO.File]::WriteAllText($file,'bad')
    Assert-Rejected { Read-FsAddress $file }
    $null=Save-FsAddress $file $defaultAddress
    if ((Read-FsAddress $file) -cne '192.168.0.205') { throw 'reset' }
    $vm=[pscustomobject]@{State='Running'}
    $nic=[pscustomobject]@{Connected=$true;SwitchName='example';IPAddresses=@('fe80::1','10.20.30.40')}
    Confirm-FsConnection '10.20.30.40' $vm @($nic)
    Assert-Rejected { Confirm-FsConnection $defaultAddress $vm @($nic) }
    Assert-Rejected { Confirm-FsConnection '10.20.30.40' $vm @() }
    Assert-Rejected { Confirm-FsConnection '10.20.30.40' $vm @($nic,$nic) }
    $vm.State='Off'
    Assert-Rejected { Confirm-FsConnection '10.20.30.40' $vm @($nic) }
    $vm.State='Running'
    $nic.Connected=$false
    Assert-Rejected { Confirm-FsConnection '10.20.30.40' $vm @($nic) }
    $nic.Connected=$true
    $nic.IPAddresses=@()
    Assert-Rejected { Confirm-FsConnection '10.20.30.40' $vm @($nic) }
    Write-Host 'FsBP address and connection checks passed.'
} finally {
    if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file }
    if (Test-Path -LiteralPath $tmp) { [IO.Directory]::Delete($tmp) }
}
