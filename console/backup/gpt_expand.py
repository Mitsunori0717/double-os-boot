"""Restore an original image to a larger, caller-provided blank SSD."""
import hashlib
import re
import struct
import time
from uuid import UUID
import zlib

from btrfs_blocks import inspect_btrfs
from disk_io import MiB, gpt, require
from image_stream import LINUX, SWAP, ZERO, consume


def make_plan(read, disk, target_size):
    """Return sorted, disjoint (byte offset, bytes) patches for a larger disk.

    The input must have both GPT copies intact at the *original* geometry.
    Only the protective MBR length, headers and backup array location change.
    All partitions retain their size, start, ID, attributes and contents.
    """
    size, sector = disk['Size'], disk['LogicalSectorSize']
    require(type(size) is int and type(target_size) is int and type(sector) is int
            and sector in (512, 4096) and 0 < size < target_size < 2**63
            and size % sector == target_size % sector == 0, 'Invalid GPT expansion geometry')

    # Keep the exact metadata validated by gpt(), including the array bytes.
    blocks = {}

    def source(pos, length):
        require(0 < length <= size and 0 <= pos <= size - length, 'Invalid source range')
        data = read(pos, length)
        require(isinstance(data, (bytes, bytearray, memoryview)) and len(data) == length,
                'Short GPT read')
        blocks[pos, length] = bytes(data)
        return blocks[pos, length]

    original = gpt(source, disk)
    old_last, new_last = size // sector - 1, target_size // sector - 1
    mbr = bytearray(blocks[0, sector])
    require(mbr[446] == 0 and not any(mbr[462:510])
            and struct.unpack_from('<II', mbr, 454) == (1, min(old_last, 0xffffffff)),
            'Unsupported protective or hybrid MBR')
    struct.pack_into('<I', mbr, 458, min(new_last, 0xffffffff))

    # Restrict relocation to conventional GPT v1 headers and 16 KiB arrays.
    table_size = 128 * 128
    table_blocks = table_size // sector
    tail_size = table_size + sector
    require(target_size - size >= tail_size, 'New GPT overlaps old backup')
    primary = bytearray(blocks[sector, sector])
    secondary = bytearray(blocks[size - sector, sector])
    for header, table in ((primary, 2), (secondary, old_last - table_blocks)):
        require(struct.unpack_from('<I', header, 12)[0] == 92
                and not any(header[20:24]) and not any(header[92:])
                and any(header[56:72])
                and struct.unpack_from('<Q', header, 48)[0] == old_last - table_blocks - 1
                and struct.unpack_from('<QII', header, 72) == (table, 128, 128),
                'Unsupported GPT layout')

    struct.pack_into('<Q', primary, 32, new_last)
    struct.pack_into('<Q', secondary, 24, new_last)
    struct.pack_into('<Q', secondary, 72, new_last - table_blocks)
    for header in (primary, secondary):
        struct.pack_into('<Q', header, 48, new_last - table_blocks - 1)
        struct.pack_into('<I', header, 16, 0)
        struct.pack_into('<I', header, 16, zlib.crc32(header[:92]))

    entries = blocks[2 * sector, table_size]
    patches = [(0, bytes(mbr)), (sector, bytes(primary)),
               (size - tail_size, bytes(tail_size)),
               (target_size - tail_size, entries + bytes(secondary))]

    def projected(pos, length):
        for start, data in patches:
            if start <= pos and pos + length <= start + len(data):
                return data[pos - start:pos - start + length]
        # The only unchanged metadata is the original primary array.
        require((pos, length) == (2 * sector, table_size), 'Unexpected GPT projection range')
        return entries

    require(gpt(projected, dict(disk, Size=target_size)) == original,
            'Relocation changed the partition layout')
    return patches


def _growth_geometry(expected, target_size):
    header = expected['header']
    source, rows = header['source'], header['partitions']
    size, sector = source['Size'], source['LogicalSectorSize']
    require(type(size) is int and type(target_size) is int and type(sector) is int
            and sector in (512, 4096) and 0 < size < target_size < 2**63
            and size % sector == target_size % sector == 0, 'Invalid growth geometry')
    require(len(rows) == 10 and [r['number'] for r in rows] == list(range(1, 11))
            and rows[8]['filesystem'] == 'btrfs' and rows[9]['filesystem'] == 'swap'
            and sum(r['filesystem'] == 'swap' for r in rows) == 1,
            'Expected the Edge Box layout ending in Btrfs 9 and swap 10')
    data, swap = rows[8], rows[9]
    require(all(type(n) is int and n > 0 and n % MiB == 0
                for r in (data, swap) for n in (r['offset'], r['size']))
            and data['offset'] + data['size'] == swap['offset']
            and not swap.get('omitted'), 'Expected contiguous aligned data and swap')
    tail = 16384 + sector
    # A previous size-only relocation may have left space after the last
    # partition. Keep the new swap outside the entire original disk.
    require(swap['offset'] + swap['size'] <= size - tail,
            'Original swap overlaps GPT metadata')
    new_start = (target_size - tail) // MiB * MiB - swap['size']
    require(new_start >= size, 'Not enough space for a non-overlapping swap copy')
    return dict(dataNumber=9, dataOffset=data['offset'], oldDataSize=data['size'],
                dataSize=new_start - data['offset'], swapNumber=10, oldSwapOffset=swap['offset'],
                swapOffset=new_start, swapSize=swap['size'], targetSize=target_size)


def _growth_plan(read, expected, target_size):
    info = _growth_geometry(expected, target_size)
    header = expected['header']
    source, rows = header['source'], header['partitions']
    sector = source['LogicalSectorSize']
    parts = gpt(read, source)
    require([(p, n, i) for p, n, i, _ in parts] ==
            [(r['offset'], r['size'], r['number']) for r in rows]
            and parts[8][3] == LINUX and parts[9][3] == SWAP
            and all(kind != SWAP for _, _, _, kind in parts[:8]),
            'Partition metadata or GPT types differ from the expected layout')

    data_start, data_length = info['dataOffset'], info['oldDataSize']
    sb = read(data_start + 65536, 4096)
    fs = inspect_btrfs(read, data_start, data_length)
    require(fs and not fs['reason'] and fs['total_bytes'] == data_length == rows[8]['total_bytes']
            and len(sb) == 4096 and sb[299:555].split(b'\0')[0] == b'VAR_FIELD'
            and any(sb[32:48]) and sb[32:48] == sb[283:299]
            and struct.unpack_from('<Q', sb, 209)[0] == data_length
            and struct.unpack_from('<Q', sb, 201)[0] > 0, 'Invalid VAR_FIELD superblock')
    info.update(fsSize=fs['total_bytes'], fsUuid=str(UUID(bytes=sb[32:48])),
                deviceId=struct.unpack_from('<Q', sb, 201)[0])
    swap_header = read(info['oldSwapOffset'], 4096)
    require(len(swap_header) == 4096 and swap_header[-10:] == b'SWAPSPACE2',
            'Expected Linux swap signature on partition 10')

    mbr, (_, primary), erase, (tail_pos, tail) = make_plan(read, source, target_size)
    entries = bytearray(tail[:-sector])

    def guid(index):
        start = index * 128 + 16
        return str(UUID(bytes_le=bytes(entries[start:start + 16])))

    info.update(dataGuid=guid(8), swapGuid=guid(9))
    # GPT entries 9 and 10 are the only modified records. Keep both partition
    # GUIDs, type GUIDs, flags, names and the start of VAR_FIELD byte-for-byte.
    new_swap = info['swapOffset']
    struct.pack_into('<Q', entries, 8 * 128 + 40, new_swap // sector - 1)
    struct.pack_into('<QQ', entries, 9 * 128 + 32, new_swap // sector,
                     (new_swap + info['swapSize']) // sector - 1)
    entries = bytes(entries)

    def updated(raw):
        h = bytearray(raw)
        struct.pack_into('<I', h, 88, zlib.crc32(entries))
        struct.pack_into('<I', h, 16, 0)
        struct.pack_into('<I', h, 16, zlib.crc32(h[:92]))
        return bytes(h)

    patches = [mbr, (sector, updated(primary)), (2 * sector, entries), erase,
               (tail_pos, entries + updated(tail[-sector:]))]

    def projected(pos, length):
        for start, block in patches:
            if start <= pos and pos + length <= start + len(block):
                return block[pos - start:pos - start + length]
        raise ValueError('Unexpected projected GPT range')

    expanded = parts[:8] + [(data_start, info['dataSize'], 9, LINUX),
                            (new_swap, info['swapSize'], 10, SWAP)]
    require(gpt(projected, dict(source, Size=target_size)) == expanded,
            'Proposed GPT changed an unexpected partition')
    return info, patches, expanded


def plan_growth(read, expected, target_size):
    """Inspect a source image using absolute byte reads. Never write or resize."""
    return _growth_plan(read, expected, target_size)[0]


class _OriginalRange:
    """Present the original geometry to consume, also tracking long zero runs."""

    def __init__(self, disk, size, report):
        self.disk = disk
        self.size = size
        self.sector = disk.sector
        self.report = report
        self.next_update = 0

    def progress(self, stage, pos):
        if self.report and time.monotonic() >= self.next_update:
            self.report(dict(stage=stage, position=pos, total=self.disk.size))
            self.next_update = time.monotonic() + 10

    def read(self, pos, n):
        require(0 < n <= self.size and 0 <= pos <= self.size - n, 'Invalid image read')
        self.progress('comparing', pos)
        return self.disk.read(pos, n)

    def write(self, pos, data):
        n = len(data)
        require(0 < n <= self.size and 0 <= pos <= self.size - n, 'Invalid image write')
        self.progress('restoring', pos)
        # Only omit a zero write after checking the current bytes. The second
        # pass independently verifies even the blocks skipped by this branch.
        if data != ZERO[:n] or not self.is_zero(pos, data):
            self.disk.write(pos, data)

    def is_zero(self, pos, zeros):
        current = self.disk.read(pos, len(zeros))
        require(len(current) == len(zeros), 'Short zero-range read')
        return current == zeros

    def check_extra_space(self, compare):
        for pos in range(self.size, self.disk.size, len(ZERO)):
            self.progress('comparing' if compare else 'restoring', pos)
            zeros = ZERO[:min(len(ZERO), self.disk.size - pos)]
            if not self.is_zero(pos, zeros):
                require(not compare, f'Nonzero expanded space at {pos}')
                self.disk.write(pos, zeros)


class _GrowthPreview:
    """Capture only GPT and FS metadata and a digest of the swap contents."""

    def __init__(self, expected, geometry):
        source = expected['header']['source']
        self.size, self.sector = source['Size'], source['LogicalSectorSize']
        self.swap = geometry['oldSwapOffset']
        self.end = self.swap + geometry['swapSize']
        self.digest = hashlib.sha256()
        self.windows = [(0, bytearray(16384 + 2 * self.sector)),
                        (geometry['dataOffset'] + 65536, bytearray(4096)),
                        (self.swap, bytearray(4096)),
                        (self.size - 16384 - self.sector, bytearray(16384 + self.sector))]

    def write(self, pos, data):
        end = pos + len(data)
        for start, buf in self.windows:
            a, b = max(start, pos), min(start + len(buf), end)
            if a < b:
                buf[a - start:b - start] = data[a - pos:b - pos]
        a, b = max(self.swap, pos), min(self.end, end)
        if a < b:
            self.digest.update(data[a - pos:b - pos])

    def read(self, pos, n):
        for start, buf in self.windows:
            if start <= pos and pos + n <= start + len(buf):
                return bytes(buf[pos - start:pos - start + n])
        raise ValueError('Source GPT points outside expected metadata')


def _preview_growth(expected, target_size, open_stream, report):
    # Fail before disk writes even if the source image has a valid stream hash
    # but an unsafe partition layout, a bad filesystem or ambiguous metadata.
    sink = _GrowthPreview(expected, _growth_geometry(expected, target_size))

    def progress(fields):
        if report:
            report(dict(fields, stage='checking'))

    with open_stream() as stream:
        consume(stream, destination=sink, expected=expected, report=progress)
    return _growth_plan(sink.read, expected, target_size), sink.digest.hexdigest()


def _finish_growth(disk, expected, preview, view):
    source = expected['header']['source']
    plan, digest = preview
    require(_growth_plan(disk.read, expected, disk.size) == plan, 'Restored GPT or Btrfs changed')
    info, patches, expanded = plan
    old, new, length = info['oldSwapOffset'], info['swapOffset'], info['swapSize']

    def chunks(start, count, stage):
        for offset in range(0, count, len(ZERO)):
            view.progress(stage, start + offset)
            yield offset, min(len(ZERO), count - offset)

    def fetch(start, offset, n):
        data = disk.read(start + offset, n)
        require(len(data) == n, 'Short swap read')
        return data

    # Keep the entire original swap intact until its replacement has been
    # verified against the authenticated image, and both new GPTs are durable.
    for offset, n in chunks(new, length, 'restoring'):
        data = fetch(old, offset, n)
        if data != ZERO[:n]:
            disk.write(new + offset, data)
    disk.flush()
    moved = hashlib.sha256()
    for offset, n in chunks(new, length, 'comparing'):
        moved.update(fetch(new, offset, n))
    require(moved.hexdigest() == digest, 'Moved swap does not match source image')

    mbr, primary, table, old_tail, secondary = patches
    layout = dict(source, Size=disk.size)

    def check_blocks(records):
        for pos, data in records:
            require(disk.read(pos, len(data)) == data, f'GPT read-back mismatch at {pos}')

    disk.write(*secondary)
    disk.flush()
    check_blocks([secondary])
    for record in (table, primary, mbr):
        disk.write(*record)
    disk.flush()
    check_blocks([mbr, primary, table, secondary])
    require(gpt(disk.read, layout) == expanded, 'Grown GPT verification failed')

    # The old swap and any unallocated gap behind it now belong to VAR_FIELD.
    # The extension beyond the previous disk size already passed two full
    # zero checks and has not been touched below the new swap start.
    disk.write(*old_tail)
    for offset, n in chunks(old, old_tail[0] - old, 'restoring'):
        if fetch(old, offset, n) != ZERO[:n]:
            disk.write(old + offset, ZERO[:n])
    disk.flush()
    final = hashlib.sha256()
    for offset, n in chunks(old, source['Size'] - old, 'comparing'):
        require(fetch(old, offset, n) == ZERO[:n], 'Old swap or unallocated data remains')
    for offset, n in chunks(new, length, 'comparing'):
        final.update(fetch(new, offset, n))
    require(final.hexdigest() == digest, 'Moved swap changed after GPT update')
    check_blocks(patches)
    require(gpt(disk.read, layout) == expanded, 'Final GPT verification failed')
    if view.report:
        view.report(dict(stage='comparing', position=disk.size, total=disk.size))
    return dict(info, verified=True, swapSha256=digest)


def restore_larger(disk, expected, open_stream, report=None, *, grow_data=False):
    """Restore a previously verified image on an exclusive, validated spare.

    The caller checks target identity, ensures it is blank and offline and
    opens it for writing. The original backup and its saved source header
    keep their original geometry. By default only the target GPT is relocated.
    With grow_data=True, extend partition 9 and move partition 10. Resizing
    the Btrfs filesystem itself is a separate, subsequent Linux operation.
    """
    source = expected['header']['source']
    size, sector = source['Size'], source['LogicalSectorSize']
    require(disk.destination is True and type(size) is int and type(disk.size) is int
            and type(sector) is int and sector in (512, 4096) and sector == disk.sector
            and 0 < size < disk.size < 2**63 and size % sector == disk.size % sector == 0
            and disk.size - size >= 16384 + sector, 'Invalid larger restore destination')
    require(isinstance(expected.get('digest'), str) and re.fullmatch('[0-9a-f]{64}', expected['digest']),
            'Missing verified image digest')

    require(type(grow_data) is bool, 'Invalid data growth option')
    if grow_data:
        preview = _preview_growth(expected, disk.size, open_stream, report)
    view = _OriginalRange(disk, size, report)
    for compare in (False, True):
        view.next_update = 0
        with open_stream() as stream:
            consume(stream, destination=view, expected=expected, compare=compare)
        view.check_extra_space(compare)
        if not compare:
            disk.flush()

    if grow_data:
        return _finish_growth(disk, expected, preview, view)

    # Build the patch from the bytes actually read back. Write and verify
    # the new backup first, then change the primary and retire the old copy.
    original = gpt(disk.read, source)
    patches = make_plan(disk.read, source, disk.size)
    pos, data = patches[-1]
    disk.write(pos, data)
    disk.flush()
    require(disk.read(pos, len(data)) == data, 'Backup GPT write failed')
    for pos, data in patches[:-1]:
        disk.write(pos, data)
    disk.flush()
    for pos, data in patches:
        require(disk.read(pos, len(data)) == data, f'GPT read-back mismatch at {pos}')
    require(gpt(disk.read, dict(source, Size=disk.size)) == original,
            'Expanded GPT partition mismatch')
    if report:
        report(dict(stage='comparing', position=disk.size, total=disk.size))
