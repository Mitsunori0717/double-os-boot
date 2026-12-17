#requires -Version 5.1
# Internal subprocess. stdout is a private pipe to the backup worker, never the host UI.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Create', 'Public', 'Wrap', 'Unwrap')][string]$Action,
    [Parameter(Mandatory)][string]$KeyName
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version Latest
$key = $rsa = $secret = $encoded = $outputBytes = $null
$stage = 'invalid arguments or stream redirection'
try {
    if ($KeyName -cnotmatch '\AEdgeBox-[0-9a-f]{32}\z' -or ![Console]::IsOutputRedirected) {
        throw 'Invalid request'
    }
    if (($Action -eq 'Unwrap' -or $Action -eq 'Wrap') -and ![Console]::IsInputRedirected) {
        throw 'Missing input pipe'
    }
    if ($Action -eq 'Wrap') {
        # This only uses public parameters. Reject unexpected JSON without routing
        # a secret through ConvertFrom-Json or another potentially logged cmdlet.
        $stage = 'invalid public key or RSA-OAEP-SHA256 encryption failure'
        $field = '(?:"n": *"(?<n>[89a-f](?:[0-9a-f]{510}|[0-9a-f]{766})[13579bdf])"|"e": *(?<e>65537)|"secret": *"(?<s>[a-zA-Z0-9+/]{43}=)")'
        $parts = [regex]::Match([Console]::ReadLine(), '\A\{' + $field + '(?:, *' + $field + '){2}\}\z')
        if (!$parts.Success -or !$parts.Groups['n'].Success -or !$parts.Groups['e'].Success -or !$parts.Groups['s'].Success) {
            throw 'Invalid request'
        }
        $hex = $parts.Groups['n'].Value
        $modulus = [byte[]]::new($hex.Length / 2)
        for ($i=0; $i -lt $modulus.Length; $i++) {
            $modulus[$i] = [Convert]::ToByte($hex.Substring(2*$i, 2), 16)
        }
        $recipient = [Security.Cryptography.RSAParameters]::new()
        $recipient.Modulus = $modulus
        $recipient.Exponent = [byte[]]@(1, 0, 1)
        $rsa = [Security.Cryptography.RSACng]::new()
        $rsa.ImportParameters($recipient)
        $secret = [Convert]::FromBase64String($parts.Groups['s'].Value)
        $wrapped = $rsa.Encrypt($secret, [Security.Cryptography.RSAEncryptionPadding]::OaepSHA256)
        [Console]::Out.WriteLine([Convert]::ToBase64String($wrapped))
        exit 0
    }
    if ($Action -eq 'Unwrap') {
        $line = [Console]::ReadLine()
        if ($line -cnotmatch '\A[A-Za-z0-9+/]{342}==\z') { throw 'Invalid ciphertext' }
        $cipher = [Convert]::FromBase64String($line)
        if ([Convert]::ToBase64String($cipher) -cne $line) { throw 'Invalid ciphertext' }
    }

    $stage = 'a ready, enabled TPM 2.0 and administrative permissions are required'
    $tpm = Get-Tpm -ErrorAction Stop
    $device = @(Get-CimInstance -Namespace 'root\CIMV2\Security\MicrosoftTpm' -ClassName Win32_Tpm)
    if (!$tpm.TpmPresent -or !$tpm.TpmReady -or !$tpm.TpmEnabled -or $tpm.LockedOut -or
        $device.Count -ne 1 -or $device[0].SpecVersion -notmatch '\A2\.0(?:,|\z)') {
        throw 'TPM not available'
    }

    $provider = [Security.Cryptography.CngProvider]::new('Microsoft Platform Crypto Provider')
    $options = [Security.Cryptography.CngKeyOpenOptions]::Silent
    if ($Action -eq 'Create') {
        $stage = 'cannot create a new TPM encryption key in the current user profile'
        if ([Security.Cryptography.CngKey]::Exists($KeyName, $provider, $options)) {
            throw 'Key already exists'
        }
        $params = [Security.Cryptography.CngKeyCreationParameters]::new()
        $params.Provider = $provider
        # User key. No MachineKey, OverwriteExistingKey, or export flags.
        $none = [Security.Cryptography.CngPropertyOptions]::None
        $params.Parameters.Add([Security.Cryptography.CngProperty]::new(
            'Length', [BitConverter]::GetBytes([int]2048), $none))
        # ncrypt.h: NCRYPT_PCP_ENCRYPTION_KEY (2), distinct from generic CNG usage flags.
        $params.Parameters.Add([Security.Cryptography.CngProperty]::new(
            'PCP_KEY_USAGE_POLICY', [BitConverter]::GetBytes([int]2), $none))
        $key = [Security.Cryptography.CngKey]::Create([Security.Cryptography.CngAlgorithm]::Rsa, $KeyName, $params)
    } else {
        $stage = 'cannot open the TPM key under this Windows account'
        $key = [Security.Cryptography.CngKey]::Open($KeyName, $provider, $options)
    }
    $stage = 'the key does not meet the TPM encryption policy'
    $usage = $key.GetProperty('PCP_KEY_USAGE_POLICY', [Security.Cryptography.CngPropertyOptions]::None).GetValue()
    if ($key.Provider.Provider -cne $provider.Provider -or $key.IsMachineKey -or $key.IsEphemeral -or
        $key.KeyName -cne $KeyName -or $key.Algorithm.Algorithm -cne 'RSA' -or $key.KeySize -ne 2048 -or
        $key.ExportPolicy -ne [Security.Cryptography.CngExportPolicies]::None -or
        $usage.Length -ne 4 -or [BitConverter]::ToUInt32($usage, 0) -ne 2) {
        throw 'Unexpected key properties'
    }
    $rsa = [Security.Cryptography.RSACng]::new($key)
    $pub = $rsa.ExportParameters($false)
    if ($pub.Modulus.Length -ne 256 -or [BitConverter]::ToString($pub.Exponent) -cne '01-00-01') {
        throw 'Unexpected public parameters'
    }
    if ($Action -eq 'Unwrap') {
        $stage = 'TPM RSA-OAEP-SHA256 decryption failed'
        $secret = $rsa.Decrypt($cipher, [Security.Cryptography.RSAEncryptionPadding]::OaepSHA256)
        if ($secret.Length -ne 32) { throw 'Unexpected secret length' }
        # Bypass the PowerShell pipeline/transcript. Keep the secret in mutable buffers.
        $encoded = [char[]]::new(45)
        $null = [Convert]::ToBase64CharArray($secret, 0, 32, $encoded, 0)
        $encoded[44] = [char]10
        $outputBytes = [Text.Encoding]::ASCII.GetBytes($encoded)
        $stdout = [Console]::OpenStandardOutput()
        $stdout.Write($outputBytes, 0, $outputBytes.Length)
        $stdout.Flush()
    } else {
        $n = [BitConverter]::ToString($pub.Modulus).Replace('-', '').ToLowerInvariant()
        [Console]::WriteLine('{"n":"' + $n + '","e":65537}')
    }
} catch {
    # Never render raw exceptions from a crypto operation or the input data.
    [Console]::Error.WriteLine('Edge Box TPM: ' + $stage + '.')
    exit 1
} finally {
    if ($null -ne $secret) { [Array]::Clear($secret, 0, $secret.Length) }
    if ($null -ne $encoded) { [Array]::Clear($encoded, 0, $encoded.Length) }
    if ($null -ne $outputBytes) { [Array]::Clear($outputBytes, 0, $outputBytes.Length) }
    if ($null -ne $rsa) { $rsa.Dispose() }
    if ($null -ne $key) { $key.Dispose() }
}
exit 0
