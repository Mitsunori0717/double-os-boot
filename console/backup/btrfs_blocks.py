"""Offline Btrfs chunk allocation scan. No mount, writes, or free-space tree.

See https://btrfs.readthedocs.io/en/latest/dev/On-disk-format.html and the
Linux UAPI btrfs_tree.h. Keep *entire* physical chunks, including both DUP
stripes. Reject ambiguous maps, unsupported profiles and log replay.
"""
from bisect import bisect_right
from struct import unpack_from

if __package__:
    from .ext_blocks import _crc
else:
    from ext_blocks import _crc


_MIRRORS = (64 << 10, 64 << 20, 256 << 30)
_MAGIC = b"_BHRfS_M"
_DATA, _SYSTEM, _META, _DUP = 1, 2, 4, 32
_HEADER = 101


class _UnsafeMap(Exception):
    pass


def _check(value, message):
    if not value:
        raise _UnsafeMap(message)


def _u64(data, pos):
    return unpack_from("<Q", data, pos)[0]


def _read(read_at, start, size):
    data = read_at(start, size)
    if len(data) != size:
        raise OSError("Btrfs 管理情報の読み取りが途中で終了しました。")
    return data


def _checksum(data):
    return unpack_from("<I", data)[0] == (_crc(data[32:]) ^ 0xFFFFFFFF)


def _super(sb, where):
    _check(sb[64:72] == _MAGIC and sb[196:198] == b"\0\0" and _checksum(sb)
           and _u64(sb, 48) == where,
           "Btrfs スーパーブロックの形式・位置・CRC32C を確認できません。")


def _chunk(key, data, device, sector, size):
    _check(key[:2] == (256, 0xE4) and len(data) >= 48, "チャンクの識別子または長さが不正です。")
    logical = key[2]
    length, owner, stripe, flags, _, _, minimum, count, sub = unpack_from("<QQQQIIIHH", data)
    kind = flags & ~_DUP
    _check(kind in (_SYSTEM, _META, _DATA) and count == (2 if flags & _DUP else 1)
           and len(data) == 48 + count * 32 and sub <= 1 and stripe == 65536
           and owner == 2 and minimum == sector and 0 < length <= size
           and logical % sector == length % sector == 0 and logical + length < (1 << 64),
           "未対応のチャンク形式または範囲です。")
    locations = []
    for i in range(count):
        devid, physical, uuid = unpack_from("<QQ16s", data, 48 + i * 32)
        _check(devid == _u64(device, 0) and uuid == device[66:82]
               and physical % sector == 0 and physical + length <= size,
               "チャンクのデバイスまたは物理配置が一致しません。")
        locations.append(physical)
    return logical, length, kind, tuple(locations)


def _validate_chunks(chunks):
    _check(chunks, "Btrfs チャンクがありません。")
    logical_end = 0
    physical = []
    for logical, length, _, locations in chunks:
        _check(logical >= logical_end, "論理チャンクが重複しています。")
        logical_end = logical + length
        physical.extend((start, start + length) for start in locations)
    physical.sort()
    _check(all(left[1] <= right[0] for left, right in zip(physical, physical[1:])),
           "物理チャンクが重複しています。")
    return physical


def _tree(read_at, sb, chunks, owner, root, generation, level):
    """Walk only the three trees needed to prove physical stripe ownership."""
    sector, nodesize = unpack_from("<II", sb, 144)
    starts = [c[0] for c in chunks]
    seen = set()

    def visit(address, gen, depth, low, high):
        index = bisect_right(starts, address) - 1
        _check(0 <= depth <= 7 and index >= 0 and address % sector == 0
               and 0 < gen <= _u64(sb, 72) and address not in seen and len(seen) < 8192,
               "Btrfs ツリーの参照・世代・深さを確認できません。")
        seen.add(address)
        logical, length, kind, locations = chunks[index]
        _check(kind == (_SYSTEM if owner == 3 else _META) and address + nodesize <= logical + length,
               "Btrfs ツリーの参照がチャンクの範囲外です。")
        node = read_at(locations[0] + address - logical, nodesize)
        _check(_checksum(node) and node[32:48] == sb[32:48] and _u64(node, 48) == address
               and _u64(node, 56) in (1, (1 << 56) | 1) and _u64(node, 80) == gen
               and _u64(node, 88) == owner and node[100] == depth,
               "Btrfs ツリーの CRC32C・識別情報・世代が一致しません。")
        if len(locations) == 2:
            _check(read_at(locations[1] + address - logical, nodesize) == node,
                   "Btrfs の DUP 複製が一致しません。")
        count = unpack_from("<I", node, 96)[0]
        step = 33 if depth else 25
        limit = _HEADER + step * count
        _check(count and limit <= nodesize, "Btrfs ツリーの項目数が不正です。")
        items = range(_HEADER, limit, step)
        keys = [unpack_from("<QBQ", node, p) for p in items]
        _check((low is None or keys[0] == low) and (high is None or keys[-1] < high)
               and all(a < b for a, b in zip(keys, keys[1:])),
               "Btrfs ツリーのキーの境界または順序が不正です。")
        end = nodesize
        for i, pos in enumerate(items):
            if depth:
                child, child_gen = unpack_from("<QQ", node, pos + 17)
                _check(child_gen <= gen, "Btrfs 子ノードの世代が不正です。")
                yield from visit(child, child_gen, depth - 1, keys[i],
                                 keys[i + 1] if i + 1 < count else high)
            else:
                off, n = unpack_from("<II", node, pos + 17)
                _check(limit <= off + _HEADER and off + _HEADER + n == end,
                       "Btrfs ツリーの項目範囲が不正です。")
                yield keys[i], node[off + _HEADER:end]
                end = off + _HEADER

    yield from visit(root, generation, level, None, None)


def _allocation_map(read_at, sb, offset):
    total, used = unpack_from("<QQ", sb, 112)
    sector, nodesize, leafsize, _, array_size = unpack_from("<IIIII", sb, 144)
    compat, ro, incompat = unpack_from("<QQQ", sb, 172)
    _check(not compat and not ro & ~0xF and not incompat & ~0x37B and _u64(sb, 56) == 1,
           "未対応の Btrfs 機能または異常フラグがあります。")
    _check(not _u64(sb, 96) and not _u64(sb, 104),
           "Btrfs のログが残っているため未割当領域を判定できません。")
    _check(sector in (4096, 8192, 16384, 32768, 65536) and nodesize == leafsize
           and sector <= nodesize <= 65536 and not nodesize & (nodesize - 1)
           and total % sector == used % sector == 0 and 0 < array_size <= 2048,
           "Btrfs のブロックサイズまたはチャンク配列サイズが未対応です。")
    device = sb[201:299]
    devid, dev_size, allocated = unpack_from("<QQQ", device)
    _check(devid and dev_size == total and used <= allocated <= total
           and device[82:98] == sb[32:48] and any(device[66:82]) and any(sb[32:48])
           and not _u64(device, 52), "Btrfs のデバイス情報が一致しません。")

    keep = [(0, 1 << 20)]  # partition boot area and primary superblock
    for position in _MIRRORS[1:]:
        if position + 4096 <= total:
            mirror = read_at(position, 4096)
            _super(mirror, position)
            _check(mirror[32:48] == sb[32:48] and mirror[56:] == sb[56:],
                   "Btrfs のスーパーブロック複製の世代または内容が一致しません。")
            keep.append((position, position + 65536))

    # Bootstrap the logical-to-physical mapping from the primary superblock.
    array = sb[0x32B:0x32B + array_size]
    system = []
    while array:
        _check(len(array) >= 65, "Btrfs システムチャンク配列が短すぎます。")
        n = 65 + unpack_from("<H", array, 61)[0] * 32
        item = _chunk(unpack_from("<QBQ", array), array[17:n], device, sector, total)
        _check(item[2] == _SYSTEM, "Btrfs システムチャンクの種類が不正です。")
        system.append(item)
        array = array[n:]
    system.sort()
    _validate_chunks(system)

    # The chunk tree must contain exactly the same system mapping and a
    # matching single-device inventory, including device bytes allocated.
    chunks = []
    found_device = False
    for key, data in _tree(read_at, sb, system, 3, _u64(sb, 88), _u64(sb, 164), sb[199]):
        if key == (1, 0xD8, devid):
            _check(not found_device and len(data) == 98 and data[:24] == device[:24]
                   and data[66:] == device[66:] and not _u64(data, 52),
                   "Btrfs デバイス項目がスーパーブロックと一致しません。")
            found_device = True
        else:
            _check(len(chunks) < 65536, "Btrfs チャンク数が上限を超えています。")
            chunks.append(_chunk(key, data, device, sector, total))
    physical = _validate_chunks(chunks)
    _check(found_device and [c for c in chunks if c[2] == _SYSTEM] == system
           and sum(end - start for start, end in physical) == allocated
           and sum(c[1] for c in chunks) >= used, "Btrfs チャンクの配置または合計が不一致です。")

    # Independently compare the reverse map from the device tree. Root items
    # start with a 160-byte inode, then generation, root_dirid and bytenr.
    dev_root = None
    for key, data in _tree(read_at, sb, chunks, 1, _u64(sb, 80), _u64(sb, 72), sb[198]):
        if key == (4, 0x84, 0):
            _check(len(data) >= 239, "Btrfs デバイスツリーの参照が短すぎます。")
            dev_root = (_u64(data, 176), _u64(data, 160), data[238])
    _check(dev_root, "Btrfs デバイスツリーを確認できません。")
    expected = {p: (3, 256, logical, length) for logical, length, _, stripes in chunks for p in stripes}
    for key, data in _tree(read_at, sb, chunks, 4, *dev_root):
        if key == (0, 0xF9, devid):  # device statistics
            continue
        _check(key[:2] == (devid, 0xCC) and len(data) == 48
               and expected.pop(key[2], None) == unpack_from("<QQQQ", data),
               "Btrfs の物理領域からの逆引きが一致しません。")
    _check(not expected, "Btrfs デバイスツリーに未確認の物理領域があります。")

    # Never skip any bytes in the partition tail beyond total_bytes.
    holes = []
    cursor = 0
    for start, end in sorted(keep + physical + [(total, total)]):
        if cursor < start:
            holes.append((offset + cursor, start - cursor))
        cursor = max(cursor, end)
    return holes


def inspect_btrfs(read_at, offset, length, *, sparse=False):
    """Return logical usage and optionally verified physical skip_ranges.

    sparse=True requires a stable offline source throughout imaging. No read
    failure becomes a zero range. Metadata validation failures force a full
    copy. 'free_bytes' is arithmetic headroom, not a df estimate.
    """
    if offset < 0 or length < 0:
        raise ValueError("パーティションの範囲が不正です。")
    if length < _MIRRORS[0] + 4096:
        return None
    sb = _read(read_at, offset + _MIRRORS[0], 4096)
    if sb[64:72] != _MAGIC:
        return None
    result = dict(filesystem="btrfs", total_bytes=None, used_bytes=None, free_bytes=None,
                  allocated_bytes=None, skip_ranges=[], reason="")
    try:
        _super(sb, _MIRRORS[0])
        total, used = unpack_from("<QQ", sb, 112)
        _check(_u64(sb, 136) == 1 and 0 < used <= total <= length,
               "単一デバイスの Btrfs または容量を確認できません。")
        result.update(total_bytes=total, used_bytes=used, free_bytes=total - used,
                      allocated_bytes=_u64(sb, 201 + 16))
        if sparse:
            def relative(pos, n):
                _check(0 <= pos and pos + n <= total, "Btrfs 管理情報が範囲外です。")
                return _read(read_at, offset + pos, n)

            result["skip_ranges"] = _allocation_map(relative, sb, offset)
            _check(relative(_MIRRORS[0], 4096) == sb, "検査中に Btrfs の世代が変わりました。")
        elif _u64(sb, 96) or _u64(sb, 104):
            result["reason"] = "Btrfs のログが残っているため、使用量は記録時点の参考値です。"
    except _UnsafeMap as problem:
        result.update(reason=str(problem), skip_ranges=[])
    return result
