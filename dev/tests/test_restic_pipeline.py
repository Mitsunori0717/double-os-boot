"""Optional real restic test with a simulated GPT disk, never a physical drive."""
import base64
from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
SRC = HERE.parents[1] / 'console' / 'backup'
sys.path.insert(0, str(HERE))
from test_image_stream import MemoryDisk


LINUX_AMD64_SHA256 = 'c109579d3a1a4d26094bef5400ac5645fceb1043414c05f51b8fb48272001c72'
TEST_PASSWORD = b'disposable-pipeline-password'


def simulated_tpm(action, name, data=''):
    """Independent RSA keys per simulated host. Never loaded by production code."""
    from customer_keys import TpmError
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import padding, rsa
    oaep = padding.OAEP(mgf=padding.MGF1(hashes.SHA256()), algorithm=hashes.SHA256(), label=None)
    folder = Path(os.environ['EDGEBOX_TEST_TPM'])
    if Path(name).name != name:
        raise ValueError('Invalid test key name')
    path = folder / (name + '.pem')
    if action == 'Wrap':
        request = json.loads(data)
        pub = rsa.RSAPublicNumbers(request['e'], int(request['n'], 16)).public_key()
        wrapped = pub.encrypt(base64.b64decode(request['secret'], validate=True), oaep)
        return base64.b64encode(wrapped).decode('ascii')
    if action == 'Create':
        key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        with path.open('xb') as f:
            f.write(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                      serialization.BestAvailableEncryption(TEST_PASSWORD)))
    elif path.is_file():
        key = serialization.load_pem_private_key(path.read_bytes(), TEST_PASSWORD)
    else:
        raise TpmError('No matching key on this simulated host')
    if action == 'Unwrap':
        return base64.b64encode(key.decrypt(base64.b64decode(data, validate=True), oaep)).decode('ascii')
    if action not in ('Create', 'Public'):
        raise ValueError('Unexpected TPM command')
    public = key.public_key().public_numbers()
    return json.dumps(dict(n=format(public.n, 'x'), e=public.e), separators=(',', ':'))


@unittest.skipUnless((os.name == 'nt' or sys.platform == 'linux') and os.environ.get('EDGEBOX_TEST_RESTIC'),
                     'Optional restic 0.20.0 amd64 binary and cryptography')
class PipelineTest(unittest.TestCase):
    def test_encrypted_roundtrip(self):
        self._exercise_pipeline(low_space=False)

    def test_low_space_during_emit_preserves_previous_snapshot(self):
        self._exercise_pipeline(low_space=True)

    def _exercise_pipeline(self, *, low_space):
        with tempfile.TemporaryDirectory() as directory:
            with patch.object(sys, 'path', [str(HERE.parent / 'tools'), *sys.path]):
                import company_recovery
            root = Path(directory).resolve()
            state = root / 'EdgeBoxCustomerBackup'
            (state / 'tool').mkdir(parents=True)
            exe = state / 'tool/restic_0.20.0_windows_amd64.exe'
            shutil.copy(os.environ['EDGEBOX_TEST_RESTIC'], exe)
            company_private = root / 'offline.pem'
            company_public = root / 'company-public.json'
            with patch.object(company_recovery, 'passphrase', return_value=TEST_PASSWORD), redirect_stdout(io.StringIO()):
                company_recovery.generate(company_private, company_public)
            public = json.loads(company_public.read_text(encoding='ascii'))
            (root / 'company-id.txt').write_text(company_recovery.fingerprint(public['n']), encoding='ascii')
            for src in SRC.glob('*.py'):
                shutil.copy(src, root)
            target = root / 'repository.py'
            mock = '''
sys.path.insert(0, r"''' + str(HERE) + '''")
from test_image_stream import MemoryDisk
from test_restic_pipeline import simulated_tpm, LINUX_AMD64_SHA256
from types import SimpleNamespace
sys.path.insert(0, str(Path(__file__).resolve().parent))
import customer_keys
customer_keys.tpm = simulated_tpm
if sys.argv[1] == 'emit' and any(k.upper().startswith('RESTIC_PASSWORD') for k in os.environ):
    raise AssertionError('Source reader inherited restic credentials')
if sys.platform == 'linux':
    BINARY_HASH = LINUX_AMD64_SHA256
mid_capture = False
shutil.disk_usage = lambda path: SimpleNamespace(free=128 * 1024 * MiB)
if sys.argv[1] == 'preflight' and os.environ.get('EDGEBOX_TEST_LOW_SPACE') == 'preflight':
    shutil.disk_usage = lambda path: SimpleNamespace(free=41 * 1024 * MiB)
if sys.argv[1] == 'emit' and os.environ.get('EDGEBOX_TEST_LOW_SPACE') == '1':
    # The mock disk is only 11 MiB. Cross the timed guard while emitting it.
    clock = time.monotonic
    time.monotonic = lambda: clock() + (2 if mid_capture else 0)
    def mock_usage(path):
        free = 39 if mid_capture else 128
        with Path(__file__).with_name('space-checks.txt').open('a', encoding='ascii') as trace:
            print(free, file=trace)
        return SimpleNamespace(free=free * 1024 * MiB)
    shutil.disk_usage = mock_usage
class PhysicalDisk(MemoryDisk):
    def __init__(self, target, **kwargs):
        super().__init__(spare=kwargs.get("destination", False))
        self.data[6*MiB] = int(os.getenv("EDGEBOX_MARKER", "0"))
    def read(self, pos, n):
        global mid_capture
        data = super().read(pos, n)
        if pos <= 6*MiB < pos + n:
            mid_capture = True
        return data
    def __enter__(self):
        return self
    def __exit__(self, *args):
        pass
    def flush(self):
        pass
'''
            target.write_text(target.read_text(encoding='utf8').replace("if __name__ == '__main__':",
                              mock + "\nif __name__ == '__main__':"), encoding='utf8')
            self.assertIn('class PhysicalDisk(MemoryDisk)', target.read_text(encoding='utf8'))
            self.assertLess(MemoryDisk().info['DiskNumber'], 0)
            env = os.environ.copy()
            env.pop('EDGEBOX_TEST_LOW_SPACE', None)
            env.pop('EDGEBOX_WRITE_CONFIRM', None)
            env['LOCALAPPDATA'] = str(root)
            env['RESTIC_PASSWORD'] = 'ignored-environment-value'
            env['EDGEBOX_TEST_TPM'] = str(root / 'original-tpm')
            Path(env['EDGEBOX_TEST_TPM']).mkdir()
            source = dict(MemoryDisk().info, SerialNumber='original', UniqueId='one')
            def encode(obj):
                return base64.b64encode(json.dumps(obj).encode()).decode()
            env['EDGEBOX_SOURCE'] = encode(source)
            def run(*args, fail=False):
                result = subprocess.run([sys.executable, '-I', '-B', target, *args, '--config',
                                         state/'config.json'], env=env, capture_output=True)
                self.assertEqual(result.returncode == 0, not fail, result.stderr)
                return result.stdout.strip().decode()
            run('init', '--repository', root/'repo')
            setting = json.loads((state/'config.json').read_text(encoding='utf8'))
            self.assertEqual(setting['SpacePolicy'], 'Adaptive')
            self.assertEqual(setting['KeyProtection'], 'TPM2-Company-v1')
            self.assertFalse((state / 'repository.key').exists())
            setting['Compression'] = 'max'
            (state/'config.json').write_text(json.dumps(setting), encoding='utf8')
            self.assertEqual(json.loads(run('preflight'))['policy'], 'Adaptive')
            if low_space:
                env['EDGEBOX_TEST_LOW_SPACE'] = 'preflight'
                budget = json.loads(run('preflight', fail=True))
                self.assertLess(budget['available'], budget['required'])
                env.pop('EDGEBOX_TEST_LOW_SPACE')
                previous = run('capture')
                verified = json.loads(run('verify', '--snapshot', previous))
                before = run('list')
                self.assertIn(previous, before)
                self.assertEqual(before.count('added bytes'), 1)
                env['EDGEBOX_MARKER'] = '2'
                env['EDGEBOX_TEST_LOW_SPACE'] = '1'
                env['EDGEBOX_CAPTURE_ID'] = 'this-attempt'
                run('capture', fail=True)
                status = json.loads((state/'progress.json').read_text(encoding='utf8'))
                self.assertEqual(status['stage'], 'space-aborted')
                self.assertEqual(status['captureId'], 'this-attempt')
                self.assertFalse(list(state.glob('captured-*.json')))
                checks = (root/'space-checks.txt').read_text(encoding='ascii').splitlines()
                self.assertEqual(checks[0], '128')
                self.assertIn('39', checks[1:])
                self.assertEqual(run('list'), before)
                self.assertEqual(json.loads(run('verify', '--snapshot', previous)), verified)
                run('check')
                return
            if os.name == 'nt':
                self._windows_backup(root, state, env)
            else:
                run('inspect')
                run('verify', '--snapshot', run('capture'))
            first = json.loads((state/'progress.json').read_text(encoding='utf-8'))['snapshot']
            self.assertEqual(json.loads((state/(first+'.json')).read_text(encoding='utf8'))['compression'], 'max')
            self.assertEqual(json.loads(run('preflight'))['samples'], 1)
            env['EDGEBOX_MARKER'] = '1'
            second = run('capture')
            self.assertNotEqual(first, second)
            env['EDGEBOX_SOURCE'] = encode(dict(source, State='Running'))
            run('capture', fail=True)
            self.assertEqual(run('list').count('added bytes'), 2)
            for sid in (first, second):
                self.assertTrue(json.loads(run('verify', '--snapshot', sid))['payload'])
            spare = dict(source, SerialNumber='spare', UniqueId='two', IsOffline=True)
            env['EDGEBOX_SPARE'] = encode(spare)
            run('restore', '--snapshot', second, fail=True)
            env['EDGEBOX_WRITE_CONFIRM'] = second + ':spare'
            run('restore', '--snapshot', second)
            run('check')

            # Recover a lost local config on the same TPM without contacting the company.
            (state / 'config.json').rename(state / 'previous-config.json')
            reopened = json.loads(run('request', '--repository', root/'repo'))
            self.assertIs(reopened['reopened'], True)
            self.assertEqual(reopened['repository_id'], setting['RepositoryId'])
            self.assertFalse(list(state.glob('*.request.json')))
            self.assertIn(second, run('list'))

            # Copying customer data and configuration cannot unlock another machine.
            env['EDGEBOX_TEST_TPM'] = str(root / 'replacement-tpm')
            Path(env['EDGEBOX_TEST_TPM']).mkdir()
            run('restore', '--snapshot', second, fail=True)
            # Fresh profile with the trusted binary but no previous settings.
            fresh = root / 'replacement'
            env['LOCALAPPDATA'] = str(fresh)
            state = fresh / 'EdgeBoxCustomerBackup'
            (state / 'tool').mkdir(parents=True)
            shutil.copy(exe, state / 'tool' / exe.name)
            envelope = root / 'repo' / 'edgebox-keys.json'
            original = envelope.read_bytes()
            request = json.loads(run('request', '--repository', root/'repo'))
            self.assertEqual(request['repository_id'], setting['RepositoryId'])
            run('list', fail=True)
            response = root / 'response.json'
            with patch.object(company_recovery, 'passphrase', return_value=TEST_PASSWORD), redirect_stdout(io.StringIO()):
                company_recovery.rewrap(company_private, Path(request['request']), request['target_id'],
                                        response, setting['RepositoryId'])
            altered = root / 'altered.json'
            altered.write_text(json.dumps(dict(json.loads(response.read_bytes()), repository_id='0' * 64)))
            run('apply', '--response', altered, fail=True)
            self.assertFalse((state / 'config.json').exists())
            self.assertEqual(json.loads(run('apply', '--response', response))['repository_id'],
                             setting['RepositoryId'])
            run('restore', '--snapshot', second)
            self.assertEqual(envelope.read_bytes(), original)
            self.assertFalse((state / 'repository.key').exists())
            self.assertFalse(list(root.rglob('RecoveryCode.txt')))

    def _windows_backup(self, root, state, env):
        # Run the Windows entry point as a separate process with only dummy VM functions.
        stub = root / 'vm-guard.psm1'
        stub.write_text("""
function Get-BackupTarget($ProjectRoot) {
    [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:EDGEBOX_SOURCE)) | ConvertFrom-Json
}
function Invoke-BackupWindow($ProjectRoot, $Target, $Operation, [switch]$AllowStop) {
    if ($Target.DiskNumber -ne -1 -or $Target.State -ne 'Off') { throw 'Mock source only' }
    & $Operation $Target
}
""", encoding='utf-8-sig')
        cli = root / 'edge-backup.ps1'
        original = (SRC/'edge-backup.ps1').read_text(encoding='utf-8-sig')
        check = 'if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))'
        self.assertEqual(original.count(check), 1)
        cli.write_text(original.replace(check, 'if ($false)'), encoding='utf-8-sig')
        for action in ('Inspect', 'Backup'):
            cmd = ['powershell.exe', '-NoProfile', '-NonInteractive', '-ExecutionPolicy',
                   'Bypass', '-File', cli, '-Action', action, '-Config', state/'config.json']
            result = subprocess.run(cmd, capture_output=True, env=env)
            self.assertEqual(result.returncode, 0, result.stderr)
