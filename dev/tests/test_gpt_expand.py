"""In-memory GPT relocation. No physical disk or VM is accessed."""
from hashlib import sha256
from io import BytesIO
from pathlib import Path
import struct
import sys
import unittest
from unittest.mock import patch
from uuid import UUID
from zlib import crc32

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / 'console' / 'backup'), str(HERE)]
from disk_io import MiB, gpt
from gpt_expand import make_plan, plan_growth, restore_larger
from image_stream import BIOS, EFI, LINUX, SWAP, consume
from test_btrfs_blocks import DEVICE, FS, seal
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


def growth_source(sector=512, gap=0):
    d = fixture(sector)
    d.size = 16 * MiB + MiB // 2 + gap
    d.info['Size'] = d.size
    d.last = d.size // sector - 1
    d.data = bytearray(d.size)
    d.data[450] = 0xEE
    d.data[510:512] = b'\x55\xaa'
    struct.pack_into('<II', d.data, 454, 1, d.last)
    for i in range(8):
        d.entry(i, {0: EFI, 3: BIOS}.get(i, LINUX), (i + 1) * MiB, MiB)
    d.entry(8, LINUX, 9 * MiB, 2 * MiB)
    d.entry(9, SWAP, 11 * MiB, 5 * MiB)
    for i, name in ((8, 'VAR_FIELD'), (9, 'swap')):
        struct.pack_into('<Q72s', d.entries, i * 128 + 48, 1 << 62, name.encode('utf-16-le'))
    d.publish(1)
    d.publish(d.last)
    sb = bytearray(4096)
    struct.pack_into('<16sQQ8sQ', sb, 32, FS, 65536, 1, b'_BHRfS_M', 47)
    struct.pack_into('<QQQQI', sb, 112, 2 * MiB, 4096, 6, 1, 4096)
    struct.pack_into('<QQQ', sb, 201, 1, 2 * MiB, MiB)
    sb[267:299] = DEVICE + FS
    sb[299:308] = b'VAR_FIELD'
    d.data[9 * MiB + 65536:9 * MiB + 65536 + 4096] = seal(sb)
    struct.pack_into('<III16s', d.data, 11 * MiB + 1024, 1, 5 * MiB // 4096 - 1,
                     0, UUID(int=37654).bytes)
    d.data[11 * MiB + 4086:11 * MiB + 4096] = b'SWAPSPACE2'
    d.data[16 * MiB - 512:16 * MiB] = b'\x81' * 512
    return d


class DataGrowthTest(unittest.TestCase):
    target_size = 24 * MiB + MiB // 4

    def restore(self, source, spare, mode='Full'):
        image, _, _ = source.capture(mode)
        expected = consume(BytesIO(image))
        return restore_larger(spare, expected, lambda: BytesIO(image), grow_data=True)

    def test_growth_preserves_uuids_attributes_contents_and_filesystem(self):
        for sector, mode in ((512, 'Full'), (4096, 'Used')):
            with self.subTest(sector=sector, mode=mode):
                src = growth_source(sector)
                dst = Spare(self.target_size, sector)
                dst.data[-MiB] = 0xff
                plan = plan_growth(src.read, consume(BytesIO(src.capture(mode)[0])), dst.size)
                result = self.restore(src, dst, mode)
                self.assertTrue(result.pop('verified'))
                self.assertEqual(result.pop('swapSha256'),
                                 sha256(src.data[11 * MiB:16 * MiB]).hexdigest())
                self.assertEqual(result, plan)
                self.assertEqual(result, dict(dataNumber=9, dataGuid=str(UUID(int=9)),
                                              dataOffset=9 * MiB, oldDataSize=2 * MiB,
                                              dataSize=10 * MiB, fsUuid=str(UUID(bytes=FS)),
                                              fsSize=2 * MiB, deviceId=1, targetSize=dst.size,
                                              swapNumber=10, swapGuid=str(UUID(int=10)),
                                              oldSwapOffset=11 * MiB, swapOffset=19 * MiB,
                                              swapSize=5 * MiB))
                before = gpt(src.read, src.info)
                after = gpt(dst.read, dict(src.info, Size=dst.size))
                self.assertEqual(before[:8], after[:8])
                self.assertEqual(after[8:], [(9 * MiB, 10 * MiB, 9, LINUX),
                                              (19 * MiB, 5 * MiB, 10, SWAP)])
                a = bytearray(src.entries)
                struct.pack_into('<Q', a, 8 * 128 + 40, 19 * MiB // sector - 1)
                struct.pack_into('<QQ', a, 9 * 128 + 32, 19 * MiB // sector, 24 * MiB // sector - 1)
                self.assertEqual(dst.data[2 * sector:2 * sector + len(a)], a)
                self.assertEqual(dst.data[MiB:11 * MiB], src.data[MiB:11 * MiB])
                self.assertFalse(any(dst.data[11 * MiB:19 * MiB]))
                self.assertEqual(dst.data[19 * MiB:24 * MiB], src.data[11 * MiB:16 * MiB])
                second = dst.writes.index((dst.size - len(a) - sector, len(a) + sector))
                self.assertEqual(dst.writes[second + 1], (2 * sector, len(a)))

    def test_unsafe_growth_rejected_before_first_write(self):
        for bad in ('overlap', 'label', 'types', 'partitions', 'checksum', 'gap'):
            with self.subTest(bad=bad):
                src = growth_source()
                dst = Spare(21 * MiB if bad == 'overlap' else self.target_size, 512)
                if bad in ('label', 'checksum'):
                    pos = 9 * MiB + 65536
                    src.data[pos + 299] ^= 1
                    if bad == 'label':
                        src.data[pos:pos + 4096] = seal(src.data[pos:pos + 4096])
                elif bad == 'types':
                    src.entry(9, LINUX, 11 * MiB, 5 * MiB)
                elif bad == 'partitions':
                    src.entries[:128] = bytes(128)
                elif bad == 'gap':
                    src.entry(9, SWAP, 12 * MiB, 4 * MiB)
                src.publish(1)
                src.publish(src.last)
                with self.assertRaises(ValueError):
                    self.restore(src, dst)
                self.assertEqual(dst.writes, [])

    def test_previous_size_only_relocation_can_leave_an_unallocated_gap(self):
        src = growth_source(gap=2 * MiB)
        src.data[17 * MiB:17 * MiB + 512] = b'\xef' * 512
        dst = Spare(self.target_size, 512)
        result = self.restore(src, dst)
        self.assertEqual(result['swapOffset'], 19 * MiB)
        self.assertFalse(any(dst.data[11 * MiB:19 * MiB]))
        self.assertEqual(dst.data[19 * MiB:24 * MiB], src.data[11 * MiB:16 * MiB])
        self.assertEqual(src.data[17 * MiB], 0xef)

    def test_missing_swap_signature_leaves_destination_untouched(self):
        src = growth_source()
        src.data[11 * MiB + 4086] ^= 1
        dst = Spare(self.target_size, 512)
        before = sha256(dst.data).digest()
        with self.assertRaisesRegex(ValueError, 'Linux swap signature'):
            self.restore(src, dst)
        self.assertEqual(dst.writes, [])
        self.assertEqual(sha256(dst.data).digest(), before)

    def test_preflight_rejects_damaged_image_without_writes(self):
        src = growth_source()
        dst = Spare(self.target_size, 512)
        image = src.capture('Full')[0]
        expected = consume(BytesIO(image))
        with self.assertRaises(ValueError):
            restore_larger(dst, expected, lambda: BytesIO(image[:-1]), grow_data=True)
        self.assertEqual(dst.writes, [])

    def test_reject_corrupt_swap_gpt_or_erase(self):
        for stop, pos in [(2, 19 * MiB), (3, self.target_size - 1), (4, 1024),
                          (5, 12 * MiB), (5, 23 * MiB)]:
            with self.subTest(stop=stop, pos=pos):
                src = growth_source()
                dst = Spare(self.target_size, 512)

                def corrupt():
                    dst.flushes += 1
                    if dst.flushes == stop:
                        dst.data[pos] ^= 1

                dst.flush = corrupt
                with self.assertRaises(ValueError):
                    self.restore(src, dst)
                self.assertEqual(dst.flushes, stop)
                if stop < 5:
                    self.assertEqual(src.data[11 * MiB:16 * MiB], dst.data[11 * MiB:16 * MiB])
                if stop < 4:
                    self.assertEqual(src.data[:MiB], dst.data[:MiB])


if __name__ == '__main__':
    unittest.main()
