"""In-memory Btrfs sectors and a small dissect API double. No device or wheels."""
from pathlib import Path
from struct import pack, pack_into, unpack_from
import sys
from types import SimpleNamespace as Obj
import unittest
import zlib

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "console" / "backup"))
from test_btrfs_blocks import Disk, FS, DEVICE, M, seal, tree
from db_btrfs import open_checked, iter_checked


S = 4096
ROOT = 3 * M
FILES = ROOT + 2 * S
CSUM = ROOT + 3 * S
DATA = 20 * M


def crc(raw):
    # Independent bit-at-a-time CRC32C from the allocation scanner tests.
    return bytes(seal(bytearray(32) + raw)[:4])


def root(address):
    item = bytearray(439)
    pack_into("<QQQ", item, 160, 47, 256, address)
    return item


def run(start, n, address=DATA, *, stored=None, offset=0, ram=None, encoding=0, kind=1):
    stored = (n if address else 0) if stored is None else stored
    header = pack("<QQBBHB", 43, ram or stored or n, encoding, 0, 0, kind)
    return start, header + pack("<QQQQ", address, stored, offset, n)


def inline(data, n, encoding=0):
    return 0, pack("<QQBBHB", 43, n, encoding, 0, 0, 0) + data


def lzo(*values):
    # One literal and one long overlapping copy per sector, then the end marker.
    extra = S - 1 - 2 - 31
    body = bytearray()
    for value in values:
        payload = bytes([18, value, 32]) + bytes(extra // 255) + bytes([extra % 255, 0, 0, 17, 0, 0])
        body.extend(pack("<I", len(payload)) + payload)
    return pack("<I", len(body) + 4) + bytes(body)


class Partition:
    def __init__(self, rows, size, nbytes, data=b"", flags=0):
        d = self.disk = Disk()
        self.blocks = d.blocks
        self.rows = rows
        self.inode = Obj(mode=0o100600, size=size, nbytes=nbytes, flags=flags)
        self.reads = []
        default = pack("<QBQQHHB", 5, 132, 0, 47, 0, 7, 2) + b"default"
        d.write_dup(16, 22, 0, tree(ROOT, 1, 47, [
            ((5, 132, 0), root(FILES)), ((6, 84, 0), default), ((7, 132, 0), root(CSUM))]))
        inode = bytearray(160)
        pack_into("<QQQQ", inode, 0, 43, 43, size, nbytes)
        pack_into("<I", inode, 52, self.inode.mode)
        pack_into("<Q", inode, 64, flags)
        items = [((257, 1, 0), inode)] + [((257, 108, pos), raw) for pos, raw in rows]
        d.write_dup(16, 22, 2 * S, tree(FILES, 5, 47, items))
        self.blocks[200 * M] = data
        self.checks([crc(data[p:p+S]) for p in range(0, len(data), S)])

    def checks(self, checksums):
        entries = [(((1 << 64) - 10, 128, DATA + i * S), c) for i, c in enumerate(checksums)]
        self.disk.write_dup(16, 22, 3 * S, tree(CSUM, 7, 47, entries))

    def seek(self, pos):
        self.position = pos
        return pos

    def tell(self):
        return self.position

    def read(self, n):
        p = self.position
        self.reads.append((p, n))
        self.position += n
        for start, buf in self.blocks.items():
            if start <= p < start + len(buf):
                return bytes(buf[p - start:p - start + n])
        return b""


class FakeReader:
    """Run checked metadata reads through the same entry points as dissect."""
    def __init__(self, fh):
        self.fhs = [fh]
        self.sb = Obj(generation=47, fsid=FS, dev_item=Obj(uuid=DEVICE),
                      total_bytes=Disk.total, incompat_flags=0x361)
        self.sector_size = self.node_size = S
        chunks = []
        for addr, length, kind, offsets in Disk.parts:
            stripes = [Obj(fh=fh, dev_uuid=Obj(bytes=DEVICE), offset=o) for o in offsets]
            chunks.append(Obj(offset=addr, length=length, type=kind | (32 if len(offsets) == 2 else 0),
                              stripes=stripes))
        self._logical_fh = Obj(chunks=chunks, _chunk_offsets=[c.offset for c in chunks])
        self._read_node(ROOT)

    def _open_tree(self, owner):
        raw = self._read_node(CSUM if owner == 7 else FILES)
        count, = unpack_from("<I", raw, 96)

        def items(inum, kind, offset, ignore_offset):
            for i in range(count):
                oid, t, key, pos, n = unpack_from("<QBQII", raw, 101 + i * 25)
                if (oid, t) == (inum, kind) and key >= offset and ignore_offset:
                    yield Obj(key=Obj(offset=key), size=n), memoryview(raw)[101 + pos:101 + pos + n]
        return Obj(cursor=lambda: Obj(_header=Obj(nritems=count), iter=items))

    def file(self):
        return Obj(inum=257, btrfs=self, subvolume=Obj(tree=self._open_tree(5)),
                   inode=self.fhs[0].inode, size=self.fhs[0].inode.size)


def extract(partition):
    return b"".join(iter_checked(open_checked(FakeReader, partition).file()))


class CheckedBtrfsTests(unittest.TestCase):
    def test_sector_crc_and_shared_extent_offset(self):
        data = b"a" * S + b"b" * S + b"c" * S
        p = Partition([run(0, 2*S, stored=3*S, offset=S)], S+17, 2*S, data)
        p.checks([b"".join(crc(data[i:i+S]) for i in range(0, len(data), S))])
        self.assertEqual(extract(p), b"b" * S + b"c" * 17)
        self.assertIn((200 * M + S, 2*S), p.reads)

    def test_empty_inline_and_holes(self):
        self.assertEqual(extract(Partition([], 0, 0)), b"")
        self.assertEqual(extract(Partition([inline(b"abc", 3)], 3, 3)), b"abc")
        self.assertEqual(extract(Partition([], S+1, 0)), bytes(S+1))
        rows = [run(S, S, 0), run(2*S, S, kind=2), run(3*S, S)]
        p = Partition(rows, 4*S+7, 2*S, b"x" * S)
        self.assertEqual(extract(p), bytes(3*S) + b"x" * S + bytes(7))
        self.assertEqual(p.reads.count((200*M, S)), 1)

    def test_missing_extent_cannot_become_a_hole(self):
        with self.assertRaises(OSError):
            extract(Partition([], S, S))
        with self.assertRaises(OSError):
            extract(Partition([run(0, 2*S), run(S, S)], 3*S, 3*S, bytes(2*S)))
        with self.assertRaises(OSError):
            extract(Partition([run(0, S, ROOT, kind=2)], S, S))
        with self.assertRaises(OSError):
            extract(Partition([run(0, S, stored=30*M)], S, S, bytes(S)))

    def test_broken_superblock_and_journal(self):
        for pos, valid_crc in [(32, False), (96, True), (196, True)]:
            p = Partition([], 0, 0)
            sb = p.blocks[65536]
            sb[pos] ^= 1
            if valid_crc:
                seal(sb)
            with self.assertRaises(OSError):
                extract(p)

    def test_invalid_metadata_or_mirror(self):
        for offset in (0, 2*S, 3*S):
            p = Partition([], 0, 0)
            p.blocks[16*M + offset][120] ^= 1
            with self.assertRaises(OSError):
                extract(p)
            p.blocks[22*M + offset][120] ^= 1
            with self.assertRaises(OSError):
                extract(p)
        for offset in (48, 80, 88):
            p = Partition([], 0, 0)
            for base in (16, 22):
                raw = p.blocks[base*M + 3*S]
                raw[offset] ^= 1
                seal(raw)
            with self.assertRaises(OSError):
                extract(p)

    def test_truncation_crc_corruption_and_missing_checksum(self):
        for value in (bytes(S-1), bytes(S-1) + b"x"):
            p = Partition([run(0, S)], 1, S, bytes(S))
            p.blocks[200*M] = value
            with self.assertRaises(OSError):
                extract(p)
        p = Partition([run(0, 2*S)], S+1, 2*S, bytes(2*S))
        for checks in ([], [crc(bytes(S))], [b"bad"]):
            p.checks(checks)
            with self.assertRaises(OSError):
                extract(p)
        with self.assertRaises(OSError):
            extract(Partition([run(0, S)], S, S, bytes(S), flags=1))

    def test_lzo_shared_extent_and_inline(self):
        rows = [run(0, S, stored=S, offset=S, ram=2*S, encoding=2)]
        raw = lzo(65, 66).ljust(S, b"\0")
        self.assertEqual(extract(Partition(rows, S, S, raw)), b"B" * S)
        payload = b"\x14abc\x11\0\0"
        data = pack("<II", len(payload)+8, len(payload)) + payload
        self.assertEqual(extract(Partition([inline(data, 3, 2)], 3, 3)), b"abc")

    def test_lzo_partial_last_sector(self):
        first = lzo(65)[4:]
        tail = bytes([17 + 62]) + b"x" * 62 + b"\x11\0\0"
        last = pack("<I", len(tail)) + tail

        def extent(payload, n=2*S):
            raw = (pack("<I", 4 + len(payload)) + payload).ljust(S, b"\0")
            rows = [run(0, n, stored=S, ram=2*S, encoding=2)]
            return Partition(rows, n, n, raw)

        self.assertEqual(extract(extent(first + last)), b"A" * S + b"x" * 62 + bytes(S-62))
        self.assertEqual(extract(extent(first + last, S)), b"A" * S)
        with self.assertRaises(OSError):
            extract(extent(first))
        with self.assertRaises(OSError):
            extract(extent(last + first))
        with self.assertRaises(OSError):
            extract(Partition([inline(pack("<I", 4 + len(last)) + last, 63, 2)], 63, 63))

    def test_compression_guardrails(self):
        rows = [run(0, S, encoding=2)]
        for position in (0, 4, 8, len(lzo(65))-1):
            broken = bytearray(lzo(65))
            broken[position] ^= 1
            # Seal the damaged data with a valid CRC to exercise the decoder.
            with self.assertRaises(OSError):
                extract(Partition(rows, S, S, bytes(broken).ljust(S, b"\0")))
        payload = zlib.compress(b"abcd")
        self.assertEqual(extract(Partition([inline(payload, 4, 1)], 4, 4)), b"abcd")
        for row in (inline(payload[:-1], 4, 1), inline(payload, 3, 1),
                    inline(b"abc", 3, 4), inline(b"abc", 4)):
            with self.assertRaises(OSError):
                extract(Partition([row], 4, 4))


if __name__ == "__main__":
    unittest.main()
