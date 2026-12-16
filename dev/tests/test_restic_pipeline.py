"""Optional real restic test with a simulated GPT disk, never a physical drive."""
import base64
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
SRC = HERE.parents[1] / 'console' / 'backup'
sys.path.insert(0, str(HERE))
from test_image_stream import MemoryDisk


@unittest.skipUnless(os.name == 'nt' and os.environ.get('EDGEBOX_TEST_RESTIC'), 'Optional Windows restic binary')
class PipelineTest(unittest.TestCase):
    def test_encrypted_roundtrip(self):
        self._exercise_pipeline(low_space=False)

    def test_low_space_during_emit_preserves_previous_snapshot(self):
        self._exercise_pipeline(low_space=True)

    def _exercise_pipeline(self, *, low_space):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            state = root / 'state'
            (state / 'tool').mkdir(parents=True)
            shutil.copyfile(os.environ['EDGEBOX_TEST_RESTIC'], state / 'tool/restic_0.20.0_windows_amd64.exe')
            for src in SRC.glob('*.py'):
                shutil.copy(src, root)
            target = root / 'repository.py'
            mock = '''
sys.path.insert(0, r"''' + str(HERE) + '''")
from test_image_stream import MemoryDisk
mid_capture = False
if sys.argv[1] == 'preflight' and os.environ.get('EDGEBOX_TEST_LOW_SPACE') == 'preflight':
    from types import SimpleNamespace
    shutil.disk_usage = lambda path: SimpleNamespace(free=41 * 1024 * MiB)
if sys.argv[1] == 'emit' and os.environ.get('EDGEBOX_TEST_LOW_SPACE') == '1':
    from types import SimpleNamespace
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
