"""Memory-only spare checks. No Windows kernel or physical I/O calls."""
from pathlib import Path
import hashlib
import struct
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'console' / 'backup'))
import disk_io
from disk_io import MiB, PhysicalDisk, check_empty_mbr


class SpareTests(unittest.TestCase):
    def setUp(self):
        self.api = Mock()
        self.api.CreateFileW.return_value = 123
        self.enterContext(patch.object(disk_io, 'os', SimpleNamespace(name='nt')))
        self.enterContext(patch.object(disk_io.c, 'WinDLL', create=True, return_value=self.api))
        self.disk = dict(Number=7, DiskNumber=99, Size=3 << 40, LogicalSectorSize=512,
                         SerialNumber='SPARE', IsOffline=True, MbrSignature=0xa1b2c3d4)
        self.answers = {
            0x7405c: struct.pack('<Q', self.disk['Size']),
            0x2d1080: struct.pack('<III', 7, 7, 0),
            0x700a0: struct.pack('<20xI', 512),
            0x700f0: struct.pack('<IIQ', 16, 0, 1),
            0x2d1400: struct.pack('<24xI8x', 36) + b' SPARE \0',
        }
        self.enterContext(patch.object(PhysicalDisk, '_ioctl',
                                       side_effect=lambda code, value=b'': self.answers[code]))
        self.first = bytearray(MiB)
        self.first[440:444] = b'\xd4\xc3\xb2\xa1'
        self.first[510:512] = b'\x55\xaa'
        self.last = bytearray(MiB)
        self.read = self.enterContext(patch.object(PhysicalDisk, 'read', side_effect=self.memory_read))

    def memory_read(self, pos, size):
        self.assertEqual(size, MiB)
        if pos == 0:
            return bytes(self.first)
        self.assertEqual(pos, self.disk['Size'] - MiB)
        return bytes(self.last)

    def tearDown(self):
        self.api.WriteFile.assert_not_called()
        self.api.DeviceIoControl.assert_not_called()
        self.api.FlushFileBuffers.assert_not_called()
        self.assertEqual(self.api.CreateFileW.call_count, self.api.CloseHandle.call_count)

    def assert_refused(self, disk, message):
        with self.assertRaisesRegex(ValueError, message):
            check_empty_mbr(disk)
        with self.assertRaisesRegex(ValueError, message):
            with PhysicalDisk(disk, destination=True):
                self.fail('Invalid SSD opened for writing')

    def test_preflight_is_shared_read_only_and_destination_rechecks_exclusively(self):
        for sector in (512, 4096):
            with self.subTest(sector=sector):
                self.answers[0x700a0] = struct.pack('<20xI', sector)
                disk = dict(self.disk, LogicalSectorSize=sector)
                self.read.reset_mock()
                self.api.reset_mock()
                self.assertEqual(check_empty_mbr(disk), 'zero')
                self.assertEqual(disk['DiskNumber'], 99)
                with PhysicalDisk(disk, destination=True) as drive:
                    self.assertTrue(drive.destination)
                path = r'\\.\PhysicalDrive7'
                self.assertEqual(self.api.CreateFileW.call_args_list, [
                    call(path, 0x80000000, 3, None, 3, 0, None),
                    call(path, 0xc0000000, 0, None, 3, 0, None)])
                self.assertEqual(self.read.call_args_list,
                                 [call(0, MiB), call(disk['Size'] - MiB, MiB)] * 2)

    def test_refuse_every_nonempty_or_changed_boundary(self):
        for pos, reason in ((0, '起動コード'), (439, '起動コード'), (440, '署名'), (443, '署名'),
                            (444, '予約'), (445, '予約'), (446, 'パーティション'), (509, 'パーティション'),
                            (510, '識別子'), (511, '識別子'), (512, '先頭'), (4095, '先頭'),
                            (MiB - 1, '先頭')):
            with self.subTest(pos=pos):
                self.first[pos] ^= 1
                self.assert_refused(self.disk, reason)
                self.first[pos] ^= 1
        for pos in (0, MiB - 1):
            self.last[pos] = 1
            self.assert_refused(self.disk, '末尾')
            self.last[pos] = 0

    def test_only_exact_template_before_changes_and_on_exclusive_open(self):
        # Synthetic boot code. No binary from an OS or disk is distributed.
        template = b'W' * 440
        self.first[:440] = template
        self.assert_refused(self.disk, '起動コード')
        chosen = dict(self.disk, MbrCode='windows')
        with patch.object(disk_io, 'WINDOWS_MBR_SHA256', hashlib.sha256(template).hexdigest()):
            self.assertEqual(check_empty_mbr(self.disk), 'windows')
            self.assertEqual(check_empty_mbr(chosen), 'windows')
            with PhysicalDisk(chosen, destination=True):
                pass
            with self.assertRaisesRegex(ValueError, '起動コード'):
                PhysicalDisk(self.disk, destination=True)
            self.assert_refused(dict(self.disk, MbrCode='zero'), '起動コード')
            for pos in (0, 439, 440, 444, 446, 510, 511, 512, MiB-1):
                self.first[pos] ^= 1
                self.assert_refused(chosen, '起動コード|署名|予約|先頭')
                self.first[pos] ^= 1
            self.last[0] = 1
            self.assert_refused(chosen, '末尾')
            self.last[0] = 0
            self.first[:440] = bytes(440)
            self.assert_refused(chosen, '起動コード')

    def test_invalid_metadata_before_open(self):
        for signature in (None, False, True, -1, 0, 0xffffffff, 1 << 32, 1.0, '42'):
            self.assert_refused(dict(self.disk, MbrSignature=signature), '署名')
        for key in ('Number', 'LogicalSectorSize', 'Size'):
            self.assert_refused(dict(self.disk, **{key: True}), '番号')
        self.assert_refused(dict(self.disk, SerialNumber=''), 'シリアル')
        self.assert_refused(dict(self.disk, IsOffline=False), 'オフライン')
        with self.assertRaisesRegex(ValueError, '排他'):
            PhysicalDisk(self.disk, destination=True, shared=True)
        self.api.CreateFileW.assert_not_called()

    def test_recheck_identity_and_writable_offline_status(self):
        check_empty_mbr(self.disk)
        for field, value in (('Number', 6), ('LogicalSectorSize', 4096), ('Size', 2 << 40),
                             ('SerialNumber', 'OTHER'), ('MbrSignature', 1234)):
            self.assert_refused(dict(self.disk, **{field: value}), '一致')
        for status in (0, 2, 3):
            self.answers[0x700f0] = struct.pack('<IIQ', 16, 0, status)
            self.assert_refused(self.disk, 'オフライン')

    def test_short_metadata_or_reads_never_pass(self):
        for code, original in self.answers.copy().items():
            self.answers[code] = b''
            self.assert_refused(self.disk, '確認|取得|一致')
            self.answers[code] = original
        self.first.pop()
        self.assert_refused(self.disk, '先頭')
        self.first.append(0)
        self.last.pop()
        self.assert_refused(self.disk, '末尾')

    def test_raw_spare_still_requires_all_zero_boundaries(self):
        raw = self.disk.copy()
        del raw['MbrSignature']
        with self.assertRaisesRegex(ValueError, '署名'):
            check_empty_mbr(raw)
        with self.assertRaisesRegex(ValueError, '署名'):
            disk_io.check_empty_raw(self.disk)
        with self.assertRaisesRegex(ValueError, '番号'):
            disk_io.check_empty_raw(dict(raw, Number=False))
        self.api.CreateFileW.assert_not_called()
        with self.assertRaisesRegex(ValueError, '先頭'):
            disk_io.check_empty_raw(raw)
        with self.assertRaisesRegex(ValueError, '先頭'):
            PhysicalDisk(raw, destination=True)
        self.first[:] = bytes(MiB)
        self.assertIs(disk_io.check_empty_raw(raw), True)
        self.api.CreateFileW.assert_called_with(r'\\.\PhysicalDrive7', 0x80000000, 3, None, 3, 0, None)
        with PhysicalDisk(raw, destination=True):
            pass
        self.last[0] = 1
        with self.assertRaisesRegex(ValueError, '末尾'):
            disk_io.check_empty_raw(raw)
        with self.assertRaisesRegex(ValueError, '末尾'):
            PhysicalDisk(raw, destination=True)


if __name__ == '__main__':
    unittest.main()
