"""Only artificial files and an in-memory disk, never Windows physical drives."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / 'console' / 'backup'), str(HERE)]
import bundle_import as reader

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


class CustomerEntryPoint(unittest.TestCase):
    def test_standalone_bundle_import_is_disabled(self):
        tool = Path(__file__).resolve().parents[2] / 'console/backup/bundle_import.py'
        result = subprocess.run([sys.executable, '-I', '-B', tool, '--help'], capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b'Legacy transfer is disabled', result.stderr)


if __name__ == '__main__':
    unittest.main()
