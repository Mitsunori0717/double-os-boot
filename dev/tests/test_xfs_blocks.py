"""Synthetic XFS headers only. No physical disk access."""
from pathlib import Path
from struct import pack_into
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'console' / 'backup'))
from xfs_blocks import inspect_xfs


def stamp(data, pos):
    """Independent CRC32C, not the production lookup table."""
    crc = 0xffffffff
    pack_into('<I', data, pos, 0)
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ (0x82f63b78 if crc & 1 else 0)
    pack_into('<I', data, pos, crc ^ 0xffffffff)


class XfsTests(unittest.TestCase):
    offset = 65536
    length = 1536 * 4096

    def fixture(self, sector=512, version=5, meta=False):
        sb = bytearray(sector)
        pack_into('>4sIQ', sb, 0, b'XFSB', 4096, 1536)
        sb[32:48] = bytes(range(16))
        pack_into('>Q', sb, 48, 10)
        pack_into('>II', sb, 84, 1024, 2)
        pack_into('>HH', sb, 100, 0xb4f0 | version, sector)
        pack_into('>Q', sb, 144, 1337)  # stale primary free block count
        if meta:
            pack_into('>I', sb, 216, 4)
            sb[248:264] = b'A' * 16
        stamp(sb, 224)
        self.data = {self.offset: sb}
        for i in range(2):
            agf = bytearray(sector)
            pack_into('>4sIII', agf, 0, b'XAGF', 1, i, 1024 if not i else 512)
            pack_into('>II', agf, 52, 450 + i, 45)
            agf[64:80] = sb[248:264] if meta else sb[32:48]
            stamp(agf, 216)
            self.data[self.offset + 1024 * 4096 * i + sector] = agf

    def read(self, addr, count):
        self.assertGreaterEqual(addr, self.offset)
        self.assertLessEqual(addr + count, self.offset + self.length)
        return self.data[addr][:count]

    def report(self, sparse=True):
        return inspect_xfs(self.read, self.offset, self.length, sparse=sparse)

    def test_spaces(self):
        for args in [(512, 4, False), (512, 5, False), (4096, 5, True)]:
            self.fixture(*args)
            for sparse in [False, True]:
                info = self.report(sparse)
                self.assertEqual(info['filesystem'], 'XFS')
                self.assertEqual(info['free_bytes'], 901 * 4096)
                self.assertEqual(info['used_bytes'], 635 * 4096)
                self.assertEqual(info['total_bytes'], self.length)
                self.assertEqual(info['skip_ranges'], [])
                self.assertTrue(info['reason'])

    def test_corruption(self):
        for field in (8, 12, 52, 64, 216):
            self.fixture()
            agf = self.data[self.offset + 512]
            agf[field] ^= 1
            if field not in [52, 216]:
                stamp(agf, 216)
            self.assertIsNone(self.report()['used_bytes'])
        self.fixture()
        self.data[self.offset][224] ^= 1
        self.assertIsNone(self.report()['used_bytes'])

    def test_bounds(self):
        self.fixture()
        self.assertIsNone(inspect_xfs(self.read, self.offset, 511))
        self.assertIsNone(inspect_xfs(self.read, self.offset, self.length-1)['free_bytes'])
        self.data[self.offset][:4] = bytes(4)
        self.assertIsNone(self.report())
        with self.assertRaises(ValueError):
            inspect_xfs(self.read, -1, self.length)

    def test_io_failure(self):
        self.fixture()
        self.data[self.offset + 512].pop()
        with self.assertRaises(OSError):
            self.report()

        def fault(*_):
            raise OSError('read failed')
        with self.assertRaisesRegex(OSError, 'read failed'):
            inspect_xfs(fault, self.offset, self.length, sparse=True)


if __name__ == '__main__':
    unittest.main()
