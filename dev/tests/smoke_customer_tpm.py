"""Opt-in Windows hardware check. Creates and deletes one unique user TPM key.

Run as the intended backup administrator:
  python -I -B dev/tests/smoke_customer_tpm.py --use-hardware
No repository, disk, VM, or existing keys are used.
"""
import base64
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys


SCRIPT = Path(__file__).resolve().parents[2] / 'console' / 'backup' / 'customer-tpm.ps1'


def main():
    if os.name != 'nt' or sys.argv[1:] != ['--use-hardware']:
        sys.exit('Requires elevated Windows with --use-hardware')
    name = 'EdgeBox-' + secrets.token_hex(16)
    shell = Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'
    command = [str(shell), '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass']

    def invoke(action, line=b'', *, reject=False):
        proc = subprocess.run([*command, '-File', str(SCRIPT), '-Action', action, '-KeyName', name],
                              input=line + b'\n', capture_output=True, timeout=60)
        if reject:
            if proc.returncode == 0 or proc.stdout:
                raise RuntimeError('Expected rejection: ' + action)
            return
        if proc.returncode != 0 or proc.stderr:
            raise RuntimeError('TPM operation failed: ' + action)
        return proc.stdout.strip()

    print('Temporary key:', name)
    public = invoke('Create')
    try:
        if invoke('Public') != public:
            raise RuntimeError('TPM public key changed')
        invoke('Create', reject=True)
        key = json.loads(public)
        if key['e'] != 65537 or not re.fullmatch('[89a-f][0-9a-f]{510}[13579bdf]', key['n']):
            raise RuntimeError('Unexpected public key')
        secret = base64.b64encode(secrets.token_bytes(32))
        request = json.dumps(dict(key, secret=secret.decode('ascii')), separators=(',', ':'))
        wrapped = invoke('Wrap', request.encode('ascii'))
        if not secrets.compare_digest(invoke('Unwrap', wrapped), secret):
            raise RuntimeError('TPM unlock failed')
        damaged = bytearray(base64.b64decode(wrapped, validate=True))
        damaged[-1] ^= 1
        invoke('Unwrap', base64.b64encode(damaged), reject=True)
    finally:
        # The only interpolated value is generated locally and contains no user input.
        cleanup = """
        $ErrorActionPreference = 'Stop'
        $p = [Security.Cryptography.CngProvider]::new('Microsoft Platform Crypto Provider')
        $key = [Security.Cryptography.CngKey]::Open('%s', $p)
        try { $key.Delete() } finally { $key.Dispose() }
        """ % name
        subprocess.run([*command, '-Command', cleanup], timeout=60, check=True)
    print('TPM round trip, duplicate rejection, tamper rejection and cleanup passed')


if __name__ == '__main__':
    main()
