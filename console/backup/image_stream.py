"""Versioned physical image: JSON, data extents, implied zeros and SHA-256."""
import hashlib
import json
import struct
import time

from disk_io import MiB, gpt, require
from ext_blocks import inspect_ext
from xfs_blocks import inspect_xfs
from btrfs_blocks import inspect_btrfs

MAGIC = b'EDGE-DISK-1\n'
RECORD = struct.Struct('<QI')
ZERO = bytes(4 * MiB)
LINUX = '0fc63daf-8483-4772-8e79-3d69d8477de4'
SWAP = '0657fd6d-a4ab-43c4-84e5-0933c84b4f4f'
EFI = 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b'
BIOS = '21686148-6449-6e6f-744e-656564454649'


def partition(read, start, length, kind, sparse):
    if kind == LINUX:
        matches = [(fn, row) for fn in (inspect_xfs, inspect_ext, inspect_btrfs)
                   if (row := fn(read, start, length, sparse=False))]
        if len(matches) == 1:
            fn, row = matches[0]
            return fn(read, start, length, sparse=True) if sparse else row
        if len(matches) > 1:
            return dict(filesystem='ambiguous', total_bytes=length, used_bytes=None,
                        free_bytes=None, skip_ranges=[], reason='複数の署名を検出。全領域を取得します。')
    row = dict(filesystem={SWAP:'swap', BIOS:'BIOS', EFI:'EFI'}.get(kind, 'unknown'),
               total_bytes=length, used_bytes=None, free_bytes=None, skip_ranges=[],
               reason='全領域を読み取り、ゼロだけのブロックを省略します。')
    if kind == EFI:
        b = read(start, 512)
        if b[82:90] == b'FAT32   ':
            unit, spc, reserve, fats = struct.unpack_from('<HBHB', b, 11)
            sectors, fat = struct.unpack_from('<II', b, 32)
            if (unit in (512, 1024, 2048, 4096) and spc and not spc & (spc - 1)
                    and reserve > 0 and fats in (1, 2) and 0 < fat * unit <= 8 * MiB
                    and reserve + fats * fat < sectors <= length // unit):
                count = (sectors - reserve - fats * fat) // spc
                if (count + 2) * 4 <= fat * unit:
                    table = read(start + reserve * unit, (count + 2) * 4)
                    unused = sum(x & 0xfffffff == 0 for x, in struct.iter_unpack('<I', table[8:]))
                    free = unused * unit * spc
                    row.update(filesystem='FAT32', total_bytes=sectors * unit,
                               used_bytes=sectors * unit - free, free_bytes=free)
    return row


def plan(read, disk, mode, *, fingerprint=None):
    parts = gpt(read, disk, fingerprint=fingerprint)
    skips, rows = [], []
    sector = disk['LogicalSectorSize']
    for start, length, number, kind in parts:
        row = partition(read, start, length, kind, mode == 'Used')
        cursor = start
        omitted = 0
        for offset, n in row.pop('skip_ranges'):
            require(mode == 'Used' and cursor <= offset and n > 0
                    and offset + n <= start + length and offset % sector == n % sector == 0,
                    'Invalid allocation map')
            cursor = offset + n
            # Avoid extra small reads on highly fragmented filesystems.
            if n >= 64 * 1024:
                skips.append((offset, n))
                omitted += n
        rows.append(dict(number=number, offset=start, size=length, omitted=omitted, **row))
    return rows, skips


def pack(stream, read, disk, mode, report, deadline, *, check_plan=None):
    require(disk['State'] == 'Off' and mode in ('Full', 'Used'), 'Source must be offline')
    before = hashlib.sha256()
    rows, skips = plan(read, disk, mode, fingerprint=before)
    if check_plan is not None:
        check_plan(rows)
    header = dict(source=disk, mode=mode, partitions=rows)
    encoded = json.dumps(header, ensure_ascii=False, sort_keys=True).encode('utf-8')
    require(0 < len(encoded) <= MiB, 'Unexpected header length')
    digest = hashlib.sha256()

    def emit(data):
        digest.update(data)
        if stream.write(data) != len(data):
            raise OSError('Incomplete output')

    emit(MAGIC + struct.pack('<I', len(encoded)) + encoded)
    position = read_bytes = saved = 0
    next_update = 0
    for end, omitted in skips + [(disk['Size'], 0)]:
        while position < end:
            now = time.monotonic()
            require(now < deadline, 'Acquisition time limit exceeded')
            if now >= next_update:
                report(dict(stage='reading', position=position, total=disk['Size'],
                            read_bytes=read_bytes, payload=saved, partitions=rows))
                next_update = now + 10
            count = min(len(ZERO), end - position)
            chunk = read(position, count)
            require(len(chunk) == count, 'Short source read')
            if chunk != ZERO[:count]:
                emit(RECORD.pack(position, count))
                emit(chunk)
                saved += count
            position += count
            read_bytes += count
        position += omitted
    require(position == disk['Size'] and saved > 0, 'Incomplete capture')
    # Re-read both partition tables before writing a valid end marker.
    after = hashlib.sha256()
    gpt(read, disk, fingerprint=after)
    require(after.digest() == before.digest(), 'GPT changed')
    emit(RECORD.pack(position, 0))
    if stream.write(digest.digest()) != 32:
        raise OSError('Incomplete digest')
    stream.flush()
    report(dict(stage='captured', position=position, total=disk['Size'], read_bytes=read_bytes,
                payload=saved, partitions=rows, digest=digest.hexdigest()))
    return digest.hexdigest()


def consume(stream, *, destination=None, compare=False, expected=None, report=None):
    """A verify-only pass is mandatory before opening a physical destination."""
    digest = hashlib.sha256()

    def take(n):
        data = stream.read(n)
        require(len(data) == n, 'Truncated backup')
        digest.update(data)
        return data

    require(take(len(MAGIC)) == MAGIC, 'Unknown image format')
    length, = struct.unpack('<I', take(4))
    require(0 < length <= MiB, 'Invalid header size')
    header = json.loads(take(length))
    disk = header['source']
    size, sector = disk['Size'], disk['LogicalSectorSize']
    require(0 < size <= 2**60 and sector in (512, 4096) and size % sector == 0
            and header['mode'] in ('Full', 'Used') and disk['State'] == 'Off', 'Invalid geometry')
    if destination:
        require(expected and header == expected['header'] and destination.size == size
                and destination.sector == sector, 'Restoration target or source changed')

    stage = 'checking' if not destination else ('comparing' if compare else 'restoring')
    next_update = 0

    def progress(position):
        nonlocal next_update
        if report and time.monotonic() >= next_update:
            report(dict(stage=stage, position=position, total=size))
            next_update = time.monotonic() + 10

    def transfer(offset, data):
        # A single omitted extent may span hundreds of GiB. Report the
        # completed cursor before each chunk, never the end of a future gap.
        progress(offset)
        if compare:
            require(destination.read(offset, len(data)) == data, f'Read-back mismatch at {offset}')
        else:
            destination.write(offset, data)

    cursor = saved = records = 0
    while True:
        offset, n = RECORD.unpack(take(RECORD.size))
        require(cursor <= offset <= size - n and n <= len(ZERO)
                and offset % sector == n % sector == 0, 'Invalid extent')
        if not destination:
            progress(offset)
        if not records:
            require(offset == 0 and n >= sector + 8, 'Missing GPT')
        if not n:
            require(offset == size and records > 0, 'Missing end of disk')
            break
        if destination:
            while cursor < offset:
                zero = ZERO[:min(offset - cursor, len(ZERO))]
                transfer(cursor, zero)
                cursor += len(zero)
        data = take(n)
        if not records:
            require(offset == 0 and data[sector:sector+8] == b'EFI PART', 'Missing GPT')
        if destination:
            transfer(offset, data)
        cursor, saved, records = offset + n, saved + n, records + 1
    require(stream.read(32) == digest.digest() and not stream.read(1), 'Invalid backup digest')
    if expected:
        require(expected['digest'] == digest.hexdigest(), 'Image changed between passes')
    if destination:
        while cursor < size:
            zero = ZERO[:min(size - cursor, len(ZERO))]
            transfer(cursor, zero)
            cursor += len(zero)
    return dict(header=header, digest=digest.hexdigest(), payload=saved)
