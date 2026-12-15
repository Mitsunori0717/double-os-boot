"""Read-only ext scanner tests, using synthetic block maps and no real disks."""
from pathlib import Path
import shutil
from struct import pack_into
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "console" / "backup"))
from ext_blocks import inspect_ext


def checksum(data, seed=0xFFFFFFFF):
    # Deliberately avoid the implementation's table when constructing fixtures.
    for octet in data:
        seed ^= octet
        for _ in range(8):
            seed = (seed >> 1) ^ (0x82F63B78 if seed & 1 else 0)
    return seed


class Fixture:
    """Three groups, relocated FLEX_BG metadata, lazy group and short last group."""
    offset = 8 * 1024
    uuid = b"0123456789abcdef"

    def __init__(self, block=1024, wide=True, seeded=True):
        self.block = block
        self.first = int(block == 1024)
        self.groups = 3
        self.bpg = 64
        self.count = self.first + 2 * self.bpg + 42
        self.size = self.count * block + 17 * block  # unrelated partition tail
        self.raw = bytearray(b"\x95" * self.size)
        self.descriptor_size = 64 if wide else 32
        self.gdt = (self.first + 1) * block
        self.inode_blocks = max(1, 2048 // block)
        ipg = self.inode_blocks * block // 256
        self.seed = 0x137B3953 if seeded else checksum(self.uuid)
        self.bitmap = self.first + 3
        # Superblock + descriptors + reserved GDT in groups 0 and 1.
        prefix = 3 + self.groups * (2 + self.inode_blocks)
        self.allocated = [set(range(prefix)) | {28, 29}, {0, 1, 2}, {13, 21, 41}]
        self.free = self.count - self.first - sum(map(len, self.allocated))
        sb = self.sb = memoryview(self.raw)[1024:2048]
        sb[:] = bytes(1024)
        log = block.bit_length() - 11
        pack_into("<IIII", sb, 0, ipg * self.groups, self.count, 2, self.free)
        pack_into("<IIIIII", sb, 0x14, self.first, log, log, self.bpg, self.bpg, ipg)
        pack_into("<HH", sb, 0x38, 0xEF53, 1)
        pack_into("<I", sb, 0x4C, 1)
        pack_into("<H", sb, 0x58, 256)
        flags = 0x242 | (0x80 if wide else 0) | (0x2000 if seeded else 0)
        pack_into("<III", sb, 0x5C, 0x103C, flags, 0x46B)
        sb[0x68:0x78] = self.uuid
        pack_into("<H", sb, 0xCE, 1)
        pack_into("<I", sb, 0xE0, 8)
        if wide:
            pack_into("<H", sb, 0xFE, self.descriptor_size)
        sb[0x174:0x176] = b"\x02\x01"
        if seeded:
            pack_into("<I", sb, 0x270, self.seed)
        self.seal_super()
        for g in range(self.groups):
            d = self.desc(g)
            d[:] = bytes(len(d))
            loc = self.bitmap + g
            nblocks = 42 if g == 2 else self.bpg
            pack_into("<IIIH", d, 0, loc, loc + 3, self.bitmap + 6 + g * self.inode_blocks,
                      nblocks - len(self.allocated[g]))
            if g == 1:
                # Uninitialized bitmap contains old bytes. Never trust them.
                pack_into("<H", d, 18, 3)
                self.seal_desc(g)
            else:
                bits = sum(1 << i for i in self.allocated[g]) | ((1 << self.bpg) - (1 << nblocks))
                pack_into("<Q", self.raw, loc * block, bits)
                self.seal_bitmap(g)

    def desc(self, g):
        start = self.gdt + g * self.descriptor_size
        return memoryview(self.raw)[start:start + self.descriptor_size]

    def seal_super(self):
        pack_into("<I", self.sb, 1020, checksum(self.sb[:1020]))

    def seal_desc(self, g):
        d = self.desc(g)
        d[30:32] = b"\0\0"
        crc = checksum(d, checksum(g.to_bytes(4, "little"), self.seed))
        pack_into("<H", d, 30, crc & 0xFFFF)

    def seal_bitmap(self, g):
        start = (self.bitmap + g) * self.block
        crc = checksum(self.raw[start:start + self.bpg // 8], self.seed)
        d = self.desc(g)
        pack_into("<H", d, 24, crc & 0xFFFF)
        if len(d) == 64:
            pack_into("<H", d, 56, crc >> 16)
        self.seal_desc(g)

    def read(self, pos, n):
        i = pos - self.offset
        if i < 0 or i + n > self.size:
            raise AssertionError("read crossed a partition boundary")
        return bytes(self.raw[i:i + n])

    def scan(self, sparse=True):
        return inspect_ext(self.read, self.offset, self.size, sparse=sparse)


class ExtTests(unittest.TestCase):
    def test_counts_and_exact_free_runs(self):
        for block in (1024, 4096):
            for wide in (False, True):
                with self.subTest(block=block, wide=wide):
                    fixture = Fixture(block, wide, seeded=wide)
                    result = fixture.scan()
                    self.assertEqual(result["reason"], "")
                    self.assertEqual(result["filesystem"], "ext4")
                    self.assertEqual(result["total_bytes"], fixture.count * block)
                    self.assertEqual(result["free_bytes"], fixture.free * block)
                    self.assertEqual(result["used_bytes"], (fixture.count - fixture.free) * block)
                    expected = {fixture.offset + i * block for i in range(fixture.first, fixture.count)
                                if (i - fixture.first) % 64 not in fixture.allocated[(i - fixture.first) // 64]}
                    positions = []
                    for start, n in result["skip_ranges"]:
                        self.assertEqual(n % block, 0)
                        positions.extend(range(start, start + n, block))
                    self.assertEqual(positions, sorted(expected))

    def test_online_pass_only_reads_superblock(self):
        f = Fixture()
        f.sb[0x60] |= 4
        f.seal_super()
        reads = []

        def tracked(pos, n):
            reads.append((pos, n))
            return f.read(pos, n)

        result = inspect_ext(tracked, f.offset, f.size)
        self.assertEqual(reads, [(f.offset + 1024, 1024)])
        self.assertEqual(result["free_bytes"], f.free * f.block)
        self.assertTrue(result["reason"])
        self.assertEqual(result["skip_ranges"], [])
        self.assertFallback(f)

    def assertFallback(self, f):
        result = f.scan()
        self.assertTrue(result["reason"])
        self.assertEqual(result["skip_ranges"], [])

    def test_checksum_failure_even_in_last_group_discards_all_ranges(self):
        f = Fixture()
        f.raw[(f.bitmap + 2) * f.block] ^= 1
        self.assertFallback(f)
        f = Fixture()
        f.desc(2)[18] ^= 1
        self.assertFallback(f)
        f = Fixture()
        f.sb[0x68] ^= 1
        self.assertFallback(f)
        self.assertIsNone(f.scan()["used_bytes"])

    def test_checksums_alone_do_not_authorize_skips(self):
        for off, value in ((0x3A, 3), (0x60, 0x10), (0x64, 0x200), (0x64, 0x10400),
                           (0x0C, 4), (0x14, 0), (0x18, 64), (0x20, 0),
                           (0x04, 1000000), (0xE8, 1), (0x194, 1), (0xFE, 128)):
            with self.subTest(offset=off, value=value):
                f = Fixture()
                pack_into("<I", f.sb, off, value)
                f.seal_super()
                self.assertFallback(f)
        f = Fixture()
        # Exchange two bits, so the count still matches but metadata is free.
        f.raw[f.bitmap * f.block] ^= 1
        f.raw[f.bitmap * f.block + 3] ^= 1
        f.seal_bitmap(0)
        self.assertFallback(f)
        f = Fixture()
        pack_into("<I", f.desc(2), 0, f.count + 1)
        f.seal_desc(2)
        self.assertFallback(f)
        f = Fixture()
        pack_into("<H", f.desc(1), 12, 64)  # lazy group still has a GDT
        f.seal_desc(1)
        self.assertFallback(f)

    def test_legacy_counts_do_not_enable_skipping(self):
        for journal, name in ((0, "ext2"), (4, "ext3")):
            f = Fixture()
            pack_into("<III", f.sb, 0x5C, journal, 2, 3)
            self.assertEqual(f.scan()["filesystem"], name)
            self.assertEqual(f.scan()["free_bytes"], f.free * f.block)
            self.assertFallback(f)

    def test_io_errors_are_fatal_non_ext_is_ignored(self):
        self.assertIsNone(inspect_ext(lambda p, n: bytes(n), 0, 4096))
        self.assertIsNone(inspect_ext(None, 0, 200))
        with self.assertRaises(OSError):
            inspect_ext(lambda p, n: bytes(n - 1), 0, 4096)
        f = Fixture()

        def failing(pos, n):
            if pos == f.offset + (f.bitmap + 2) * f.block:
                raise OSError("injected")
            return f.read(pos, n)

        with self.assertRaisesRegex(OSError, "injected"):
            inspect_ext(failing, f.offset, f.size, sparse=True)

    def test_superblock_change_during_scan(self):
        f = Fixture()

        def changed(pos, n):
            if pos == f.offset + f.gdt:
                f.sb[0x34] ^= 1
                f.seal_super()
            return f.read(pos, n)

        result = inspect_ext(changed, f.offset, f.size, sparse=True)
        self.assertTrue(result["reason"])
        self.assertEqual(result["skip_ranges"], [])

    @unittest.skipUnless(shutil.which("mkfs.ext4") and shutil.which("e2fsck"),
                         "requires e2fsprogs for an additional regular-file round trip")
    def test_mkfs_regular_file_round_trip(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "test.img"
            with path.open("xb") as img:
                img.truncate(48 * 1024**2)
            subprocess.run(["mkfs.ext4", "-q", "-b", "1024", "-O", "metadata_csum,64bit", str(path)],
                           check=True)
            with path.open("r+b") as img:
                def read_at(pos, n):
                    img.seek(pos)
                    return img.read(n)

                result = inspect_ext(read_at, 0, path.stat().st_size, sparse=True)
                self.assertEqual(result["reason"], "")
                self.assertGreater(result["free_bytes"], 0)
                self.assertEqual(sum(n for _, n in result["skip_ranges"]), result["free_bytes"])
                for pos, n in result["skip_ranges"]:
                    img.seek(pos)
                    img.write(bytes(n))
            subprocess.run(["e2fsck", "-nf", str(path)], check=True)


if __name__ == "__main__":
    unittest.main()
