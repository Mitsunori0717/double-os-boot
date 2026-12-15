"""Checked read-only file extraction for the pinned dissect.btrfs 1.10.

Only single-device SINGLE/DUP with CRC32C, on a stable offline partition.
dissect locates the inodes. Its generic file stream can silently synthesize
zeros after an incomplete walk, so inspect EXTENT_DATA and the checksum tree
directly. Nothing here opens a device or imports the optional reader.
"""
from bisect import bisect_right
import stat
from struct import unpack_from
import zlib

if __package__:
    from .ext_blocks import _crc
else:
    from ext_blocks import _crc


_BATCH = 1024 * 1024
_MAX_COMPRESSED = 128 * 1024
_CSUM_OBJECT = (1 << 64) - 10  # BTRFS_EXTENT_CSUM_OBJECTID, disk keys are unsigned


def _check(ok, reason):
    # dissect's Cursor.iter catches ValueError as an end-of-tree marker.
    if not ok:
        raise OSError("Btrfs: " + reason)


def _u32(raw, offset=0):
    return unpack_from("<I", raw, offset)[0]


def _u64(raw, offset):
    return unpack_from("<Q", raw, offset)[0]


def _crc32c(raw):
    return _crc(raw) ^ 0xffffffff


def _exact(fh, pos, length):
    fh.seek(pos)
    data = fh.read(length)
    _check(data is not None and len(data) == length, "読み取りが途中で終了しました。")
    return data


def _location(fs, address, length, kind):
    """Validate an extent, including preallocation, without reading its bytes."""
    stream = fs._logical_fh
    index = bisect_right(stream._chunk_offsets, address) - 1
    _check(index >= 0 and address % fs.sector_size == length % fs.sector_size == 0,
           "論理アドレスまたはセクタ境界が不正です。")
    chunk = stream.chunks[index]
    delta = address - chunk.offset
    _check(0 <= delta <= chunk.length - length and int(chunk.type) in (kind, kind | 32)
           and len(chunk.stripes) == (2 if int(chunk.type) & 32 else 1),
           "チャンク範囲外または未対応の配置です。")
    for stripe in chunk.stripes:
        _check(stripe.fh is fs.fhs[0] and stripe.dev_uuid.bytes == fs.sb.dev_item.uuid
               and 0 <= stripe.offset <= fs.sb.total_bytes - chunk.length
               and stripe.offset % fs.sector_size == 0,
               "チャンクのデバイスまたは配置が一致しません。")
    return chunk.stripes, delta


def _logical(fs, address, length, kind):
    """Read the exact logical range, without prefetching or gap filling."""
    stripes, delta = _location(fs, address, length, kind)
    result = None
    for stripe in stripes:
        raw = _exact(stripe.fh, stripe.offset + delta, length)
        _check(result is None or raw == result, "DUP の複製データが一致しません。")
        result = raw
    return result


def _node(fs, address):
    expected = fs._references.get(address)
    _check(expected is not None, "親ノードが確認できません。")
    generation, level, owner = expected
    raw = _logical(fs, address, fs.node_size, 2 if owner == 3 else 4)
    actual = _u64(raw, 88)
    shared = (owner == 5 or owner >= 256) and (actual == 5 or actual >= 256)
    _check(_crc32c(raw[32:]) == _u32(raw) and raw[32:48] == fs.sb.fsid
           and _u64(raw, 48) == address and 0 < generation == _u64(raw, 80) <= fs.sb.generation
           and (owner == actual or shared) and level == raw[100] <= 7,
           "管理ブロックの CRC32C・識別子・世代が一致しません。")
    count = _u32(raw, 96)
    step = 33 if level else 25
    limit = 101 + count * step
    empty_csum = not count and owner == 7 and level == 0
    _check((count or empty_csum) and limit <= len(raw), "ツリーの項目数が不正です。")
    end = len(raw)
    last = None
    for pos in range(101, limit, step):
        key = unpack_from("<QBQ", raw, pos)
        _check(last is None or last < key, "ツリーのキー順が不正です。")
        last = key
        if level:
            child, gen = unpack_from("<QQ", raw, pos + 17)
            _check(0 < gen <= generation, "子ノードの世代が不正です。")
            reference = gen, level - 1, actual
        else:
            offset, size = unpack_from("<II", raw, pos + 17)
            _check(limit <= 101 + offset == end - size, "ツリーの項目範囲が不正です。")
            end = 101 + offset
            if owner != 1 or key[1] != 132 or not (key[0] in (5, 7) or 256 <= key[0] < (1 << 64) - 255):
                continue
            _check(size >= 239, "ルート項目が短すぎます。")
            child = _u64(raw, end + 176)
            reference = _u64(raw, end + 160), raw[end + 238], key[0]
        old = fs._references.setdefault(child, reference)
        _check(old[:2] == reference[:2], "ツリーの世代または階層に矛盾があります。")
    return raw


def open_checked(Btrfs, fh):
    """Return a checked filesystem. fh must be relative to the partition."""
    sb = _exact(fh, 65536, 4096)
    sector, node_size = unpack_from("<II", sb, 144)
    _check(sb[64:72] == b"_BHRfS_M" and _u64(sb, 48) == 65536 and sb[196:198] == b"\0\0"
           and _crc32c(sb[32:]) == _u32(sb), "スーパーブロックの CRC32C または形式が不正です。")
    _check(_u64(sb, 136) == 1 and _u64(sb, 56) == 1 and not _u64(sb, 96)
           and not _u64(sb, 188) & ~0x37b and 0 < _u32(sb, 160) <= 2048
           and 4096 <= sector <= node_size <= 65536 and not sector & (sector - 1)
           and not node_size & (node_size - 1), "未対応の構成、異常フラグまたは未反映ログがあります。")

    class CheckedBtrfs(Btrfs):
        def __init__(self, file):
            self._references = {_u64(sb, 88): (_u64(sb, 164), sb[199], 3),
                                _u64(sb, 80): (_u64(sb, 72), sb[198], 1)}
            super().__init__(file)

        def _read_node(self, address):
            try:
                return _node(self, address)
            except ValueError as exc:
                raise OSError("Btrfs: 管理ブロックを読み取れません。") from exc

    fs = CheckedBtrfs(fh)
    _check(_exact(fh, 65536, 4096) == sb, "読み取り中に世代が変わりました。")
    # Keep runs of checksums, not a Python dictionary per sector.
    fs._csum_starts, fs._csums = [], []
    end = 0
    cursor = fs._open_tree(7).cursor()
    if not cursor._header.nritems:
        # Empty checksum roots are legal on inline-only filesystems.
        # Cursor.search in 1.10 cannot search an empty leaf.
        return fs
    for item, data in cursor.iter(_CSUM_OBJECT, 128, 0, ignore_offset=True):
        start = item.key.offset
        _check(start >= end and start % sector == 0 and len(data) == item.size
               and len(data) and len(data) % 4 == 0, "データ検査値の範囲が不正です。")
        fs._csum_starts.append(start)
        fs._csums.append(bytes(data))
        end = start + (len(data) // 4) * sector
    return fs


def _verified(fs, address, length):
    raw = _logical(fs, address, length, 1)
    sector = fs.sector_size
    view = memoryview(raw)
    for i in range(0, length, sector):
        j = bisect_right(fs._csum_starts, address + i) - 1
        _check(j >= 0, "データの検査値がありません。")
        index = (address + i - fs._csum_starts[j]) // sector * 4
        _check(index + 4 <= len(fs._csums[j]), "データの検査値が欠落しています。")
        _check(_crc32c(view[i:i + sector]) == _u32(fs._csums[j], index),
               "データの CRC32C が一致しません。")
    return raw


def _lzo_segment(src, expected):
    """Bounded LZO1X version 0, https://docs.kernel.org/staging/lzo.html."""
    out = bytearray()
    pos = 0

    def take(n):
        nonlocal pos
        pos += n
        _check(pos <= len(src), "LZO データが途中で終了しました。")
        return src[pos - n:pos]

    def length(code, mask):
        if code & mask:
            return code & mask
        n = mask
        while not (byte := take(1)[0]):
            n += 255
        return n + byte

    state = 0
    _check(src and src[0] != 17, "未対応の LZO バージョンです。")
    if src[0] > 17:
        n = take(1)[0] - 17
        out.extend(take(n))
        state = min(4, n)
    while True:
        code = take(1)[0]
        if code < 16 and state == 0:
            out.extend(take(3 + length(code, 15)))
            state = 4
            continue
        if code < 16:
            n = 3 if state == 4 else 2
            dist = (2049 if state == 4 else 1) + (code >> 2) + 4 * take(1)[0]
            state = code & 3
        elif code < 64:
            n = 2 + length(code, 7 if code < 32 else 31)
            word = int.from_bytes(take(2), "little")
            state = word & 3
            dist = (word >> 2) + (16384 + ((code & 8) << 11) if code < 32 else 1)
            if code < 32 and dist == 16384:
                _check(code == 17 and word == 0 and pos == len(src) and 0 < len(out) <= expected,
                       "LZO 終端または展開後の長さが不正です。")
                return out
        else:
            n = (code >> 5) + 1
            dist = 1 + ((code >> 2) & 7) + 8 * take(1)[0]
            state = code & 3
        _check(dist <= len(out) and len(out) + n + state <= expected,
               "LZO の参照範囲が不正です。")
        # Matching may overlap the output being produced.
        start = len(out) - dist
        block = out[start:start + n]
        out.extend((block * ((n + len(block) - 1) // len(block)))[:n])
        out.extend(take(state))


def _finish_extent(result, expected, sector, inline):
    # Linux btrfs_decompress_bio zero-fills the final partial sector after
    # successful decompression. Never pad inline data or an absent sector.
    # https://github.com/torvalds/linux/blob/master/fs/btrfs/compression.c
    n = len(result)
    _check(n == expected or (not inline and n > 0 and n + (-n) % sector == expected),
           "圧縮データの展開後の長さが一致しません。")
    return bytes(result).ljust(expected, b"\0")


def _decode(raw, encoding, expected, sector, inline):
    _check(0 < expected <= _MAX_COMPRESSED, "展開後の長さが範囲外です。")
    if encoding == 0:
        _check(len(raw) == expected, "インラインデータの長さが不正です。")
        return bytes(raw)
    if encoding == 1:
        z = zlib.decompressobj()
        try:
            result = z.decompress(raw, expected + 1)
        except zlib.error as exc:
            raise OSError("Btrfs: zlib データが不正です。") from exc
        _check(z.eof and len(z.unused_data) < (1 if inline else sector),
               "zlib 終端または展開後の長さが不正です。")
        return _finish_extent(result, expected, sector, inline)

    # https://github.com/torvalds/linux/blob/master/fs/btrfs/lzo.c
    _check(encoding == 2 and len(raw) >= 8, "未対応の圧縮方式または短い LZO ヘッダーです。")
    total = _u32(raw)
    _check(8 < total <= len(raw) and len(raw) - total < (1 if inline else sector)
           and (not inline or _u32(raw, 4) == total - 8),
           "LZO データの全長が不正です。")
    pos = 4
    result = bytearray()
    while pos < total:
        _check(pos + 4 <= total and len(result) < expected and len(result) % sector == 0,
               "LZO セグメントの位置が不正です。")
        n = _u32(raw, pos)
        pos += 4
        _check(0 < n <= sector + sector // 16 + 67 and pos + n <= total,
               "LZO セグメントの長さが不正です。")
        result.extend(_lzo_segment(raw[pos:pos + n], min(sector, expected - len(result))))
        pos += n
        pad = (-pos) % sector
        if 0 < pad < 4 and pos < total:
            _check(pos + pad <= total and not any(raw[pos:pos + pad]), "LZO 境界が不正です。")
            pos += pad
    return _finish_extent(result, expected, sector, inline)


def _zeros(n):
    while n:
        yield bytes(min(n, _BATCH))
        n -= min(n, _BATCH)


def _file_chunks(node):
    fs, inode = node.btrfs, node.inode
    sector, size = fs.sector_size, inode.size
    _check(stat.S_ISREG(inode.mode) and 0 <= size < 1 << 63, "通常ファイルではありません。")
    cursor = node.subvolume.tree.cursor()
    end = allocated = 0
    for item, raw in cursor.iter(node.inum, 108, 0, ignore_offset=True):
        pos = item.key.offset
        _check(len(raw) == item.size and len(raw) >= 21 and pos >= end and pos % sector == 0,
               "ファイルの領域が重複または破損しています。")
        gen, ram, compression, encryption, other, kind = unpack_from("<QQBBHB", raw)
        _check(gen <= fs.sb.generation and not encryption and not other and compression in (0, 1, 2),
               "未対応の形式または不正な世代のファイル領域です。")
        if kind == 0:  # inline data is protected by its metadata node
            _check(pos == 0 and 0 < ram <= sector and ram <= size, "インライン領域が不正です。")
            yield _decode(raw[21:], compression, ram, sector, True)
            end = allocated = ram
            continue
        _check(kind in (1, 2) and len(raw) == 53, "未対応のファイル領域です。")
        disk, stored, offset, length = unpack_from("<QQQQ", raw, 21)
        _check(length and (disk | stored | offset | length) % sector == 0 and pos + length < 1 << 64,
               "ファイル領域のセクタ境界が不正です。")
        if pos > end:
            _check(fs.sb.incompat_flags & 0x200, "ファイル領域の途中が欠落しています。")
            yield from _zeros(min(size, pos) - min(size, end))
        end = pos + length
        count = max(0, min(size, end) - pos)
        if disk == 0:
            _check(kind == 1 and stored == offset == compression == 0, "空き領域の情報が不正です。")
            yield from _zeros(count)
            continue
        allocated += length
        _check(stored and offset + length <= ram and (compression or ram == stored),
               "ファイル領域のサイズが不正です。")
        _location(fs, disk, stored, 1)
        if kind == 2:  # preallocation has no written contents
            _check(not compression, "圧縮された予約領域は扱えません。")
            yield from _zeros(count)
            continue
        _check(not inode.flags & 1, "NODATASUM のためファイルの検査値を確認できません。")
        if compression:
            _check(stored <= _MAX_COMPRESSED, "圧縮領域が大きすぎます。")
            data = _decode(_verified(fs, disk, stored), compression, ram, sector, False)
            if count:
                yield data[offset:offset + count]
        else:
            for i in range(0, count, _BATCH):
                n = min(_BATCH, count - i)
                yield _verified(fs, disk + offset + i, n + (-n) % sector)[:n]

    # nbytes counts mapped bytes (even preallocation) but not holes.
    _check(allocated == inode.nbytes, "inode の割当量とファイル領域が一致しません。")
    if end < size:
        _check(fs.sb.incompat_flags & 0x200, "ファイルの末尾が欠落しています。")
        yield from _zeros(size - end)


def iter_checked(node):
    """Yield a regular file's bytes. Exhaust before committing any output."""
    total = 0
    for data in _file_chunks(node):
        total += len(data)
        _check(total <= node.size, "ファイルサイズを超えました。")
        yield data
    _check(total == node.size, "ファイルサイズが一致しません。")
