"""Memory-only FIT restore and failure-path tests."""
from copy import deepcopy
from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
import struct
import sys
import unittest
from uuid import UUID

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / 'console' / 'backup'), str(HERE)]
from disk_io import MiB, gpt
from fit_image import geometry, restore_fit, stage_fit
from image_stream import LINUX, SWAP, consume
from test_btrfs_blocks import seal
from test_gpt_expand import Spare, growth_source


def fixture(sector=512, gap=0):
    disk = growth_source(sector, gap)
    disk.data[:440] = b'\x91' * 440
    for pos in (128 * 1024, 7 * MiB, 9 * MiB + 512 * 1024, 11 * MiB + 20480):
        disk.data[pos:pos + 512] = b'\x83' * 512
    return disk


def resize(data, size):
    # Model the hand-off from Linux by publishing a consistent resized SB.
    result = bytearray(size)
    amount = min(size, len(data))
    result[:amount] = data[:amount]
    sb = result[65536:65536 + 4096]
    for pos in (112, 209):
        struct.pack_into('<Q', sb, pos, size)
    result[65536:65536 + 4096] = seal(sb)
    result[-512:] = b'\x67' * 512
    return result


class FitTest(unittest.TestCase):
    def prepare(self, src, size, mode='Full'):
        self.source = src
        self.image = src.capture(mode)[0]
        self.expected = consume(self.stream())
        self.layout = geometry(self.expected, size)
        self.dest = Spare(size, src.sector)
        self.original = bytearray(self.layout['oldDataSize'])
        self.reports = []

        def send(pos, data):
            self.assertNotEqual(data, bytes(len(data)))
            self.assertTrue(0 <= pos <= len(self.original) - len(data))
            self.original[pos:pos + len(data)] = data
            return len(data)

        staged = stage_fit(self.expected, size, self.stream, send, self.reports.append)
        self.info = json.loads(json.dumps(staged))
        self.data = resize(self.original, self.info['dataSize'])

    def stream(self):
        return BytesIO(self.image)

    def read_data(self, pos, n):
        self.assertTrue(0 < n <= 4 * MiB and 0 <= pos <= len(self.data) - n)
        return bytes(self.data[pos:pos + n])

    def restore(self):
        return restore_fit(self.dest, self.expected, self.stream, self.info,
                           self.read_data, self.reports.append)

    def test_smaller_equal_slightly_larger_and_previous_free_tail(self):
        cases = [(512, 0, -MiB, 'Full'), (4096, 0, 0, 'Used'),
                 (512, 0, 512, 'Full'), (4096, 0, MiB, 'Full'),
                 (512, 3 * MiB, 0, 'Used'), (512, 2 * MiB, 8 * MiB, 'Full')]
        for sector, gap, delta, mode in cases:
            with self.subTest(sector=sector, gap=gap, delta=delta):
                src = fixture(sector, gap)
                size = src.size + delta
                original_hash = sha256(src.data).digest()
                self.prepare(src, size, mode)
                self.dest.data[:] = b'\xbc' * size
                self.assertEqual(self.original, src.data[9 * MiB:11 * MiB])
                result = self.restore()
                self.assertEqual(sha256(src.data).digest(), original_hash)
                self.assertTrue(result['verified'])
                self.assertTrue(all(not key.startswith('_') for key in result))
                self.assertEqual(result['fsSize'], 2 * MiB)
                self.assertEqual(result['dataGuid'], str(UUID(int=9)))
                self.assertEqual(result['swapGuid'], str(UUID(int=10)))
                self.assertEqual(result['dataSha256'], sha256(self.data).hexdigest())
                self.assertEqual(result['swapSha256'], sha256(src.data[11 * MiB:16 * MiB]).hexdigest())
                tail = size - sector - 16384
                swap = tail // MiB * MiB - 5 * MiB
                dest = self.dest.data
                self.assertEqual(self.dest.writes[-2:], [(tail, size - tail), (0, 16384 + 2 * sector)])
                self.assertEqual(dest[:458], src.data[:458])
                self.assertEqual(struct.unpack_from('<I', dest, 458)[0], size // sector - 1)
                self.assertEqual(dest[462:sector], src.data[462:sector])
                self.assertEqual(dest[2 * sector + 16384:9 * MiB],
                                 src.data[2 * sector + 16384:9 * MiB])
                self.assertEqual(dest[9 * MiB:swap], self.data)
                self.assertEqual(dest[swap:swap + 5 * MiB], src.data[11 * MiB:16 * MiB])
                self.assertFalse(any(dest[swap + 5 * MiB:tail]))
                original = gpt(src.read, src.info)
                target = gpt(self.dest.read, dict(src.info, Size=size))
                self.assertEqual(target[:8], original[:8])
                self.assertEqual(target[8:], [(9 * MiB, swap - 9 * MiB, 9, LINUX),
                                               (swap, 5 * MiB, 10, SWAP)])
                self.assertEqual(self.reports[0]['stage'], 'checking')
                self.assertEqual(self.reports[-1], dict(stage='comparing', position=size, total=size))

    def test_geometry_rejects_insufficient_capacity_or_invalid_usage(self):
        src = fixture()
        expected = consume(BytesIO(src.capture('Full')[0]))
        for size in (14 * MiB, 0, src.size + 1, -src.size, True):
            with self.subTest(size=size), self.assertRaises(ValueError):
                geometry(expected, size)
        for used in (None, -1, 0, MiB, 3 * MiB):
            candidate = deepcopy(expected)
            candidate['header']['partitions'][8]['used_bytes'] = used
            with self.subTest(used=used), self.assertRaises(ValueError):
                geometry(candidate, src.size - MiB)
        for total in (None, MiB, 3 * MiB):
            candidate = deepcopy(expected)
            candidate['header']['partitions'][8]['total_bytes'] = total
            with self.subTest(total=total), self.assertRaises(ValueError):
                geometry(candidate, src.size)
        large = geometry(expected, 3 * 2**40)
        self.assertEqual(large['fsSize'], large['oldDataSize'])
        self.assertEqual(large['swapOffset'] % MiB, 0)
        self.assertEqual(large['swapOffset'] + large['swapSize'], 3 * 2**40 - MiB)

    def test_stage_rejects_bad_layout_swap_label_digest_and_sender(self):
        for bad in ('mbr', 'swap', 'label', 'truncated', 'sender'):
            with self.subTest(bad=bad):
                src = fixture()
                if bad == 'mbr':
                    src.data[466] = 1
                if bad == 'swap':
                    src.data[11 * MiB + 4086] ^= 1
                if bad == 'label':
                    pos = 9 * MiB + 65536
                    src.data[pos + 299] ^= 1
                    src.data[pos:pos + 4096] = seal(src.data[pos:pos + 4096])
                self.image = src.capture('Full')[0]
                expected = consume(self.stream())
                if bad == 'truncated':
                    self.image = self.image[:-1]
                with self.assertRaises(ValueError):
                    stage_fit(expected, src.size, self.stream,
                              lambda pos, data: 0 if bad == 'sender' else None)

    def test_wrong_filesystem_or_stage_is_rejected_before_writing(self):
        src = fixture()
        self.prepare(src, src.size + MiB)
        before = deepcopy(self.info)
        for key, value in [('swapOffset', 0), ('targetSize', 1), ('_digest', '0' * 64),
                           ('fsUuid', str(UUID(int=1))), ('verified', False)]:
            self.info = dict(before, **{key: value})
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.restore()
        self.info = before
        self.data = self.original
        with self.assertRaises(ValueError):
            self.restore()
        with self.assertRaises(ValueError):
            restore_fit(self.dest, self.expected, self.stream, self.info, lambda p, n: b'')
        self.assertEqual(self.dest.writes, [])

    def test_changed_stream_or_short_staging_never_publishes_gpt(self):
        src = fixture()
        self.prepare(src, src.size)
        with self.assertRaises(ValueError):
            restore_fit(self.dest, self.expected, self.stream, self.info,
                        lambda p, n: b'' if not p else self.read_data(p, n))
        self.image = self.image[:-1]
        with self.assertRaises(ValueError):
            self.restore()
        self.assertFalse(any(self.dest.data[:16384 + 1024]))
        self.assertFalse(any(self.dest.data[-16384 - 512:]))

    def test_readback_detects_corruption_across_entire_target(self):
        src = fixture()
        self.prepare(src, src.size)
        for pos in (0, 1024, 60000, 7 * MiB, 10 * MiB, 12 * MiB, 16 * MiB, src.size - 1):
            with self.subTest(pos=pos):
                self.dest = Spare(src.size, 512)

                def corrupt():
                    self.dest.flushes += 1
                    if self.dest.flushes == 3:
                        self.dest.data[pos] ^= 1

                self.dest.flush = corrupt
                with self.assertRaises(ValueError):
                    self.restore()
                self.assertEqual(self.dest.flushes, 3)


if __name__ == '__main__':
    unittest.main()
