"""Fit a verified Edge Box image around a separately resized VAR_FIELD.

Only the caller opens the exclusive, offline spare. All source reads come from
the authenticated stream, including swap when the old and new ranges overlap.
"""
import hashlib
import re
import struct
import time
from uuid import UUID
import zlib

from btrfs_blocks import inspect_btrfs
from disk_io import MiB, gpt, require
from gpt_expand import _GrowthPreview
from image_stream import LINUX, SWAP, ZERO, consume


TABLE = 128 * 128


def geometry(expected, target_size):
    """Compute byte ranges only. Actual Btrfs shrinkability is checked in Linux."""
    header = expected['header']
    source, rows = header['source'], header['partitions']
    original, sector = source['Size'], source['LogicalSectorSize']
    require(type(original) is int and type(target_size) is int and type(sector) is int
            and sector in (512, 4096) and 0 < original <= 2**60 and 0 < target_size <= 2**60
            and original % sector == target_size % sector == 0, 'Invalid FIT disk geometry')
    require(len(rows) == 10 and [r['number'] for r in rows] == list(range(1, 11))
            and rows[8]['filesystem'] == 'btrfs' and rows[9]['filesystem'] == 'swap'
            and sum(r['filesystem'] == 'swap' for r in rows) == 1,
            'Expected Edge Box data 9 and swap 10')
    end = 2 * sector + TABLE
    for row in rows:
        start, length = row['offset'], row['size']
        require(type(start) is int and type(length) is int and start >= end and length > 0
                and start % sector == length % sector == 0, 'Invalid source partitions')
        end = start + length
    data, swap = rows[-2:]
    require(end <= original - TABLE - sector and not swap.get('omitted')
            and all(r['offset'] % MiB == r['size'] % MiB == 0 for r in (data, swap))
            and data['offset'] + data['size'] == swap['offset'], 'Unexpected source tail layout')
    new_swap = (target_size - TABLE - sector) // MiB * MiB - swap['size']
    new_size = new_swap - data['offset']
    used, total = data.get('used_bytes'), data.get('total_bytes')
    require(type(used) is int and type(total) is int and 0 < used <= total == data['size'],
            'Missing or invalid Btrfs usage')
    require(new_size > used, 'Spare is too small for VAR_FIELD and swap')
    return dict(dataNumber=9, dataOffset=data['offset'], oldDataSize=data['size'], fsSize=total,
                dataSize=new_size, swapNumber=10, oldSwapOffset=swap['offset'],
                swapOffset=new_swap, swapSize=swap['size'], targetSize=target_size)


def _filesystem(sb, length):
    """Validate the exact 4 KiB superblock whose FS and device IDs are used."""
    require(len(sb) == 4096, 'Short Btrfs superblock')
    fs = inspect_btrfs(lambda pos, n: sb, 0, length)
    require(fs and not fs['reason'] and sb[299:555].split(b'\0')[0] == b'VAR_FIELD'
            and any(sb[32:48]) and sb[32:48] == sb[283:299]
            and struct.unpack_from('<Q', sb, 209)[0] == fs['total_bytes']
            and struct.unpack_from('<Q', sb, 201)[0] > 0, 'Invalid VAR_FIELD superblock')
    return (str(UUID(bytes=sb[32:48])), struct.unpack_from('<Q', sb, 201)[0],
            fs['total_bytes'], fs['used_bytes'])


def _project(read, expected, info):
    """Construct both complete GPT copies, including the protective MBR."""
    header = expected['header']
    source, rows = header['source'], header['partitions']
    size, sector = source['Size'], source['LogicalSectorSize']
    parts = gpt(read, source)
    require([(p, n, i) for p, n, i, _ in parts] ==
            [(r['offset'], r['size'], r['number']) for r in rows]
            and parts[8][3] == LINUX and parts[9][3] == SWAP
            and all(kind != SWAP for _, _, _, kind in parts[:8]),
            'Unexpected GPT partition layout')
    old_last, last = size // sector - 1, info['targetSize'] // sector - 1
    mbr = bytearray(read(0, sector))
    require(mbr[446] == 0 and not any(mbr[462:510])
            and struct.unpack_from('<II', mbr, 454) == (1, min(old_last, 0xffffffff)),
            'Unsupported protective MBR')
    struct.pack_into('<I', mbr, 458, min(last, 0xffffffff))
    primary = bytearray(read(sector, sector))
    backup = bytearray(read(size - sector, sector))
    blocks = TABLE // sector
    for raw, table in ((primary, 2), (backup, old_last - blocks)):
        require(struct.unpack_from('<I', raw, 12)[0] == 92 and not any(raw[20:24])
                and not any(raw[92:]) and any(raw[56:72])
                and struct.unpack_from('<Q', raw, 48)[0] == old_last - blocks - 1
                and struct.unpack_from('<QII', raw, 72) == (table, 128, 128),
                'Unsupported source GPT')
    entries = bytearray(read(2 * sector, TABLE))
    for index, key in ((8, 'dataGuid'), (9, 'swapGuid')):
        pos = index * 128 + 16
        info[key] = str(UUID(bytes_le=bytes(entries[pos:pos + 16])))
    swap = info['swapOffset']
    struct.pack_into('<Q', entries, 8 * 128 + 40, swap // sector - 1)
    struct.pack_into('<QQ', entries, 9 * 128 + 32, swap // sector,
                     (swap + info['swapSize']) // sector - 1)
    struct.pack_into('<Q', primary, 32, last)
    struct.pack_into('<Q', backup, 24, last)
    struct.pack_into('<Q', backup, 72, last - blocks)
    for raw in (primary, backup):
        struct.pack_into('<Q', raw, 48, last - blocks - 1)
        struct.pack_into('<I', raw, 88, zlib.crc32(entries))
        struct.pack_into('<I', raw, 16, 0)
        struct.pack_into('<I', raw, 16, zlib.crc32(raw[:92]))
    front = bytes(mbr + primary + entries)
    tail = bytes(entries + backup)
    tail_at = info['targetSize'] - len(tail)

    def projected(pos, n):
        if 0 <= pos <= len(front) - n:
            return front[pos:pos + n]
        require(tail_at <= pos <= info['targetSize'] - n, 'Unexpected projected GPT range')
        return tail[pos - tail_at:pos - tail_at + n]

    fitted = parts[:8] + [(info['dataOffset'], info['dataSize'], 9, LINUX),
                          (swap, info['swapSize'], 10, SWAP)]
    require(gpt(projected, dict(source, Size=info['targetSize'])) == fitted,
            'Projected partition layout did not validate')
    return front, tail, fitted


class _Sink(_GrowthPreview):
    """Distribute the decoded image without buffering partitions on Windows."""

    def __init__(self, expected, info, send, copy):
        super().__init__(expected, info)
        self.info = info
        self.prefix = hashlib.sha256()
        self.send, self.copy = send, copy

    def write(self, pos, data):
        super().write(pos, data)
        end = pos + len(data)
        at = self.info['dataOffset']
        lo, hi = max(pos, 2 * self.sector + TABLE), min(end, at)
        if lo < hi:
            chunk = data[lo - pos:hi - pos]
            self.prefix.update(chunk)
            if self.copy:
                self.copy(lo, chunk)
        if self.send:
            lo, hi = max(pos, at), min(end, self.swap)
            if lo < hi:
                chunk = data[lo - pos:hi - pos]
                if chunk != ZERO[:len(chunk)]:
                    sent = self.send(lo - at, chunk)
                    require(sent is None or sent == len(chunk), 'Short staging write')
        if self.copy:
            lo, hi = max(pos, self.swap), min(end, self.end)
            if lo < hi:
                self.copy(self.info['swapOffset'] + lo - self.swap, data[lo - pos:hi - pos])


def _consume(expected, target_size, open_stream, send=None, copy=None, report=None):
    info = geometry(expected, target_size)
    require(isinstance(expected.get('digest'), str) and re.fullmatch('[0-9a-f]{64}', expected['digest']),
            'Missing verified image digest')
    sink = _Sink(expected, info, send, copy)
    with open_stream() as stream:
        consume(stream, destination=sink, expected=expected, report=report)
    sb = sink.read(info['dataOffset'] + 65536, 4096)
    uuid, devid, total, used = _filesystem(sb, info['oldDataSize'])
    row = expected['header']['partitions'][8]
    require(total == row['total_bytes'] and used == row['used_bytes'], 'Btrfs usage mismatch')
    require(sink.read(info['oldSwapOffset'], 4096)[-10:] == b'SWAPSPACE2',
            'Expected swap signature on partition 10')
    projection = _project(sink.read, expected, info)
    info.update(verified=True, fsUuid=uuid, fsSize=total, deviceId=devid,
                swapSha256=sink.digest.hexdigest(), _digest=expected['digest'],
                _prefixSha256=sink.prefix.hexdigest())
    return info, projection


def stage_fit(expected, target_size, open_stream, send, report=None):
    """Send VAR_FIELD only, relative to its start, into a new zero-filled staging file."""
    require(callable(send), 'Missing data staging sink')

    def progress(fields):
        if report:
            report(dict(fields, stage='checking'))

    return _consume(expected, target_size, open_stream, send=send, report=progress)[0]


def restore_fit(disk, expected, open_stream, info, read_data, report=None):
    """Write and verify a fitted image on a distinct, caller-validated blank SSD.

    The source image is streamed afresh. No existing contents on the destination
    are used as source data, even when relocating swap by less than its length.
    """
    source = expected['header']['source']
    layout = geometry(expected, disk.size)
    require(disk.destination is True and disk.sector == source['LogicalSectorSize']
            and info.get('verified') is True and all(info.get(k) == v for k, v in layout.items())
            and info.get('_digest') == expected['digest']
            and all(re.fullmatch('[0-9a-f]{64}', info.get(key, ''))
                    for key in ('_prefixSha256', 'swapSha256')), 'FIT stage or spare changed')
    at, length = layout['dataOffset'], layout['dataSize']
    swap, swap_size = layout['swapOffset'], layout['swapSize']
    front_end, tail_at = 2 * disk.sector + TABLE, disk.size - disk.sector - TABLE

    def staged(pos, n):
        data = read_data(pos, n)
        require(isinstance(data, (bytes, bytearray, memoryview)) and memoryview(data).nbytes == n,
                'Invalid resized data length')
        return bytes(data)

    # Check the adjusted Linux filesystem before touching any destination byte.
    sb = staged(65536, 4096)
    require(_filesystem(sb, length)[:3] == (info['fsUuid'], info['deviceId'], length),
            'VAR_FIELD was not fitted to the destination')
    next_update = 0

    def progress(stage, pos):
        nonlocal next_update
        if report and time.monotonic() >= next_update:
            report(dict(stage=stage, position=pos, total=disk.size))
            next_update = time.monotonic() + 10

    def transfer(pos, data):
        if pos < swap:
            progress('restoring', pos)
        if data == ZERO[:len(data)]:
            previous = disk.read(pos, len(data))
            require(len(previous) == len(data), 'Short destination read')
            if previous == data:
                return
        disk.write(pos, data)

    # Prefix includes every gap between the primary GPT, partitions 1–8 and
    # VAR_FIELD. Never copy the old swap location or the old backup GPT.
    current, (front, tail, fitted) = _consume(expected, disk.size, open_stream, copy=transfer)
    require(all(info.get(k) == v for k, v in current.items()), 'FIT source or plan changed')
    data_digest = hashlib.sha256()
    for pos in range(0, length, len(ZERO)):
        chunk = staged(pos, min(length - pos, len(ZERO)))
        if pos == 0:
            require(chunk[65536:65536 + 4096] == sb, 'Staged superblock changed')
        data_digest.update(chunk)
        transfer(at + pos, chunk)
    end = swap + swap_size
    if end < tail_at:
        transfer(end, ZERO[:tail_at - end])
    disk.flush()

    # Publish the two GPT copies only after all payload writes succeeded.
    disk.write(tail_at, tail)
    disk.flush()
    require(disk.read(tail_at, len(tail)) == tail, 'Backup GPT write failed')
    disk.write(0, front)
    disk.flush()

    def verify(start, stop, digest):
        actual = hashlib.sha256()
        for pos in range(start, stop, len(ZERO)):
            progress('comparing', pos)
            n = min(stop - pos, len(ZERO))
            chunk = disk.read(pos, n)
            require(len(chunk) == n, 'Short FIT read-back')
            actual.update(chunk)
        require(actual.hexdigest() == digest, f'FIT read-back mismatch at {start}')

    next_update = 0
    verify(front_end, at, current['_prefixSha256'])
    verify(at, swap, data_digest.hexdigest())
    verify(swap, end, current['swapSha256'])
    require(end == tail_at or disk.read(end, tail_at - end) == bytes(tail_at - end),
            'Unexpected nonzero data after swap')
    require(disk.read(0, len(front)) == front and disk.read(tail_at, len(tail)) == tail
            and gpt(disk.read, dict(source, Size=disk.size)) == fitted,
            'Final GPT validation failed')
    if report:
        report(dict(stage='comparing', position=disk.size, total=disk.size))
    result = {k: v for k, v in current.items() if not k.startswith('_')}
    result['dataSha256'] = data_digest.hexdigest()
    return result
