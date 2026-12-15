"""Edge Box migration tests use only ephemeral files and an in-memory GPT."""
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / 'console' / 'backup'), str(HERE)]
import transfer
from test_image_stream import MemoryDisk

SECRET = 'Edge-test!%21-Test#55'
SID = '9' * 64


class TransferTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.home = self.root / 'EdgeBoxBackup'
        self.config = self.home / 'config.json'
        self.target = self.root / 'transfer'
        (self.home / 'tool').mkdir(parents=True)
        # Restoring os.environ via clear/update drops empty variables on Windows.
        # Change only LOCALAPPDATA, retaining Windows case-insensitive environment lookups.
        if 'LOCALAPPDATA' in os.environ:
            self.addCleanup(os.environ.__setitem__, 'LOCALAPPDATA', os.environ['LOCALAPPDATA'])
        else:
            self.addCleanup(os.environ.pop, 'LOCALAPPDATA', None)
        os.environ['LOCALAPPDATA'] = str(self.root)

    def test_password(self):
        with patch.object(sys, 'stdin', io.StringIO()), patch('getpass.getpass') as prompt:
            with self.assertRaises(ValueError):
                transfer.ask_password()
            prompt.assert_not_called()
        console = Mock()
        console.isatty.return_value = True
        with patch.multiple(sys, stdin=console, __stdin__=console, stderr=console):
            for weak in ('A01!', 'A123456789012345', 'no-digits-at-all!', '123456789012345!',
                         '1234567890 abcdef!', '日本語1234567890123Ab!', SECRET + '\n'):
                with patch('getpass.getpass', return_value=weak), self.assertRaises(ValueError):
                    transfer.ask_password()
            with patch('getpass.getpass', side_effect=[SECRET, SECRET + '!']), self.assertRaises(ValueError):
                transfer.ask_password()
            with patch('getpass.getpass', side_effect=[SECRET, SECRET]) as prompt:
                self.assertEqual(transfer.ask_password(), SECRET)
                self.assertEqual(prompt.call_count, 2)

    def test_paths(self):
        for bad in (self.home, self.home / 'backup', self.root, Path('relative'),
                    self.root / '..' / 'transfer'):
            with self.assertRaises(ValueError):
                transfer.checked_paths(self.config, bad)
        with self.assertRaises(ValueError):
            transfer.import_snapshot(self.root / 'other.json', self.target)
        with self.assertRaises(ValueError):
            transfer.import_snapshot(self.config, self.target)
        self.target.mkdir()
        self.config.write_bytes(b'keep')
        with self.assertRaises(ValueError):
            transfer.import_snapshot(self.config, self.target)
        self.assertEqual(self.config.read_bytes(), b'keep')
        self.assertFalse((self.home / 'repository.key').exists())

    def test_exclusive_publication(self):
        key, receipt = self.home / 'repository.key', self.home / 'receipt.json'
        self.config.write_bytes(b'keep')
        with self.assertRaises(FileExistsError):
            transfer.publish([(key, b'test'), (receipt, b'test'), (self.config, b'replace')])
        self.assertFalse(key.exists())
        self.assertFalse(receipt.exists())
        self.assertEqual(self.config.read_bytes(), b'keep')

    def test_missing_acl_protection(self):
        self.target.mkdir()
        with patch.object(transfer, 'require_private_home', side_effect=ValueError('ACL')), \
                patch.object(transfer, 'ask_password') as prompt, self.assertRaisesRegex(ValueError, 'ACL'):
            transfer.import_snapshot(self.config, self.target)
        prompt.assert_not_called()
        self.assertFalse((self.home / 'repository.key').exists())

    @unittest.skipUnless(os.name == 'nt', 'Windows DACL probe')
    def test_simulated_windows_acl(self):
        run = subprocess.run
        for extra in ('', '(A;OICI;FA;;;AU)'):
            def inspect(command, **kwargs):
                # Synthetic directory DACL, with no change to actual file permissions.
                script = """
function Get-Acl($LiteralPath) {
    $id=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $acl=[Security.AccessControl.DirectorySecurity]::new()
    $acl.SetSecurityDescriptorSddlForm("O:BAD:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)(A;OICI;FA;;;$id)@EXTRA@")
    $acl
}
"""
                return run([*command[:-1], script.replace('@EXTRA@', extra) + command[-1]], **kwargs)
            with patch.object(subprocess, 'run', side_effect=inspect):
                if extra:
                    with self.assertRaises(ValueError):
                        transfer.require_private_home(self.home)
                else:
                    transfer.require_private_home(self.home)

    def test_only_one_physical_image(self):
        entry = dict(tags=[transfer.TAG], id=SID)
        repo = Mock()
        for invalid in ([], [entry, entry], [dict(entry, tags=['database'])], [dict(entry, id='a')]):
            repo.run.return_value = json.dumps(invalid)
            with self.assertRaises(ValueError):
                transfer.physical_snapshot(repo)
        repo.run.side_effect = [json.dumps([entry]), '{}\n{"type":"file","path":"/other"}']
        with self.assertRaises(ValueError):
            transfer.physical_snapshot(repo)
        for bad in ('latest', None, 'b' * 63):
            with self.assertRaises(ValueError):
                transfer.snapshot_id(bad)

    def test_mismatch_rejected(self):
        source, dest = Mock(), Mock()
        source.repo = self.root / 'original'
        source.key = self.home / 'repository.key'
        source.key.write_text('sample key', encoding='ascii')
        source.cfg = {'RepositoryId': 'a' * 64}
        dest.identity.return_value = 'b' * 64
        with patch.object(transfer, 'Repository', return_value=source), \
                patch.object(transfer, 'TransferRepository', return_value=dest), \
                patch.object(transfer, 'physical_snapshot', return_value=SID), \
                patch.object(transfer, 'ask_password', return_value=SECRET), \
                patch.object(transfer, 'read_image', side_effect=[{'digest': 'x'}, {'digest': 'y'}]):
            with self.assertRaisesRegex(ValueError, '照合'):
                transfer.export_snapshot(self.config, self.target, SID)
            self.assertNotIn(SECRET, str(dest.run.call_args_list))
            with self.assertRaises(ValueError):
                transfer.export_snapshot(self.config, self.target, SID)
            with self.assertRaises(ValueError):
                transfer.export_snapshot(self.config, source.repo / 'nested', SID)

    @unittest.skipUnless(os.name == 'nt' and os.getenv('EDGEBOX_TEST_RESTIC'), 'Optional Windows restic binary')
    @patch.object(transfer, 'require_private_home')
    def test_real_copy(self, acl_check):
        state = self.root / 'source'
        (state / 'tool').mkdir(parents=True)
        for directory in (state, self.home):
            shutil.copyfile(os.environ['EDGEBOX_TEST_RESTIC'], directory / 'tool' / transfer.BINARY)
        source = transfer.Repository(state / 'config.json', (str(self.root / 'original'), 'Used'))
        disk = MemoryDisk()
        self.assertLess(disk.info['DiskNumber'], 0)

        def store():
            image, _, digest = disk.capture('Used')
            proc = subprocess.run([source.exe, 'backup', '--json', '--stdin', '--tag', transfer.TAG,
                                   '--stdin-filename', transfer.IMAGE], env=source.env, input=image,
                                  capture_output=True, check=True)
            return json.loads(proc.stdout.splitlines()[-1])['snapshot_id'], digest

        first, digest = store()
        disk.data[128] ^= 1
        second, _ = store()
        self.assertNotEqual(first, second)
        with patch.object(transfer, 'ask_password', return_value=SECRET):
            result = transfer.export_snapshot(source.path, self.target, first)
        self.assertEqual(result['digest'], digest)
        self.assertEqual(result['sourceSnapshot'], first)
        self.assertNotEqual(result['repositoryId'], source.cfg['RepositoryId'])
        self.assertFalse((self.home / 'repository.key').exists())
        self.assertNotIn(SECRET, json.dumps(result))
        self.assertEqual(len(json.loads(source.run('snapshots', '--json'))), 2)
        with patch.object(transfer, 'ask_password', return_value=SECRET + 'x'), self.assertRaises(ValueError):
            transfer.import_snapshot(self.config, self.target)
        self.assertFalse(self.config.exists())
        self.assertFalse((self.home / 'repository.key').exists())
        with patch.object(transfer, 'ask_password', return_value=SECRET):
            imported = transfer.import_snapshot(self.config, self.target, result['snapshot'])
        self.assertEqual(imported['digest'], digest)
        self.assertNotIn(SECRET, self.config.read_text(encoding='utf-8'))
        connected = transfer.Repository(self.config)
        connected.check()
        self.assertEqual(transfer.physical_snapshot(connected), result['snapshot'])
        self.assertEqual(transfer.read_image(connected, result['snapshot'])['digest'], digest)
        self.assertNotEqual(source.key.read_bytes(), connected.key.read_bytes())
        self.assertEqual(acl_check.call_count, 3)


if __name__ == '__main__':
    unittest.main()
