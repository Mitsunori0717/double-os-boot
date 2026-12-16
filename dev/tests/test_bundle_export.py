"""Synthetic GPT, isolated temporary folders and mocked restic. Never open a device."""
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / 'console' / 'backup'), str(HERE)]
import bundle_export as bundle
from test_image_stream import MemoryDisk

SID, COPY = 'a' * 64, 'b' * 64
ORIGINAL, DESTINATION = 'c' * 64, 'd' * 64


def row(sid=SID, **changes):
    return dict(dict(id=sid, tags=[bundle.TAG], paths=['/' + bundle.IMAGE],
                     time='2026-02-01T01:00:00+09:00'), **changes)


class BundleTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        disk = MemoryDisk()
        cls.size = disk.size
        cls.image, _, cls.digest = disk.capture('Used')

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.target = self.root / '移行 セット'
        self.home = self.root / 'account'
        self.home.mkdir()
        self.config = self.home / 'config.json'
        self.src = Mock(home=self.home, repo=self.root / 'repository',
                        cfg={'RepositoryId': ORIGINAL}, key=self.home / 'repository.key',
                        exe=self.home / 'mock-tool')
        self.src.repo.mkdir()
        self.src.key.write_bytes(b'original key\n')
        self.src.exe.write_bytes(b'synthetic executable')
        self.dst = Mock()
        self.dst.identity.return_value = DESTINATION
        self.src.dump.side_effect = lambda sid: io.BytesIO(self.image)
        self.dst.dump.side_effect = self.read_copy
        self.src.run.side_effect = lambda *args: self.run_restic(SID, *args)
        self.dst.run.side_effect = lambda *args: self.run_restic(COPY, *args)
        self.save_receipt()
        self.patch('Repository', return_value=self.src)
        self.patch('TransferRepository', side_effect=self.destination)
        self.patch('BINARY_HASH', hashlib.sha256(self.src.exe.read_bytes()).hexdigest())
        self.patch('_local_parent')
        self.patch('_no_reparse')
        self.patch('_private_directory', side_effect=lambda folder: folder.mkdir())
        self.check = self.patch('_check_folder')

    def patch(self, name, *args, **kwargs):
        p = patch.object(bundle, name, *args, **kwargs)
        self.addCleanup(p.stop)
        return p.start()

    def save_receipt(self, sid=SID, **extra):
        data = dict(snapshot=sid, verified=True, mode='Used', total=self.size, stored=42,
                    digest=self.digest, repositoryId=ORIGINAL)
        data.update(extra)
        (self.home / (sid + '.json')).write_text(json.dumps(data), encoding='utf8')

    def run_restic(self, sid, *args):
        self.assertFalse((self.target / 'Verified.json').exists())
        self.assertFalse((self.target / 'restore.cmd').exists())
        if args[0] == 'snapshots':
            return json.dumps([row(sid)])
        if args[0] == 'ls':
            return '{}\n' + json.dumps(dict(type='file', path='/' + bundle.IMAGE))
        if args[0] == 'copy':
            self.assertEqual(args, ('copy', '--from-repo', str(self.src.repo),
                                    '--from-password-file', str(self.src.key), SID))
            (self.target / 'Physical' / 'synthetic').write_bytes(b'test')
        else:
            self.assertEqual(args, ('init', '--repository-version', '2'))

    def destination(self, home, target, password):
        self.assertEqual(home, self.home)
        self.assertEqual(target, self.target / 'Physical')
        self.dst.env = {'RESTIC_PASSWORD': password}
        return self.dst

    def read_copy(self, sid):
        self.assertEqual(sid, COPY)
        self.assertEqual(self.dst.exe, self.target / 'Offline' / bundle.BINARY)
        self.assertNotIn('RESTIC_PASSWORD', self.dst.env)
        self.assertEqual(self.dst.env['RESTIC_PASSWORD_FILE'], str(self.target / 'RecoveryCode.txt'))
        self.assertTrue((self.target / 'RecoveryCode.txt').is_file())
        return io.BytesIO(self.image)

    def cli(self, action, *args):
        with patch.object(sys, 'argv', ['bundle_export.py', action, '--config', str(self.config), *args]), \
                patch.object(sys, 'stdout', io.StringIO()) as out, \
                patch.object(sys, 'stderr', io.StringIO()) as err:
            bundle.main()
            self.assertEqual(err.getvalue(), '')
            return json.loads(out.getvalue())

    def test_only_verified_physical_snapshots_in_this_repository(self):
        entries = [row(), row(COPY, paths=[r'C:\edgebox.ebk'], time='2026-01-31T17:00:00Z')]
        self.save_receipt(COPY, mode='Full', stored=0)
        for number, bad in enumerate((dict(verified=1), dict(verified=False), dict(snapshot='bad'),
                                      dict(mode='Databases'), dict(repositoryId=DESTINATION),
                                      dict(total=-1), dict(digest='short'), dict(stored='bad'))):
            sid = str(number) * 64
            self.save_receipt(sid, **bad)
            entries.append(row(sid))
        self.save_receipt(ORIGINAL)  # A receipt without a snapshot is insufficient.
        entries.extend([row('8' * 64), row('latest'), row(ORIGINAL, paths=['/other']),
                        row(ORIGINAL, paths=[r'D:\secret\edgebox.ebk']),
                        row(ORIGINAL, paths=[r'C:\edgebox.ebk', '/extra']),
                        row(ORIGINAL, tags=['db'])])
        self.src.run.side_effect = None
        self.src.run.return_value = json.dumps(entries)
        records = self.cli('list')
        self.assertEqual([x['snapshot'] for x in records], [COPY, SID])
        self.assertEqual(records[0], dict(snapshot=COPY, mode='Full', size=self.size, stored=0,
                                          utc='2026-01-31T17:00:00+00:00'))
        self.src.check.assert_called_once_with()
        self.src.dump.assert_not_called()

    def test_complete_bundle_and_report(self):
        result = self.cli('create', '--snapshot', SID, '--folder', str(self.target))
        self.assertEqual({p.name for p in self.target.iterdir()},
                         {'Offline', 'Physical', 'RecoveryCode.txt', 'はじめに.txt', 'restore.cmd', 'Verified.json'})
        self.assertEqual(result, json.loads((self.target / 'Verified.json').read_bytes()))
        self.assertIs(result['verified'], True)
        self.assertEqual((result['snapshot'], result['sourceSnapshot'], result['repositoryId']),
                         (COPY, SID, DESTINATION))
        self.assertEqual((result['size'], result['mode'], result['digest']), (self.size, 'Used', self.digest))
        self.assertTrue(result['verifiedLocalTime'])
        self.assertEqual((self.target / 'Offline' / bundle.BINARY).read_bytes(), self.src.exe.read_bytes())
        for dst, src in [('restore.cmd', 'restore-folder.cmd'), ('はじめに.txt', 'restore-guide.txt')]:
            self.assertEqual((self.target / dst).read_bytes(), (bundle.BASE / src).read_bytes())
        code = (self.target / 'RecoveryCode.txt').read_text('ascii').rstrip('\n')
        self.assertRegex(code, r'^[A-Za-z0-9_-]{48}$')
        for group in ('[a-z]', '[A-Z]', '[0-9]', '[-_]'):
            self.assertRegex(code, group)
        self.assertNotIn(code, json.dumps(result))
        self.assertNotIn(code, str(self.dst.run.call_args_list))
        self.assertNotEqual(code, self.src.key.read_text('ascii').strip())
        self.src.dump.assert_called_once_with(SID)
        self.dst.dump.assert_called_once_with(COPY)
        self.assertEqual(self.check.call_count, 2)

    def test_ineligible_or_existing_target_not_changed(self):
        self.target.mkdir()
        marker = self.target / 'restore.cmd'
        marker.write_bytes(b'keep')
        for folder in (self.target, self.src.repo / 'nested', self.home / 'nested', self.root):
            with self.assertRaises(ValueError):
                bundle.create(self.config, SID, folder)
        self.assertEqual(marker.read_bytes(), b'keep')
        self.save_receipt(verified=False)
        for sid in (SID, 'latest', '../bad'):
            with self.assertRaises(ValueError):
                bundle.create(self.config, sid, self.root / 'new')
        self.assertFalse((self.root / 'new').exists())
        self.dst.run.assert_not_called()

    def test_incomplete_bundles_never_published(self):
        for issue in ('copy', 'acl', 'digest', 'truncated', 'identity', 'tool'):
            with self.subTest(issue=issue):
                self.target = self.root / issue
                self.save_receipt(digest='f' * 64 if issue == 'digest' else self.digest)
                self.dst.run.side_effect = OSError('copy') if issue == 'copy' else lambda *a: self.run_restic(COPY, *a)
                self.check.side_effect = ValueError('ACL') if issue == 'acl' else None
                self.dst.identity.return_value = ORIGINAL if issue == 'identity' else DESTINATION
                self.dst.dump.side_effect = (lambda sid: io.BytesIO(self.image[:-1])) if issue == 'truncated' else self.read_copy
                if issue == 'tool':
                    self.src.exe.write_bytes(b'changed')
                with self.assertRaises((OSError, ValueError)):
                    bundle.create(self.config, SID, self.target)
                self.assertTrue(self.target.is_dir())
                self.assertFalse((self.target / 'Verified.json').exists())
                self.assertFalse((self.target / 'restore.cmd').exists())

    def test_late_collision_rolls_back_receipt_only(self):
        marker = self.target / 'restore.cmd'
        def collision(folder):
            if (folder / 'RecoveryCode.txt').exists():
                marker.write_bytes(b'keep')

        self.check.side_effect = collision
        with self.assertRaises(FileExistsError):
            bundle.create(self.config, SID, self.target)
        self.assertEqual(marker.read_bytes(), b'keep')
        self.assertFalse((self.target / 'Verified.json').exists())
        self.assertTrue((self.target / 'Physical' / 'synthetic').is_file())


@unittest.skipUnless(os.name == 'nt', 'Windows NTFS validation')
class BundleWindowsTest(unittest.TestCase):
    def test_exclusive_ntfs_acl_and_reparse_guard(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            folder = root / '移行セット'
            bundle._local_parent(folder)
            bundle._private_directory(folder)
            with self.assertRaises(OSError):
                bundle._private_directory(folder)
            for bad in (Path('relative'), Path(r'\\server\share\dest'), Path(r'\\?\C:\target'),
                        root / '..' / 'target', root / 'CON', root / 'folder.'):
                with self.assertRaises(ValueError):
                    bundle._local_parent(bad)
            with patch.object(Path, 'lstat', return_value=Mock(st_mode=stat.S_IFDIR,
                                                              st_file_attributes=stat.FILE_ATTRIBUTE_REPARSE_POINT)):
                with self.assertRaises(ValueError):
                    bundle._local_parent(root / 'new')

    @unittest.skipUnless(os.getenv('EDGEBOX_TEST_RESTIC'), 'Optional verified restic fixture')
    def test_real_copy_of_memory_image(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            home = root / 'state'
            (home / 'tool').mkdir(parents=True)
            shutil.copyfile(os.environ['EDGEBOX_TEST_RESTIC'], home / 'tool' / bundle.BINARY)
            source = bundle.Repository(home / 'config.json', (str(root / 'source'), 'Used'))
            disk = MemoryDisk()
            self.assertLess(disk.info['DiskNumber'], 0)
            image, reports, digest = disk.capture('Used')
            proc = subprocess.run([source.exe, 'backup', '--json', '--stdin', '--tag', bundle.TAG,
                                   '--stdin-filename', bundle.IMAGE], env=source.env, input=image,
                                  capture_output=True, check=True)
            summary = json.loads(proc.stdout.splitlines()[-1])
            sid = summary['snapshot_id']
            receipt = dict(reports[-1], snapshot=sid, mode='Used', verified=True,
                           repositoryId=source.cfg['RepositoryId'], stored=summary['data_added_packed'])
            (home / (sid + '.json')).write_text(json.dumps(receipt), encoding='utf8')
            self.assertEqual([r['snapshot'] for r in bundle.list_snapshots(source.path)], [sid])
            result = bundle.create(source.path, sid, root / 'bundle')
            self.assertEqual(result['digest'], digest)
            self.assertNotEqual(result['repositoryId'], source.cfg['RepositoryId'])
            self.assertNotEqual((root / 'bundle' / 'RecoveryCode.txt').read_bytes(), source.key.read_bytes())
            self.assertEqual(bundle.physical_snapshot(source), sid)


if __name__ == '__main__':
    unittest.main()
