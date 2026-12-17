"""Use a synthetic recovery folder, an empty MBR and a memory-only GPT disk."""
from contextlib import nullcontext
from io import BytesIO
import hashlib
import json
import os
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
from uuid import UUID

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / 'console' / 'backup'), str(HERE)]
import disk_io
import repository
from test_gpt_expand import Spare, growth_source


class RegisteredMbrTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = object.__new__(repository.Repository)
        self.repo.home = Path(tmp.name)
        self.sid = 'c' * 64
        self.src = growth_source()
        self.src.info.update(UniqueId='src', SerialNumber='ORIGINAL', VMId=str(UUID(int=11)))
        raw, _, digest = self.src.capture('Full')
        self.repo.dump = lambda sid: BytesIO(raw)
        self.repo.report, self.repo.check = Mock(), Mock()
        self.repo.cfg = dict(Mode='Full', FolderImage=dict(size=self.src.size, snapshot=self.sid, digest=digest))
        self.spare = dict(Number=0, UniqueId='other', Size=self.src.size, LogicalSectorSize=512,
                          SerialNumber='SPARE', IsOffline=True, Ready=True, MbrSignature=0xfedcba98)
        self.local = dict(DiskNumber=0, UniqueId='other', DriveId='drive', State='Off', VMId=str(UUID(int=12)))
        self.plan = dict(Phase='writing', Snapshot=self.sid, Digest=digest,
                         Local=self.local, Spare=self.spare.copy())
        self.path = self.repo.home / 'prepared.json'
        self.backing = Spare(self.src.size, 512)
        struct.pack_into('<I', self.backing.data, 440, self.spare['MbrSignature'])
        self.backing.data[510:512] = b'\x55\xaa'
        self.backing._ioctl = lambda code, *args: {
            0x700f0: struct.pack('<IIQ', 16, 0, 1),
            0x2d1400: struct.pack('<24xI8x', 36) + b'SPARE\0',
        }[code]
        self.backing._check_spare = lambda disk, **kw: disk_io.PhysicalDisk._check_spare(self.backing, disk, **kw)
        # Neither a shared read nor an exclusive write can reach a physical device.
        self.check = self.enterContext(patch.object(disk_io, 'check_empty_mbr', side_effect=self.preflight))
        self.open = self.enterContext(patch.object(repository, 'PhysicalDisk', side_effect=self.open_spare))
        self.enterContext(patch.object(repository, 'os', Mock(environ={'EDGEBOX_WRITE_CONFIRM': self.sid + ':SPARE'})))

    def preflight(self, disk):
        return self.backing._check_spare(disk, probe=True)

    def open_spare(self, disk, *, destination):
        self.assertTrue(destination)
        self.backing._check_spare(disk)
        return nullcontext(self.backing)

    def test_raw_probe_is_bound_to_the_selected_folder_and_layout(self):
        raw = self.spare.copy()
        del raw['MbrSignature']
        with patch.object(disk_io, 'check_empty_raw', return_value=True) as probe:
            self.assertEqual(self.repo.check_raw_candidate(self.sid, raw), dict(emptyRaw=True, number=0))
            for sid, disk in [('0'*64, raw), (self.sid, self.spare), (self.sid, dict(raw, Ready=False)),
                              (self.sid, dict(raw, IsOffline=False))]:
                with self.assertRaises(ValueError):
                    self.repo.check_raw_candidate(sid, disk)
            self.repo.cfg.pop('FolderImage')
            with self.assertRaises(ValueError):
                self.repo.check_raw_candidate(self.sid, raw)
            probe.assert_called_once_with(raw)
        self.open.assert_not_called()

    def test_verified_empty_mbr_to_gpt(self):
        self.assertTrue(self.repo.check_mbr_candidate(self.sid, self.spare)['emptyMbr'])
        self.assertFalse(self.backing.writes)
        self.path.write_text(json.dumps(self.plan))
        with patch.object(repository.os, 'replace', os.replace):
            self.repo.restore(self.sid, self.spare)
        self.assertEqual(self.src.data, self.backing.data)
        saved = json.loads((self.repo.home / 'restored.json').read_text())
        self.assertEqual(saved['spare']['MbrSignature'], self.spare['MbrSignature'])

    def test_mutation_after_probe(self):
        self.repo.check_mbr_candidate(self.sid, self.spare)
        self.path.write_text(json.dumps(self.plan))
        self.backing.data[446] = 128
        with self.assertRaises(ValueError):
            self.repo.restore(self.sid, self.spare)
        self.assertFalse(self.backing.writes)

    def test_boot_code_bound_to_plan_and_receipt(self):
        template = b'X' * 440
        self.backing.data[:440] = template
        with patch.object(disk_io, 'WINDOWS_MBR_SHA256', hashlib.sha256(template).hexdigest()):
            probe = self.repo.check_mbr_candidate(self.sid, self.spare)
            self.assertEqual(probe['code'], 'windows')
            self.spare['MbrCode'] = probe['code']
            self.path.write_text(json.dumps(self.plan))
            with self.assertRaises(ValueError):
                self.repo.restore(self.sid, self.spare)
            self.assertFalse(self.backing.writes)
            self.plan['Spare']['MbrCode'] = probe['code']
            self.path.write_text(json.dumps(self.plan))
            with patch.object(repository.os, 'replace', os.replace):
                self.repo.restore(self.sid, self.spare)
            self.assertEqual(self.src.data, self.backing.data)
            saved = json.loads((self.repo.home / 'restored.json').read_text())
            self.assertEqual(saved['spare']['MbrCode'], 'windows')

    def test_not_from_legacy_or_wrong_plan(self):
        with self.assertRaises(ValueError):
            self.repo.check_mbr_candidate('d' * 64, self.spare)
        with self.assertRaises(FileNotFoundError):
            self.repo.restore(self.sid, self.spare)
        for case in (dict(Phase='holding'), dict(Snapshot='f'*64), dict(Digest='0'*64),
                     dict(Spare=dict(self.spare, MbrSignature=12)),
                     dict(Local=dict(self.local, DiskNumber=1)),
                     dict(Local=dict(self.local, VMId=self.src.info['VMId']))):
            self.path.write_text(json.dumps(dict(self.plan, **case)))
            with self.assertRaises(ValueError):
                self.repo.restore(self.sid, self.spare)
        self.path.write_text(json.dumps(self.plan))
        self.repo.cfg.pop('FolderImage')
        with self.assertRaises(ValueError):
            self.repo.restore(self.sid, self.spare)
        with self.assertRaises(ValueError):
            self.repo.check_mbr_candidate(self.sid, self.spare)
        self.check.assert_not_called()
        self.open.assert_not_called()
        self.assertFalse(self.backing.writes)


if __name__ == '__main__':
    unittest.main()
