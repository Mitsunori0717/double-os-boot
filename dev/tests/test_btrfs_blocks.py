"""Exercise the Btrfs reader against a sparse in-memory single-device fixture."""
from pathlib import Path
from struct import pack, pack_into
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "console" / "backup"))
from btrfs_blocks import inspect_btrfs


M = 1 << 20
MIRRORS = (65536, 64 * M, 256 << 30)
FS = b"fedcba9876543210"
DEVICE = b"0123456789abcdef"


def seal(buf):
    crc = 0xFFFFFFFF
    for octet in buf[32:]:
        crc ^= octet
        for _ in range(8):
            crc = (crc >> 1) ^ (0x82F63B78 if crc & 1 else 0)
    pack_into("<I", buf, 0, crc ^ 0xFFFFFFFF)
    return buf


def chunk(logical, length, kind, offsets):
    flags = kind | (32 if len(offsets) == 2 else 0)
    data = pack("<QQQQIIIHH", length, 2, 65536, flags, 65536, 65536, 4096, len(offsets), 1)
    return ((256, 228, logical),
            data + b"".join(pack("<QQ16s", 1, offset, DEVICE) for offset in offsets))


def tree(logical, owner, generation, items, level=0):
    buf = bytearray(4096)
    pack_into("<16sQQ16sQQIB", buf, 32, FS, logical, (1 << 56) | 1,
              b"abcdefghijklmnop", generation, owner, len(items), level)
    cursor = len(buf)
    for i, (key, val) in enumerate(items):
        if level:
            pack_into("<QBQQQ", buf, 101 + i * 33, *key, *val)
        else:
            cursor -= len(val)
            buf[cursor:cursor + len(val)] = val
            pack_into("<QBQII", buf, 101 + i * 25, *key, cursor - 101, len(val))
    return seal(buf)


class Disk:
    offset = 130 * M
    total = 300 << 30
    length = total + M
    used = 512 * 1024
    allocated = 30 * M
    parts = [(M, M, 2, (8 * M, 10 * M)), (3 * M, 4 * M, 4, (16 * M, 22 * M)),
             (20 * M, 20 * M, 1, (200 * M,))]

    def __init__(self):
        self.blocks = {}
        self.reads = []
        dev = bytearray(98)
        pack_into("<QQQIII", dev, 0, 1, self.total, self.allocated, 4096, 4096, 4096)
        dev[66:] = DEVICE + FS
        system, meta, data = [chunk(*c) for c in self.parts]
        sys_array = pack("<QBQ", *system[0]) + system[1]
        sb = self.sb = bytearray(4096)
        pack_into("<16sQQ8s", sb, 32, FS, MIRRORS[0], 1, b"_BHRfS_M")
        pack_into("<9Q5I4QHBB", sb, 72, 47, 3 * M, M, 0, 0, self.total, self.used, 6, 1,
                  4096, 4096, 4096, 4096, len(sys_array), 29, 0, 3, 0x361, 0, 0, 1)
        sb[201:299] = dev
        sb[0x32B:0x32B + len(sys_array)] = sys_array
        self.save_mirrors()
        first = (1, 216, 1)
        self.write_dup(8, 10, 0, tree(M, 3, 29, [(first, (M + 4096, 24)),
                                                (meta[0], (M + 8192, 29))], 1))
        self.write_dup(8, 10, 4096, tree(M + 4096, 3, 24, [(first, dev), system]))
        self.write_dup(8, 10, 8192, tree(M + 8192, 3, 29, [meta, data]))
        dev_root = bytearray(439)
        pack_into("<QQQ", dev_root, 160, 41, 0, 3 * M + 4096)
        self.write_dup(16, 22, 0, tree(3 * M, 1, 47, [((4, 0x84, 0), dev_root)]))
        reverse = [((1, 204, off), pack("<QQQQ16s", 3, 256, logical, n, b"abcdefghijklmnop"))
                   for logical, n, _, locations in self.parts for off in locations]
        self.write_dup(16, 22, 4096, tree(3 * M + 4096, 4, 41, reverse))

    def save_mirrors(self):
        for start in MIRRORS:
            sb = self.sb.copy()
            pack_into("<Q", sb, 48, start)
            self.blocks[start] = seal(sb)

    def write_dup(self, a, b, pos, buf):
        self.blocks[a * M + pos] = buf
        self.blocks[b * M + pos] = buf.copy()

    def read_at(self, start, size):
        self.reads.append((start, size))
        if size != 4096 or start - self.offset not in self.blocks:
            raise AssertionError(f"unexpected read at {start} length {size}")
        return bytes(self.blocks[start - self.offset])

    def scan(self, sparse=True):
        return inspect_btrfs(self.read_at, self.offset, self.length, sparse=sparse)


class BtrfsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.disk = Disk()

    def fixture(self):
        from copy import deepcopy
        return deepcopy(self.disk)

    def assertFull(self, disk):
        result = disk.scan()
        self.assertEqual(result["skip_ranges"], [])
        self.assertTrue(result["reason"])

    def test_boot_chunks_and_superblock_copies_are_preserved(self):
        d = self.fixture()
        result = d.scan()
        self.assertEqual(result["reason"], "")
        self.assertEqual(result["allocated_bytes"], d.allocated)
        self.assertEqual(result["used_bytes"], d.used)
        self.assertEqual(result["free_bytes"], d.total - d.used)
        expected = [(M, 8 * M), (9 * M, 10 * M), (11 * M, 16 * M), (20 * M, 22 * M),
                    (26 * M, MIRRORS[1]), (MIRRORS[1] + 65536, 200 * M),
                    (220 * M, MIRRORS[2]), (MIRRORS[2] + 65536, d.total)]
        self.assertEqual(result["skip_ranges"], [(d.offset + a, b - a) for a, b in expected])

    def test_super_only(self):
        d = self.fixture()
        r = d.scan(sparse=False)
        self.assertEqual(r["filesystem"], "btrfs")
        self.assertEqual(r["used_bytes"], d.used)
        self.assertEqual(r["skip_ranges"], [])
        self.assertEqual(d.reads, [(d.offset + 65536, 4096)])
        self.assertIsNone(inspect_btrfs(lambda p, n: bytes(n), 0, M))
        self.assertIsNone(inspect_btrfs(None, 0, 4096))

    def test_bad_super_mirror_or_unsupported_options(self):
        for where in MIRRORS:
            with self.subTest(position=where):
                d = self.fixture()
                d.blocks[where][400] ^= 1
                self.assertFull(d)
        d = self.fixture()
        d.blocks[MIRRORS[2]][72] -= 1
        seal(d.blocks[MIRRORS[2]])
        self.assertFull(d)
        for pos, value in ((56, 5), (96, 1), (136, 2), (188, 4096), (160, 2049),
                           (164, 48), (196, 3), (217, d.allocated - 4096)):
            with self.subTest(offset=pos):
                d = self.fixture()
                pack_into("<Q", d.sb, pos, value)
                d.save_mirrors()
                self.assertFull(d)

    def test_reject_bad_node_or_reverse_mapping(self):
        d = self.fixture()
        d.blocks[10 * M][150] ^= 1
        seal(d.blocks[10 * M])  # DUP disagreement, even when both CRCs valid
        self.assertFull(d)
        for group, sub, pos in (((8, 10), 0, 80), ((8, 10), 0, 118),
                                ((8, 10), 4096, 118), ((8, 10), 8192, 100),
                                ((16, 22), 0, 88), ((16, 22), 4096, 4064)):
            with self.subTest(group=group, sub=sub, pos=pos):
                d = self.fixture()
                for copy in group:
                    node = d.blocks[copy * M + sub]
                    node[pos] ^= 1
                    seal(node)
                self.assertFull(d)

    def test_bad_stripe_profiles_overlap_and_bounds(self):
        for pos, val in ((24, 8 | 1), (56, 8 * M), (56, self.disk.total)):
            with self.subTest(pos=pos, val=val):
                d = self.fixture()
                for copy in (8, 10):
                    node = d.blocks[copy * M + 8192]
                    pack_into("<Q", node, 4096 - 112 - 80 + pos, val)
                    seal(node)
                self.assertFull(d)

    def test_short_read_propagates_and_generation_change_discards_holes(self):
        d = self.fixture()
        d.blocks[22 * M + 4096] = b""
        with self.assertRaises(OSError):
            d.scan()
        d = self.fixture()
        count = 0

        def read(pos, n):
            nonlocal count
            if pos == d.offset + 65536:
                count += 1
                if count == 2:
                    d.blocks[65536][72] += 1
                    seal(d.blocks[65536])
            return d.read_at(pos, n)

        result = inspect_btrfs(read, d.offset, d.length, sparse=True)
        self.assertEqual(count, 2)
        self.assertEqual(result["skip_ranges"], [])
        self.assertTrue(result["reason"])


if __name__ == "__main__":
    unittest.main()
