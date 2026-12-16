"""Test the FIT transport and Windows restore gate with memory-only destinations."""
from contextlib import nullcontext
from io import BytesIO
import json
import os
from pathlib import Path
import secrets
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / 'console' / 'backup'), str(HERE)]
import fit_host as fit
import repository
from test_fit_image import fixture, resize, Spare, MiB


def frame(size, start, data):
    wire = BytesIO()
    tx = fit.Transfer(wire, size)
    tx.send(start, data)
    tx.send(size, b'')
    return wire.getvalue() + tx.digest.digest()


class ProtocolTests(unittest.TestCase):
    def test_framing_and_invalid_transfers(self):
        good = frame(2**42, 2**41, b'ok')
        cache = Mock()
        fit.Transfer(BytesIO(good), 2**42).receive(cache)
        cache.write.assert_called_once_with(2**41, b'ok')
        for broken in (good[:-1], good + b'!', good[:13], good[0:12] + b'xx' + good[14:],
                       fit.RECORD.pack(2**42, 1) + b'z', fit.RECORD.pack(0, 4 * MiB + 1),
                       good[:14] * 2 + good[14:]):
            with self.assertRaises(ValueError):
                fit.Transfer(BytesIO(broken), 2**42).receive(Mock())

    def test_header_replay_and_invalid_headers(self):
        valid = fit.MAGIC + b'\x02\0\0\0{}test'
        reader = fit.HeaderReader(BytesIO(valid))
        self.assertEqual(reader.header, {})
        self.assertEqual(reader.read(2) + reader.read(100), valid)
        for bad in (b'wrong', valid[:-6], fit.MAGIC + bytes([255]) * 4):
            with self.assertRaises(ValueError):
                fit.HeaderReader(BytesIO(bad))


@unittest.skipUnless(os.name == 'nt', 'Windows DPAPI required')
class RestoreTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.sid = 'b' * 64
        for k, v in [('EDGEBOX_FIT_TOKEN', secrets.token_hex(32)),
                     ('EDGEBOX_WRITE_CONFIRM', self.sid + ':NEW')]:
            if k in os.environ:
                self.addCleanup(os.environ.__setitem__, k, os.environ[k])
            else:
                self.addCleanup(os.environ.pop, k, None)
            os.environ[k] = v
        self.repo = object.__new__(repository.Repository)
        self.repo.home = Path(temp.name)
        self.path = fit.scratch(self.repo.home)[0]
        src = fixture()
        src.info.update(SerialNumber='OLD', UniqueId='OLD-ID')
        image, _, digest = src.capture('Used')
        self.repo.dump = lambda sid: BytesIO(image)
        self.repo.check, self.repo.report = Mock(), Mock()
        self.repo.cfg = dict(Mode='Used', FolderImage=dict(size=src.size, snapshot=self.sid, digest=digest))
        self.target = dict(Number=-1, IsOffline=True, Ready=True, SerialNumber='NEW',
                           UniqueId='NEW-ID', LogicalSectorSize=512, Size=src.size + MiB)
        head = fit.HeaderReader(BytesIO(image)).header
        info = fit.geometry(dict(header=head), self.target['Size'])
        self.length = info['dataSize']
        resized = resize(src.read(info['dataOffset'], info['oldDataSize']), self.length)
        self.result = frame(self.length, 0, resized)
        # The 2 MiB synthetic GPT fixture has a superblock but no chunk tree.
        self.inspect = self.enterContext(patch.object(
            fit, 'inspect_btrfs', return_value=dict(reason='', total_bytes=self.length)))

    def prepare(self, wire):
        pipes = (BytesIO(), BytesIO(wire))
        with patch.object(fit, 'linux_copy', return_value=nullcontext(pipes)):
            return fit.prepare(self.repo, self.sid, self.target, 'test')

    def test_abort_before_open_and_remove_unfinished_cache(self):
        with patch.object(repository, 'PhysicalDisk', side_effect=AssertionError) as drive:
            with self.assertRaises(ValueError):
                self.prepare(self.result[:-2])
            self.assertFalse(self.path.exists())
            with self.assertRaises(FileNotFoundError):
                self.repo.restore(self.sid, self.target, larger='fit')
            self.prepare(self.result)
            with self.assertRaises(ValueError):
                self.repo.restore(self.sid, dict(self.target, UniqueId='CHANGED'), larger='fit')
            with patch.object(fit, 'inspect_btrfs', return_value=dict(reason='bad map')):
                with self.assertRaises(ValueError):
                    self.repo.restore(self.sid, self.target, larger='fit')
            raw = self.path.read_bytes()
            self.path.write_bytes(raw[:-1] + bytes([raw[-1] ^ 1]))
            with self.assertRaises(ValueError):
                self.repo.restore(self.sid, self.target, larger='fit')
            drive.assert_not_called()

    def test_restore_with_matching_session(self):
        self.assertTrue(self.prepare(self.result)['fitVerified'])
        spare = Spare(self.target['Size'], 512)
        with patch.object(repository, 'PhysicalDisk', return_value=nullcontext(spare)):
            self.repo.restore(self.sid, self.target, larger='fit')
        receipt = json.loads((self.repo.home / 'restored.json').read_text())
        growth = receipt['growth']
        self.assertTrue(growth['fitVerified'])
        self.assertEqual(growth['dataSize'], self.length)


if __name__ == '__main__':
    unittest.main()
