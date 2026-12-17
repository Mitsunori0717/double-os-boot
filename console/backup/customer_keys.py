"""TPM-only customer key custody. Private company keys never enter this module."""
import base64
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import uuid

from disk_io import require

BASE = Path(__file__).resolve().parent
PROTECTION = 'TPM2-Company-v1'
ENVELOPE = 'edgebox-keys.json'
PENDING = 'pending-device.json'
CORE = {'version', 'repository_id', 'company_id', 'company_wrap', 'binding'}
DEVICE = {'target', 'key_name', 'device_wrap'}


def _unique(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), 'Duplicate JSON key')
    return obj


def read(path):
    require(path.is_file() and not path.is_symlink(), 'Missing or unsafe key metadata')
    with path.open('rb') as f:
        data = f.read(16385)
    require(len(data) <= 16384, 'Unexpected key metadata size')
    obj = json.loads(data.decode('utf-8-sig'), object_pairs_hook=_unique)
    require(isinstance(obj, dict), 'Invalid key metadata')
    return obj


def _hex(value, length=64):
    return isinstance(value, str) and len(value) == length and re.fullmatch('[0-9a-f]+', value)


def _public(obj, size):
    require(isinstance(obj, dict) and obj.keys() == {'n', 'e'} and
            type(obj['e']) is int and obj['e'] == 65537 and _hex(obj['n'], size) and
            obj['n'][0] in '89abcdef' and obj['n'][-1] in '13579bdf', 'Invalid RSA public key')
    return obj


def fingerprint(public):
    return hashlib.sha256(bytes.fromhex(public['n'])).hexdigest()


def company():
    public = _public(read(BASE / 'company-public.json'), 768)
    pin = (BASE / 'company-id.txt').read_text(encoding='ascii').strip()
    require(fingerprint(public) == pin, 'Company public key does not match this distribution')
    return public


def _decode(value, size):
    require(isinstance(value, str), 'Invalid encoded data')
    data = base64.b64decode(value, validate=True)
    require(len(data) == size and base64.b64encode(data).decode('ascii') == value,
            'Unexpected encoded data length or format')
    return data


def _name(name):
    require(isinstance(name, str) and re.fullmatch('EdgeBox-[0-9a-f]{32}', name), 'Invalid TPM key name')
    return name


class TpmError(RuntimeError):
    pass


def tpm(action, name, data=''):
    require(os.name == 'nt', 'Windows with TPM 2.0 is required')
    shell = Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'
    # Never put a password on a command line, in a file, or in the environment.
    cmd = [shell, '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
           BASE / 'customer-tpm.ps1', '-Action', action, '-KeyName', _name(name)]
    result = subprocess.run(cmd, input=(data + '\n').encode('ascii'), capture_output=True, timeout=120)
    if result.returncode:
        raise TpmError('TPM ' + action + ' failed. Check TPM 2.0, OAEP-SHA256 and the Windows account.')
    return result.stdout.decode('ascii').strip()


def _wrap(name, public, secret):
    body = dict(n=public['n'], e=public['e'], secret=base64.b64encode(secret).decode('ascii'))
    wrapped = tpm('Wrap', name, json.dumps(body, separators=(',', ':')))
    _decode(wrapped, len(public['n']) // 2)
    return wrapped


def _keypair():
    name = 'EdgeBox-' + uuid.uuid4().hex
    public = _public(json.loads(tpm('Create', name)), 512)
    # Exercise the persistent key, including OAEP support, before taking any backup.
    probe = secrets.token_bytes(32)
    test = _wrap(name, public, probe)
    require(hmac.compare_digest(_unwrap(name, public, test), probe), 'TPM key self-test failed')
    return name, public


def _unwrap(name, public, wrapped):
    require(_public(json.loads(tpm('Public', _name(name))), 512) == public, 'Another TPM key is active')
    _decode(wrapped, 256)
    return _decode(tpm('Unwrap', name, wrapped), 32)


def _binding(secret, meta):
    data = (b'EdgeBox-TPM2-Company-v1\x00' + bytes.fromhex(meta['repository_id']) +
            bytes.fromhex(meta['company_id']) + _decode(meta['company_wrap'], 384))
    return hmac.new(secret, data, 'sha256').hexdigest()


def provision():
    public = company()
    name, target = _keypair()
    secret = secrets.token_bytes(32)
    meta = dict(version=1, company_id=fingerprint(public), company_wrap=_wrap(name, public, secret),
                key_name=name, target=target, device_wrap=_wrap(name, target, secret))
    return meta, secret


def finish(meta, secret, repository_id):
    require(_hex(repository_id), 'Invalid repository ID')
    meta['repository_id'] = repository_id
    meta['binding'] = _binding(secret, meta)
    require(hmac.compare_digest(unlock(meta), secret), 'TPM verification failed')
    return meta


def validate(meta):
    require(meta.keys() == CORE | DEVICE and type(meta['version']) is int and meta['version'] == 1 and
            _hex(meta['repository_id']) and _hex(meta['binding']) and
            meta['company_id'] == fingerprint(company()), 'Wrong company or key metadata')
    _decode(meta['company_wrap'], 384)
    _public(meta['target'], 512)
    _name(meta['key_name'])
    _decode(meta['device_wrap'], 256)
    return meta


def unlock(meta):
    validate(meta)
    secret = _unwrap(meta['key_name'], meta['target'], meta['device_wrap'])
    require(hmac.compare_digest(meta['binding'], _binding(secret, meta)),
            'Repository and company recovery key binding mismatch')
    return secret


def request(meta):
    name, public = _keypair()
    return dict({k: meta[k] for k in CORE}, key_name=name, target=public)


def accept(meta, pending, response):
    validate(response)
    require({k: response[k] for k in CORE} == {k: meta[k] for k in CORE} and
            {k: v for k, v in response.items() if k != 'device_wrap'} == pending,
            'Response does not match the local request and repository')
    # The original media stays untouched. This machine keeps just its wrapped copy.
    return {k: response[k] for k in DEVICE}, unlock(response)
