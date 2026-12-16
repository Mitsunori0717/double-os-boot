"""In-memory GPT relocation. No physical disk or VM is accessed."""
from io import BytesIO
from pathlib import Path
import struct
import sys
import unittest
from unittest.mock import patch
from zlib import crc32

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / 'console' / 'backup'), str(HERE)]
from disk_io import MiB, gpt
from gpt_expand import make_plan, restore_larger
from image_stream import consume
from test_image_stream import MemoryDisk


def fixture(sector=512):
    image = MemoryDisk(sector)
    image.data[:440] = b'\x7b' * 440
    struct.pack_into('<II', image.data, 454, 1, image.last)
    return image


def refresh_crc(data, pos):
    struct.pack_into('<I', data, pos + 16, 0)
    struct.pack_into('<I', data, pos + 16, crc32(data[pos:pos + 92]))


class GptExpandTest(unittest.TestCase):
    def test_relocation_preserves_user_data_and_boot_code(self):
        for sector in (512, 4096):
            with self.subTest(sector=sector):
                source = fixture(sector)
                partitions = gpt(source.read, source.info)
                size = source.size + MiB
                tail = 16384 + sector
                expected_offsets = [0, sector, source.size - tail, size - tail]
                plan = make_plan(source.read, source.info, size)
                self.assertEqual([pos for pos, _ in plan], expected_offsets)
                self.assertEqual(source.writes, 0)
                target = source.data + bytearray(MiB)
                end = 0
                for pos, buf in plan:
                    self.assertIsInstance(buf, bytes)
                    self.assertLessEqual(end, pos)
                    end = pos + len(buf)
                    self.assertEqual((pos % sector, len(buf) % sector), (0, 0))
                    self.assertLessEqual(end, size)
                    target[pos:end] = buf
                self.assertEqual(end, size)
                self.assertEqual(target[:458], source.data[:458])
                self.assertEqual(target[462:sector], source.data[462:sector])
                self.assertEqual(struct.unpack_from('<I', target, 458)[0], size // sector - 1)
                self.assertEqual(target[2 * sector:source.size - tail],
                                 source.data[2 * sector:source.size - tail])
                self.assertFalse(any(target[source.size - tail:size - tail]))
                self.assertEqual(target[-tail:-sector], source.entries)
                for start in (sector, size - sector):
                    self.assertEqual(struct.unpack_from('<Q', target, start + 48)[0],
                                     (size - tail) // sector - 1)

                def read(pos, length):
                    return target[pos:pos + length]

                self.assertEqual(gpt(read, dict(source.info, Size=size)), partitions)

    def test_protective_mbr_saturates_past_2tib(self):
        source = fixture()
        plan = make_plan(source.read, source.info, 3 * 2**40)
        self.assertEqual(struct.unpack_from('<I', plan[0][1], 458)[0], 0xffffffff)
        self.assertEqual(plan[-1][0] + len(plan[-1][1]), 3 * 2**40)

    def test_incompatible_geometry_and_short_reads(self):
        source = fixture()
        for size in (source.size - 512, source.size, source.size + 1, source.size + 512,
                     source.size + 16384, 2**63, 1.5, True):
            with self.subTest(size=size), self.assertRaises(ValueError):
                make_plan(source.read, source.info, size)
        with self.assertRaises(ValueError):
            make_plan(lambda pos, n: source.read(pos, n)[:-1], source.info, source.size + MiB)

    def test_corruption_and_hybrid_mbr(self):
        source = fixture()
        for pos in (450, 454, 458, 466, 510, 512, 1024, source.size - 1024, source.size - 512):
            source.data[pos] ^= 1
            with self.subTest(pos=pos), self.assertRaises(ValueError):
                make_plan(source.read, source.info, source.size + MiB)
            source.data[pos] ^= 1

    def test_reject_nonstandard_layout_even_with_valid_checksums(self):
        source = fixture()
        for pos in (512, source.size - 512):
            for offset in (20, 92):
                source.data[pos + offset] ^= 1
                refresh_crc(source.data, pos)
                self.assertTrue(gpt(source.read, source.info))
                with self.assertRaises(ValueError):
                    make_plan(source.read, source.info, source.size + MiB)
                source.data[pos + offset] ^= 1
                refresh_crc(source.data, pos)

    def test_validate_projected_copies_before_returning(self):
        source = fixture()

        def altered(read, disk):
            parts = gpt(read, disk)
            return parts if disk['Size'] == source.size else []

        with patch('gpt_expand.gpt', side_effect=altered) as check:
            with self.assertRaises(ValueError):
                make_plan(source.read, source.info, source.size + MiB)
            self.assertEqual(check.call_count, 2)
        self.assertEqual(source.writes, 0)



class Spare:
    destination = True

    def __init__(self, size, sector):
        self.size = size
        self.sector = sector
        self.data = bytearray(size)
        self.writes = []
        self.flushes = 0

    def read(self, pos, n):
        assert 0 <= pos <= self.size - n and not (pos % self.sector or n % self.sector)
        return bytes(self.data[pos:pos + n])

    def write(self, pos, data):
        assert 0 <= pos <= self.size - len(data)
        assert not (pos % self.sector or len(data) % self.sector)
        self.writes.append((pos, len(data)))
        self.data[pos:pos + len(data)] = data

    def flush(self):
        self.flushes += 1


class LargerRestoreTest(unittest.TestCase):
    def setUp(self):
        self.source = fixture()
        self.image, _, _ = self.source.capture('Full')
        self.expected = consume(BytesIO(self.image))
        self.dest = Spare(self.source.size + 5 * MiB, 512)

    def fresh(self):
        return BytesIO(self.image)

    def test_complete_restore_clears_stale_blocks_and_checks_both_gpts(self):
        reports = []
        self.dest.data[6 * MiB] = 1
        self.dest.data[-3 * MiB] = 2
        self.dest.data[-1] = 3
        restore_larger(self.dest, self.expected, self.fresh, reports.append)
        self.assertEqual(self.dest.flushes, 3)
        self.assertEqual(self.dest.writes[-4][0], self.dest.size - 16384 - 512)
        self.assertEqual(gpt(self.dest.read, dict(self.source.info, Size=self.dest.size)),
                         gpt(self.source.read, self.source.info))
        self.assertEqual(self.dest.data[1024:self.source.size - 16896],
                         self.source.data[1024:-16896])
        self.assertFalse(any(self.dest.data[self.source.size - 16896:-16896]))
        self.assertEqual(self.expected['header']['source'], self.source.info)
        self.assertEqual(reports[0]['stage'], 'restoring')
        self.assertEqual(reports[-1], dict(stage='comparing', position=self.dest.size,
                                           total=self.dest.size))

    def test_zero_writes_skipped_and_4k_used_image(self):
        source = fixture(4096)
        data, _, _ = source.capture('Used')
        dest = Spare(source.size + MiB, 4096)
        restore_larger(dest, consume(BytesIO(data)), lambda: BytesIO(data))
        self.assertEqual(gpt(dest.read, dict(source.info, Size=dest.size)),
                         gpt(source.read, source.info))
        self.assertFalse(any(source.size <= pos < dest.size - 20480 for pos, _ in dest.writes))
        # This free run in the fixture is omitted by Used mode.
        self.assertFalse(any(pos <= MiB + 12 * 4096 < pos + n for pos, n in dest.writes))

    def test_invalid_geometry_or_missing_verification_cannot_write(self):
        for key, value in [('destination', False), ('sector', 4096),
                           ('size', self.source.size + 512), ('size', self.source.size)]:
            with self.subTest(key=key), patch.object(self.dest, key, value):
                with self.assertRaises(ValueError):
                    restore_larger(self.dest, self.expected, self.fresh)
        with self.assertRaises(ValueError):
            restore_larger(self.dest, dict(self.expected, digest=''), self.fresh)
        self.assertEqual(self.dest.writes, [])

    def test_corruption_stops_before_relocation(self):
        for pos in (6 * MiB, self.source.size + 4096):
            dest = Spare(self.dest.size, 512)
            def tamper():
                if dest.flushes:
                    dest.data[pos] ^= 1
                return self.fresh()
            with self.subTest(pos=pos), self.assertRaises(ValueError):
                restore_larger(dest, self.expected, tamper)
            self.assertEqual(dest.flushes, 1)
            self.assertFalse(any(start >= self.source.size for start, _ in dest.writes))

    def test_changed_stream_stops_before_relocation(self):
        streams = iter((self.fresh(), BytesIO(self.image[:-1])))
        with self.assertRaises(ValueError):
            restore_larger(self.dest, self.expected, lambda: next(streams))
        self.assertEqual(self.dest.flushes, 1)
        self.assertFalse(any(start >= self.source.size for start, _ in self.dest.writes))

    def test_relocation_failures_detected(self):
        for pos in (self.dest.size - 1, self.source.size - 1, 458, 512, 1024):
            dest = Spare(self.dest.size, 512)
            def flush():
                dest.flushes += 1
                if dest.flushes == (2 if pos == self.dest.size - 1 else 3):
                    dest.data[pos] ^= 1
            dest.flush = flush
            with self.subTest(pos=pos), self.assertRaises(ValueError):
                restore_larger(dest, self.expected, self.fresh)
            if pos == self.dest.size - 1:
                self.assertEqual(dest.flushes, 2)
                self.assertEqual(dest.data[:1024], self.source.data[:1024])


if __name__ == '__main__':
    unittest.main()
