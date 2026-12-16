"""Restore an original image to a larger, caller-provided blank SSD."""
import re
import struct
import time
import zlib

from disk_io import gpt, require
from image_stream import ZERO, consume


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


def restore_larger(disk, expected, open_stream, report=None):
    """Restore a previously verified image on an exclusive, validated spare.

    The caller checks target identity, ensures it is blank and offline and
    opens it for writing. The original backup and its saved source header
    keep their original geometry. Only the target GPT is relocated.
    """
    source = expected['header']['source']
    size, sector = source['Size'], source['LogicalSectorSize']
    require(disk.destination is True and type(size) is int and type(disk.size) is int
            and type(sector) is int and sector in (512, 4096) and sector == disk.sector
            and 0 < size < disk.size < 2**63 and size % sector == disk.size % sector == 0
            and disk.size - size >= 16384 + sector, 'Invalid larger restore destination')
    require(isinstance(expected.get('digest'), str) and re.fullmatch('[0-9a-f]{64}', expected['digest']),
            'Missing verified image digest')

    view = _OriginalRange(disk, size, report)
    for compare in (False, True):
        view.next_update = 0
        with open_stream() as stream:
            consume(stream, destination=view, expected=expected, compare=compare)
        view.check_extra_space(compare)
        if not compare:
            disk.flush()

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
