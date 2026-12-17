"""Physical image tests. All disk bytes live in memory, including the spare."""
from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
import struct
import sys
import time
import unittest
from unittest.mock import patch
from uuid import UUID
from zlib import crc32

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / "console" / "backup"), str(HERE)]
from disk_io import MiB, gpt
import image_stream as image
from test_ext_blocks import Fixture


class MemoryDisk:
    """An in-memory disk with a protective MBR, two GPTs and a small ext4 volume."""
    size = 11 * MiB
    guid = UUID(int=8144)

    def __init__(self, sector=512, *, spare=False):
        self.sector = sector
        self.data = bytearray((b"\xEA" if spare else b"\0") * self.size)
        self.writes = 0
        if spare:
            return
        # Never use a valid Windows disk number in this fixture, including
        # callers that simulate the external restic writer in another process.
        self.info = dict(Size=self.size, LogicalSectorSize=sector,
                         DiskGuid=str(self.guid), State="Off", DiskNumber=-1)
        self.data[450] = 0xEE
        self.data[510:512] = b"\x55\xAA"
        self.ext = Fixture(block=4096)
        self.data[MiB:MiB + self.ext.size] = self.ext.raw
        self.data[9 * MiB:10 * MiB] = b"\x37" * MiB
        self.last = self.size // sector - 1
        self.entries = bytearray(128 * 128)
        self.entry(0, image.LINUX, MiB, 2 * MiB)
        self.entry(1, image.SWAP, 9 * MiB, MiB)
        self.publish(1)
        self.publish(self.last)

    def entry(self, i, kind, start, length):
        struct.pack_into("<16s16sQQ", self.entries, i * 128, UUID(kind).bytes_le,
                         UUID(int=i + 1).bytes_le, start // self.sector,
                         (start + length) // self.sector - 1)

    def publish(self, at):
        blocks = len(self.entries) // self.sector
        table = 2 if at == 1 else self.last - blocks
        start = at * self.sector
        struct.pack_into("<8sIIIIQQQQ16sQIII", self.data, start, b"EFI PART", 65536,
                         92, 0, 0, at, self.last if at == 1 else 1, 2 + blocks,
                         self.last - blocks - 1, self.guid.bytes_le, table, 128, 128,
                         crc32(self.entries))
        struct.pack_into("<I", self.data, start + 16, crc32(self.data[start:start + 92]))
        begin = table * self.sector
        self.data[begin:begin + len(self.entries)] = self.entries

    def read(self, pos, n):
        if not 0 <= pos <= self.size - n:
            raise AssertionError("read out of range")
        return bytes(self.data[pos:pos + n])

    def write(self, pos, buf):
        if not 0 <= pos <= self.size - len(buf) or pos % self.sector or len(buf) % self.sector:
            raise AssertionError("unaligned write or write out of range")
        self.writes += 1
        self.data[pos:pos + len(buf)] = buf

    def capture(self, mode, read=None, stream=None, deadline=None):
        output = stream if stream is not None else BytesIO()
        reports = []
        digest = image.pack(output, read or self.read, self.info, mode, reports.append,
                            time.monotonic() + 60 if deadline is None else deadline)
        return output.getvalue(), reports, digest


class StreamTests(unittest.TestCase):
    def test_progress_through_omitted_ranges_and_tail(self):
        spare = MemoryDisk(spare=True)
        header = json.dumps(dict(source=dict(Size=spare.size, LogicalSectorSize=512, State='Off'),
                                 mode='Used')).encode()
        first = bytes(512) + b'EFI PART' + bytes(504)
        body = (image.MAGIC + struct.pack('<I', len(header)) + header
                + image.RECORD.pack(0, len(first)) + first
                + image.RECORD.pack(6 * MiB, 512) + b'A' * 512
                + image.RECORD.pack(spare.size, 0))
        encoded = body + sha256(body).digest()
        verified = image.consume(BytesIO(encoded))
        for compare, stage in [(False, 'restoring'), (True, 'comparing')]:
            updates = []
            # Advance a simulated clock on every call. Each transfer must
            # report the actual cursor, including chunks with no input record.
            with patch.object(image.time, 'monotonic', side_effect=range(0, 500, 11)):
                image.consume(BytesIO(encoded), destination=spare, compare=compare,
                              expected=verified, report=updates.append)
            self.assertEqual([u['position'] for u in updates],
                             [0, 1024, 4 * MiB + 1024, 6 * MiB, 6 * MiB + 512, 10 * MiB + 512])
            self.assertTrue(all(u['stage'] == stage and u['total'] == spare.size for u in updates))
        limited = []
        with patch.object(image.time, 'monotonic', return_value=0):
            image.consume(BytesIO(encoded), destination=spare, compare=True,
                          expected=verified, report=limited.append)
        self.assertEqual(len(limited), 1)
        self.assertEqual(spare.writes, 6)

    def test_full_and_used_round_trips(self):
        for sector in (512, 4096):
            for mode in ("Full", "Used"):
                with self.subTest(sector=sector, mode=mode):
                    disk = MemoryDisk(sector)
                    self.assertEqual(gpt(disk.read, disk.info),
                                     [(MiB, 2 * MiB, 1, image.LINUX), (9 * MiB, MiB, 2, image.SWAP)])
                    expected = disk.data.copy()
                    omitted = []
                    if mode == "Used":
                        # Free runs >= 64 KiB in the fixture. Include the lazy
                        # second group. Metadata and partition slack must survive.
                        for block, count in ((12, 16), (30, 34), (67, 74), (150, 19)):
                            start = MiB + block * 4096
                            n = count * 4096
                            expected[start:start + n] = bytes(n)
                            omitted.append((start, n))

                    def read(pos, size):
                        # The Btrfs signature probe falls in an ext4 free run.
                        if (pos, size) == (MiB + 65536, 4096):
                            return disk.read(pos, size)
                        for start, n in omitted:
                            self.assertTrue(pos >= start + n or pos + size <= start)
                        return disk.read(pos, size)

                    encoded, reports, digest = disk.capture(mode, read)
                    self.assertEqual(digest, sha256(encoded[:-32]).hexdigest())
                    self.assertEqual(encoded[-32:].hex(), digest)
                    self.assertEqual(reports[-1]["stage"], "captured")
                    saved_reads = sum(n for _, n in omitted)
                    self.assertEqual(reports[-1]["read_bytes"], disk.size - saved_reads)
                    verified = image.consume(BytesIO(encoded))
                    self.assertEqual(verified["digest"], digest)
                    self.assertEqual(verified["header"]["mode"], mode)
                    self.assertEqual(verified["header"]["partitions"][0]["omitted"], saved_reads)
                    if mode == "Full":
                        self.assertLess(verified["payload"], disk.size)  # all-zero middle
                    spare = MemoryDisk(sector, spare=True)
                    image.consume(BytesIO(encoded), destination=spare, expected=verified)
                    self.assertEqual(spare.data, expected)
                    writes = spare.writes
                    image.consume(BytesIO(encoded), destination=spare, compare=True, expected=verified)
                    self.assertEqual(writes, spare.writes)
                    spare.data[9 * MiB] ^= 1
                    with self.assertRaises(ValueError):
                        image.consume(BytesIO(encoded), destination=spare, compare=True, expected=verified)

    def test_dirty_or_bad_ext_maps_preserve_all_bytes(self):
        disk = MemoryDisk()
        disk.data[MiB + 1024 + 0x68] ^= 1
        encoded, _, _ = disk.capture("Used")
        verified = image.consume(BytesIO(encoded))
        self.assertEqual(verified["header"]["partitions"][0]["omitted"], 0)
        spare = MemoryDisk(spare=True)
        image.consume(BytesIO(encoded), destination=spare, expected=verified)
        self.assertEqual(disk.data, spare.data)

    def test_ambiguous_signatures_prevent_skips(self):
        disk = MemoryDisk()
        # A stale Btrfs signature in a free ext4 block makes the identity ambiguous.
        where = MiB + 65536 + 64
        disk.data[where:where + 8] = b"_BHRfS_M"
        rows, holes = image.plan(disk.read, disk.info, "Used")
        self.assertEqual(rows[0]["filesystem"], "ambiguous")
        self.assertEqual(holes, [])

    def test_invalid_range_never_reaches_capture(self):
        disk = MemoryDisk()
        for holes in ([(MiB - 512, MiB)], [(MiB, 3 * MiB)], [(MiB, 65537)],
                      [(MiB, MiB), (MiB, MiB)], [(MiB, 0)]):
            with self.subTest(holes=holes), patch.object(image, "partition", return_value={"skip_ranges": holes}):
                with self.assertRaises(ValueError):
                    disk.capture("Used")

    def test_missing_corrupt_and_changed_gpt(self):
        for bad in (450, 512 + 16, 1024, MemoryDisk.size - 512, MemoryDisk.size - 1024):
            with self.subTest(bad=bad):
                disk = MemoryDisk()
                disk.data[bad] ^= 1
                with self.assertRaises(ValueError):
                    disk.capture("Full")
        disk = MemoryDisk()
        disk.entry(1, image.SWAP, 2 * MiB, MiB)
        disk.publish(disk.last)
        with self.assertRaises(ValueError):  # valid CRC, mirrors disagree
            disk.capture("Used")
        disk.publish(1)
        with self.assertRaises(ValueError):  # overlap in both tables
            disk.capture("Full")
        disk = MemoryDisk()
        passes = 0

        def change(pos, n):
            nonlocal passes
            if pos == 0 and n == disk.sector:
                passes += 1
                if passes == 2:
                    disk.entry(1, image.SWAP, 8 * MiB, MiB)
                    disk.publish(1)
                    disk.publish(disk.last)
            return disk.read(pos, n)

        output = BytesIO()
        with self.assertRaises(ValueError):
            disk.capture("Used", read=change, stream=output)
        with self.assertRaises(ValueError):
            image.consume(BytesIO(output.getvalue()))

    def test_rejects_changed_partition_uuid_with_unchanged_layout(self):
        disk = MemoryDisk()
        def change(pos, n):
            if pos == 0 and n > disk.sector:
                disk.entries[16] ^= 0x80
                disk.publish(1)
                disk.publish(disk.last)
            return disk.read(pos, n)
        with self.assertRaisesRegex(ValueError, 'GPT changed'):
            disk.capture('Used', read=change)

    def test_truncation_alteration_and_digest_mismatch(self):
        disk = MemoryDisk()
        data, _, _ = disk.capture("Full")
        for end in (0, len(image.MAGIC) + 2, 128, MiB, len(data) - 1, len(data) - 32 - 12):
            with self.subTest(end=end), self.assertRaises(ValueError):
                image.consume(BytesIO(data[:end]))
        altered = bytearray(data)
        altered[2 * MiB] ^= 1
        for broken in (data + b"extra", altered, data[:-1] + bytes([data[-1] ^ 1])):
            with self.assertRaises(ValueError):
                image.consume(BytesIO(broken))
        verified = image.consume(BytesIO(data))
        altered[-32:] = sha256(altered[:-32]).digest()
        with self.assertRaises(ValueError):
            image.consume(BytesIO(altered), expected=verified)
        # Authentic checksum cannot excuse malformed record boundaries.
        first = len(image.MAGIC) + 4 + struct.unpack_from("<I", data, len(image.MAGIC))[0]
        for offset, length in ((disk.size, 512), (0, 513), (0, 0), (0, len(image.ZERO) + 512)):
            image.RECORD.pack_into(altered, first, offset, length)
            altered[-32:] = sha256(altered[:-32]).digest()
            with self.assertRaises(ValueError):
                image.consume(BytesIO(altered))

    def test_destination_checks_happen_before_writes(self):
        data, _, _ = MemoryDisk().capture("Full")
        verified = image.consume(BytesIO(data))
        spare = MemoryDisk(spare=True)
        for expected in (None, dict(verified, header={})):
            with self.assertRaises(ValueError):
                image.consume(BytesIO(data), destination=spare, expected=expected)
        spare.size -= 512
        with self.assertRaises(ValueError):
            image.consume(BytesIO(data), destination=spare, expected=verified)
        spare.size += 512
        spare.sector = 4096
        with self.assertRaises(ValueError):
            image.consume(BytesIO(data), destination=spare, expected=verified)
        self.assertEqual(spare.writes, 0)

    def test_capture_time_limit_source_errors_and_non_off_vm(self):
        disk = MemoryDisk()
        with self.assertRaises(ValueError):
            disk.capture("Used", deadline=0)

        def failing(pos, n):
            if n > MiB:
                raise OSError("injected read failure")
            return disk.read(pos, n)

        with self.assertRaisesRegex(OSError, "injected"):
            disk.capture("Full", read=failing)
        with self.assertRaises(ValueError):
            disk.capture("Full", read=lambda p, n: disk.read(p, n - int(n > MiB)))

        class ShortSink(BytesIO):
            def write(self, data):
                return super().write(data[:-1])

        with self.assertRaises(OSError):
            disk.capture("Full", stream=ShortSink())
        for state in ("Running", "Stopping", "Saved", "Paused"):
            disk.info["State"] = state
            with self.assertRaises(ValueError):
                disk.capture("Used", read=lambda *_: self.fail("read before Off"))


if __name__ == "__main__":
    unittest.main()
