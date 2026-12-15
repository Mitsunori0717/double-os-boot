"""Read-only ext superblock accounting and conservative offline allocation maps.

Layout: https://www.kernel.org/doc/html/latest/filesystems/ext4/index.html
Only the allocation metadata is checked. This does not replace e2fsck.
"""
from struct import pack, unpack_from


def _u16(data, off):
    return unpack_from("<H", data, off)[0]


def _u32(data, off):
    return unpack_from("<I", data, off)[0]


def _crc_entry(n):
    for _ in range(8):
        n = (n >> 1) ^ (0x82F63B78 if n & 1 else 0)
    return n


_CRC32C = tuple(map(_crc_entry, range(256)))


def _crc(data, seed=0xFFFFFFFF):
    # ext4 stores CRC32C without the final XOR.
    for byte in data:
        seed = _CRC32C[(seed ^ byte) & 255] ^ (seed >> 8)
    return seed


class _UnsafeMap(Exception):
    """A metadata problem, never an I/O failure."""


def _check(valid, message):
    if not valid:
        raise _UnsafeMap(message)


def _read(read_at, start, size):
    data = read_at(start, size)
    if len(data) != size:
        raise OSError("ext 管理情報の読み取りが途中で終了しました。")
    return data


def _has_super(group, sparse_super):
    if not sparse_super or group in (0, 1):
        return True
    for base in (3, 5, 7):
        n = group
        while n % base == 0:
            n //= base
        if n == 1:
            return True
    return False


def _free_runs(bits):
    """Iterate runs of set (free) bits, least significant block first."""
    cursor = 0
    while bits:
        zeros = (bits & -bits).bit_length() - 1
        bits >>= zeros
        ones = (bits ^ (bits + 1)).bit_length() - 1
        yield cursor + zeros, ones
        cursor += zeros + ones
        bits >>= ones


def _allocation_map(read_at, offset, sb, block, blocks, free):
    compat, incompat, ro = unpack_from("<III", sb, 0x5C)
    _check(_u16(sb, 0x3A) == 1 and not incompat & 4 and not ro & 0x10000
           and not _u32(sb, 0xE8) and not _u32(sb, 0x194),
           "正常終了を確認できないか、ファイルシステムにエラー記録があります。")
    _check(ro & 0x400, "割り当てビットマップにチェックサムがありません。")
    # Reject unknown features, external journals, META_BG, BIGALLOC, MMP,
    # SPARSE_SUPER2, snapshots and the legacy group-only checksum scheme.
    _check(not (compat & ~0x143C or incompat & ~0x3E6C2 or ro & ~0xA56B)
           and not _u32(sb, 0xE4) and _u32(sb, 0x4C) == 1
           and _u16(sb, 0x5A) == 0, "未対応の ext 機能または構成です。")
    first = _u32(sb, 0x14)
    bpg, clusters, ipg = unpack_from("<III", sb, 0x20)
    inode_size = _u16(sb, 0x58)
    _check(first == int(block == 1024) and _u32(sb, 0x18) == _u32(sb, 0x1C)
           and 0 < bpg == clusters <= block * 8 and bpg % 8 == 0
           and 0 < ipg <= block * 8 and ipg % 8 == 0
           and 128 <= inode_size <= block and block % inode_size == 0
           and ipg * inode_size % block == 0,
           "ブロックまたは inode の配置を確認できません。")
    groups = (blocks - first + bpg - 1) // bpg
    dsize = _u16(sb, 0xFE) if incompat & 0x80 else 32
    _check(0 < groups <= 131072 and groups * ipg == _u32(sb, 0)
           and dsize == (64 if incompat & 0x80 else 32),
           "グループ数または記述子サイズが未対応です。")
    gdt_blocks = (groups * dsize + block - 1) // block
    header = 1 + gdt_blocks + _u16(sb, 0xCE)
    _check(header <= min(blocks - first, bpg), "記述子テーブルの範囲が不正です。")
    table = _read(read_at, offset + (first + 1) * block, groups * dsize)
    seed = _u32(sb, 0x270) if incompat & 0x2000 else _crc(sb[0x68:0x78])
    itable_blocks = ipg * inode_size // block

    # FLEX_BG may place the maps or inode tables of many groups in another
    # group. Build one disjoint inventory before trusting any bit or UNINIT.
    metadata = []
    descriptors = []
    for g in range(groups):
        desc = table[g * dsize:(g + 1) * dsize]
        check = _crc(pack("<I", g) + desc[:30] + b"\0\0" + desc[32:], seed)
        _check(check & 0xFFFF == _u16(desc, 30),
               f"グループ {g} の記述子のチェックサムが不一致です。")
        start = first + g * bpg
        count = min(bpg, blocks - start)
        if _has_super(g, ro & 1):
            _check(header <= count, "複製スーパーブロックの範囲が不正です。")
            metadata.append((start, start + header))
        bitmap, imap, itable = unpack_from("<III", desc, 0)
        available = _u16(desc, 12)
        checksum = _u16(desc, 24)
        flags = _u16(desc, 18)
        if dsize == 64:
            bitmap |= _u32(desc, 32) << 32
            imap |= _u32(desc, 36) << 32
            itable |= _u32(desc, 40) << 32
            available |= _u16(desc, 44) << 16
            checksum |= _u16(desc, 56) << 16
        _check(not flags & ~7 and available <= count and not (g == 0 and flags & 2),
               f"グループ {g} の状態または空き容量が不正です。")
        metadata.extend([(bitmap, bitmap + 1), (imap, imap + 1),
                         (itable, itable + itable_blocks)])
        descriptors.append((start, count, bitmap, available, checksum, flags))

    metadata.sort()
    previous = first
    for left, right in metadata:
        _check(previous <= left and right <= blocks, "ext 管理領域に重複または範囲外の参照があります。")
        previous = right

    ranges = []
    index = counted = 0
    for g, (start, count, bitmap, available, checksum, flags) in enumerate(descriptors):
        # Include backup superblocks, reserved GDT and all cross-group metadata.
        required = 0
        while index < len(metadata) and metadata[index][0] < start + count:
            left, right = metadata[index]
            a, b = max(left, start), min(right, start + count)
            required |= ((1 << (b - a)) - 1) << (a - start)
            if right > start + count:
                break
            index += 1
        mask = (1 << count) - 1
        if flags & 2:  # BLOCK_UNINIT: no on-disk bitmap contents to trust.
            unused = mask ^ required
        else:
            raw = _read(read_at, offset + bitmap * block, block)
            check = _crc(raw[:bpg // 8], seed)
            _check((check if dsize == 64 else check & 0xFFFF) == checksum,
                   f"グループ {g} のビットマップのチェックサムが不一致です。")
            used = int.from_bytes(raw[:bpg // 8], "little")
            _check(used & required == required and (used | mask) == (1 << bpg) - 1,
                   f"グループ {g} の管理領域または末尾の割り当てが不正です。")
            unused = mask & ~used
        _check(unused.bit_count() == available,
               f"グループ {g} の空きブロック数が一致しません。")
        counted += available
        for pos, run in _free_runs(unused):
            begin = offset + (start + pos) * block
            if ranges and sum(ranges[-1]) == begin:
                begin, old = ranges.pop()
                ranges.append((begin, old + run * block))
            else:
                ranges.append((begin, run * block))
            _check(len(ranges) <= 250000, "空き領域の分割数が上限を超えました。")
    _check(counted == free, "空きブロックの合計がスーパーブロックと一致しません。")
    return ranges


def inspect_ext(read_at, offset, length, *, sparse=False):
    """Return ext allocation totals (including metadata), or None if not ext.

    read_at takes an absolute byte position and length. For sparse=True the
    caller must hold a stable, offline source for the entire imaging operation.
    skip_ranges is a list of (absolute byte position, length), never including
    the partition tail beyond the filesystem. A metadata failure discards *all*
    skips for the partition. I/O failures must abort the calling operation.
    """
    if offset < 0 or length < 0:
        raise ValueError("パーティションの範囲が不正です。")
    if length < 2048:
        return None
    sb = _read(read_at, offset + 1024, 1024)
    if _u16(sb, 0x38) != 0xEF53:
        return None
    compat, incompat, ro = unpack_from("<III", sb, 0x5C)
    kind = "ext4" if incompat & 0x2C0 or ro & 0x400 else ("ext3" if compat & 4 else "ext2")
    result = dict(filesystem=kind, total_bytes=None, used_bytes=None, free_bytes=None,
                  skip_ranges=[], reason="")
    try:
        if ro & 0x400:
            _check(sb[0x175] == 1 and _crc(sb[:1020]) == _u32(sb, 1020),
                   "スーパーブロックのチェックサムを確認できません。")
        log = _u32(sb, 0x18)
        _check(log <= 6, "ブロックサイズが不正です。")
        block = 1024 << log
        blocks, free = _u32(sb, 4), _u32(sb, 12)
        if incompat & 0x80:
            blocks |= _u32(sb, 0x150) << 32
            free |= _u32(sb, 0x158) << 32
        _check(0 <= free < blocks and 2048 <= blocks * block <= length,
               "ファイルシステムの容量がパーティションと一致しません。")
        result.update(total_bytes=blocks * block, used_bytes=(blocks - free) * block,
                      free_bytes=free * block)
        if sparse:
            holes = _allocation_map(read_at, offset, sb, block, blocks, free)
            _check(_read(read_at, offset + 1024, 1024) == sb,
                   "検査中に ext スーパーブロックが変わりました。")
            result["skip_ranges"] = holes
        elif _u16(sb, 0x3A) != 1 or incompat & 4 or ro & 0x10000:
            result["reason"] = "稼働中または要回復のため、使用量は記録時点の参考値です。"
    except _UnsafeMap as problem:
        result["reason"] = str(problem)
    return result
