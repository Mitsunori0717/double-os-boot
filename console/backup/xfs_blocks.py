"""Read-only XFS space accounting based on AG free-space headers.

Layout and CRC fields: Linux fs/xfs/libxfs/xfs_format.h and xfs_cksum.h.
The lazy free-block count in the primary superblock can be stale. Count only
the free extents recorded by AGFs, keeping internal log, btrees and AGFL as
occupied space for backup sizing. This is not a mounted filesystem's df.
"""
from struct import unpack_from


def _entry(n):
    for _ in range(8):
        n = (n >> 1) ^ (0x82F63B78 if n & 1 else 0)
    return n


_TABLE = tuple(map(_entry, range(256)))


def _checksum_ok(data, field):
    crc = 0xFFFFFFFF
    for byte in data[:field] + bytes(4) + data[field+4:]:
        crc = (crc >> 8) ^ _TABLE[(crc ^ byte) & 255]
    return crc ^ 0xFFFFFFFF == unpack_from("<I", data, field)[0]


def _read(read_at, start, size):
    data = read_at(start, size)
    if len(data) != size:
        raise OSError("XFS の管理情報が途中までしか読み取れませんでした。")
    return data


def inspect_xfs(read_at, offset, length, *, sparse=False):
    """Estimate allocated bytes in the data device, without mounting XFS.

    A damaged header makes the total unknown. Exceptions from read_at must
    propagate. Never infer free ranges from counters or a host VM Off state.
    """
    if offset < 0 or length < 0:
        raise ValueError("パーティションの範囲が不正です。")
    if length < 512:
        return None
    sb = _read(read_at, offset, 512)
    if sb[:4] != b"XFSB":
        return None
    result = dict(filesystem="XFS", total_bytes=None, used_bytes=None, free_bytes=None,
                  skip_ranges=[], reason="XFS の管理情報を検証できないため、全領域を保存します。")
    block, blocks, rtblocks = unpack_from(">IQQ", sb, 4)
    group_size, groups = unpack_from(">II", sb, 84)
    version, sector = unpack_from(">HH", sb, 100)
    version &= 15
    if (version not in (4, 5) or not 512 <= sector <= block <= 65536
            or block & (block - 1) or sector & (sector - 1)
            or not 0 < blocks * block <= length or not 0 < groups <= 65536
            or not (groups - 1) * group_size < blocks <= groups * group_size
            or sb[126]):  # mkfs in progress
        return result
    if sector > 512:
        sb = _read(read_at, offset, sector)
    if version == 5 and not _checksum_ok(sb, 224):
        return result
    incompat = unpack_from(">I", sb, 216)[0]
    uuid = sb[248:264] if version == 5 and incompat & 4 else sb[32:48]
    free = 0
    for number in range(groups):
        start = number * group_size
        count = min(group_size, blocks - start)
        if count * block < 4 * sector:
            return result
        agf = _read(read_at, offset + start * block + sector, sector)
        if unpack_from(">4sIII", agf) != (b"XAGF", 1, number, count):
            return result
        if version == 5 and (agf[64:80] != uuid or not _checksum_ok(agf, 216)):
            return result
        available, longest = unpack_from(">II", agf, 52)
        if not longest <= available < count:
            return result
        free += available
    result.update(total_bytes=blocks * block, used_bytes=(blocks - free) * block,
                  free_bytes=free * block)
    if rtblocks or not unpack_from(">Q", sb, 48)[0]:
        result["reason"] = "XFS に外部デバイスがあります。表示容量と保存範囲はこの区画内に限られます。"
    elif sparse:
        result["reason"] = "XFS のログと未割当範囲の整合性を保証できないため、全領域を保存します。"
    else:
        result["reason"] = "XFS の各割り当てグループの集計値です。稼働中は参考値です。"
    return result
