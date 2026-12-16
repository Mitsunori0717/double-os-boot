"""Only artificial files and an in-memory disk, never Windows physical drives."""
from contextlib import nullcontext
import hashlib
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
import bundle_export
import bundle_import as reader
import repository
from test_image_stream import MemoryDisk

SID, ID, DIGEST = ('a' * 64, 'b' * 64, 'd' * 64)


@unittest.skipUnless(os.name == 'nt', 'Windows recovery folders')
class RecoveryFolder(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.kit = self.root / '復旧 100% & SSD'
        (self.kit / 'Physical').mkdir(parents=True)
        (self.kit / 'Physical/config').write_bytes(b'config')
        (self.kit / 'Offline').mkdir()
        (self.kit / 'RecoveryCode.txt').write_bytes(b'never-display-this-value')
        self.exe = self.kit / 'Offline' / reader.BINARY
        self.exe.write_bytes(b'artificial')
        p = patch.object(reader, 'BINARY_HASH', hashlib.sha256(b'artificial').hexdigest())
        p.start()
        self.addCleanup(p.stop)
        self.record = dict(verified=True, snapshot=SID, digest=DIGEST, repositoryId=ID,
                           size=1024, mode='Used', verifiedLocalTime='2026/12/15 22:52:41')
        self.write()

    def write(self, **kw):
        (self.kit / 'Verified.json').write_text(json.dumps(dict(self.record, **kw)), encoding='utf-8-sig')

    def test_preview_legacy_and_nested_physical_no_execution(self):
        self.write(untrusted='do not forward')
        with patch.object(subprocess, 'run') as child:
            info = reader.preview(self.kit / 'Physical')
            self.assertEqual(Path(info['folder']), self.kit)
            self.assertEqual(info['snapshot'], SID)
            self.assertNotIn('untrusted', info)
            self.assertNotIn('never-display', str(info))
            child.assert_not_called()
        for bad in (dict(verified=1), dict(digest='../'), dict(snapshot=SID[:8]), dict(size=True),
                    dict(mode='Database'), dict(repositoryId=ID + ' '), dict(verifiedLocalTime='bad')):
            self.write(**bad)
            with self.assertRaises(ValueError):
                reader.preview(self.kit)

    def test_reject_tool_or_receipt_changes_before_workspace(self):
        with patch.object(reader, '_workspace') as work:
            for bad in ((ID, SID, 'f' * 64), (ID, DIGEST, DIGEST), (SID, SID, DIGEST)):
                with self.assertRaises(ValueError):
                    reader.stage(self.kit, *bad)
            self.exe.write_bytes(b'changed')
            with self.assertRaises(ValueError):
                reader.stage(self.kit, ID, SID, DIGEST)
            work.assert_not_called()

    def test_no_missing_parts(self):
        for part in ('Verified.json', 'RecoveryCode.txt', 'Offline', 'Physical/config'):
            path = self.kit / part
            temp = path.with_name('missing')
            path.rename(temp)
            with self.assertRaises((ValueError, OSError)):
                reader.preview(self.kit)
            temp.rename(path)

    @unittest.skipUnless(os.getenv('EDGEBOX_TEST_RESTIC'), 'Optional verified restic fixture')
    def test_independent_copy_after_move_then_restore_to_memory(self):
        # Exercise both command paths after removing all dependency on the old repository.
        appdata = os.environ.get('LOCALAPPDATA')
        if appdata:
            self.addCleanup(os.environ.__setitem__, 'LOCALAPPDATA', appdata)
        else:
            self.addCleanup(os.environ.pop, 'LOCALAPPDATA', None)
        os.environ['LOCALAPPDATA'] = str(self.root)
        home = self.root / 'EdgeBoxBackup'
        (home / 'tool').mkdir(parents=True)
        shutil.copyfile(os.environ['EDGEBOX_TEST_RESTIC'], home / 'tool' / repository.BINARY)
        src = repository.Repository(home / 'config.json', (str(self.root / 'source'), 'Used'))
        disk = MemoryDisk()
        disk.info.update(SerialNumber='fake-original', UniqueId='fake-id')
        image, reports, digest = disk.capture('Used')
        proc = subprocess.run([src.exe, 'backup', '--json', '--stdin', '--tag', repository.TAG,
                               '--stdin-filename', repository.IMAGE], env=src.env, input=image,
                              capture_output=True, check=True)
        sid = json.loads(proc.stdout.splitlines()[-1])['snapshot_id']
        receipt = dict(reports[-1], snapshot=sid, mode='Used', verified=True,
                       repositoryId=src.cfg['RepositoryId'])
        (home / (sid + '.json')).write_text(json.dumps(receipt), encoding='utf8')
        out = self.root / 'out'
        record = bundle_export.create(src.path, sid, out)
        src.repo.rename(self.root / 'unavailable')
        orig = src.key.read_bytes(), src.path.read_bytes()
        moved = self.root / '移動先 100% & SSD'
        out.rename(moved)
        copied = record['snapshot']
        with patch.object(reader, 'BINARY_HASH', repository.BINARY_HASH):
            args = (moved, record['repositoryId'], copied, digest)
            result = reader.stage(*args)
            self.assertEqual(reader.stage(*args), result)
        repo = repository.Repository(result['config'])
        self.assertEqual(repo.key, moved / 'RecoveryCode.txt')
        self.assertFalse((repo.home / 'repository.key').exists())
        self.assertEqual(repo.verify(copied)['digest'], digest)
        self.assertEqual(orig, (src.key.read_bytes(), src.path.read_bytes()))
        self.assertNotEqual(repo.home, home)
        self.assertIn('restore.cmd', [p.name for p in moved.iterdir()])
        # A forged manifest cannot reach the first write, even after successful staging.
        repo.cfg['FolderImage']['digest'] = '0' * 64
        with patch.object(repository, 'PhysicalDisk') as physical, self.assertRaises(ValueError):
            repo.restore(copied, {})
        physical.assert_not_called()
        repo.cfg['FolderImage']['digest'] = digest
        spare = MemoryDisk(spare=True)
        spare.flush = Mock()
        target = dict(IsOffline=True, Size=disk.size, LogicalSectorSize=disk.sector, Number=-2,
                      SerialNumber='fake-spare', UniqueId='fake-new')
        # Restoring the entire Windows environment drops empty Git configuration values.
        key = 'EDGEBOX_WRITE_CONFIRM'
        if key in os.environ:
            self.addCleanup(os.environ.__setitem__, key, os.environ[key])
        else:
            self.addCleanup(os.environ.pop, key, None)
        os.environ[key] = copied + ':fake-spare'
        with patch.object(repository, 'PhysicalDisk', return_value=nullcontext(spare)):
            repo.restore(copied, target)
        self.assertGreater(spare.writes, 0)
        spare.flush.assert_called_once()
        done = json.loads((repo.home / 'restored.json').read_text(encoding='utf8'))
        self.assertEqual(done['digest'], digest)
        self.assertEqual(done['spare'], target)


if __name__ == '__main__':
    unittest.main()
