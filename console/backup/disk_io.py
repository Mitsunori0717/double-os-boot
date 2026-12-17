"""Bounded Windows disk I/O. No mount, initialization or online/offline changes."""
import ctypes as c
from ctypes import wintypes as w
import hashlib
import os
import struct
from uuid import UUID
import zlib

MiB = 1024**2
# Bytes 0..439 of the same MBR template in signed Windows bootsect.exe
# and vdsutil.dll. No signature, partition table or per-device data included.
WINDOWS_MBR_SHA256 = '59019b8b59cffb325855cdc7716d38f8ce2112b9b027f2f8516992e2e686525b'


def require(cond, message):
    if not cond:
        raise ValueError(message)


def _require_spare(disk):
    require(disk.get('IsOffline') is True, '復元先 SSD がオフラインではありません。')
    if 'MbrSignature' in disk:
        signature = disk['MbrSignature']
        require(type(signature) is int and 0 < signature < 0xffffffff,
                '復元先の MBR ディスク署名が不正です。')
        require(all(type(disk.get(key)) is int for key in ('Number', 'Size', 'LogicalSectorSize')),
                '復元先 SSD の番号・容量・論理セクターサイズを確認できません。')
    require(isinstance(disk.get('SerialNumber'), str) and disk['SerialNumber'].strip(),
            '復元先 SSD のシリアル番号が指定されていません。')


def check_empty_mbr(disk: dict) -> str:
    require('MbrSignature' in disk, '復元先の MBR ディスク署名が指定されていません。')
    return _check_boundaries(disk)


def check_empty_raw(disk: dict) -> bool:
    require('MbrSignature' not in disk, '未初期化 SSD に MBR 署名は指定できません。')
    require(all(type(disk.get(key)) is int for key in ('Number', 'Size', 'LogicalSectorSize')),
            '復元先 SSD の番号・容量・論理セクターサイズを確認できません。')
    return _check_boundaries(disk) == 'raw'


def _check_boundaries(disk: dict) -> str:
    """Preflight only. The exclusive destination handle repeats every check."""
    _require_spare(disk)
    with PhysicalDisk(dict(disk, DiskNumber=disk['Number']), shared=True, destination=False) as drive:
        return drive._check_spare(disk, probe=True)


class PhysicalDisk:
    def __init__(self, disk, *, shared=False, destination=False):
        if destination:
            require(not shared, '復元先 SSD には排他アクセスが必要です。')
            _require_spare(disk)
        self.size = int(disk['Size'])
        self.sector = int(disk['LogicalSectorSize'])
        number = int(disk['Number' if destination else 'DiskNumber'])
        self.destination = destination
        require(os.name == 'nt' and self.sector in (512, 4096) and number >= 0
                and self.size > 0 and self.size % self.sector == 0,
                'ディスク番号・容量・論理セクターサイズを確認できません。')
        k = self.k = c.WinDLL('kernel32', use_last_error=True)
        k.CreateFileW.argtypes = [w.LPCWSTR, w.DWORD, w.DWORD, c.c_void_p,
                                  w.DWORD, w.DWORD, w.HANDLE]
        k.CreateFileW.restype = w.HANDLE
        k.CloseHandle.argtypes = [w.HANDLE]
        k.FlushFileBuffers.argtypes = [w.HANDLE]
        k.SetFilePointerEx.argtypes = [w.HANDLE, c.c_int64, c.c_void_p, w.DWORD]
        k.DeviceIoControl.argtypes = [w.HANDLE, w.DWORD, c.c_void_p, w.DWORD,
                                      c.c_void_p, w.DWORD, c.POINTER(w.DWORD), c.c_void_p]
        for fn in (k.ReadFile, k.WriteFile):
            fn.argtypes = [w.HANDLE, c.c_void_p, w.DWORD, c.POINTER(w.DWORD), c.c_void_p]
        self.handle = k.CreateFileW(r'\\.\PhysicalDrive' + str(number),
                                    0xc0000000 if destination else 0x80000000,
                                    3 if shared else 0, None, 3, 0, None)
        if self.handle == c.c_void_p(-1).value:
            raise c.WinError(c.get_last_error())
        try:
            length = self._ioctl(0x7405c)
            index = self._ioctl(0x2d1080)
            geom = self._ioctl(0x700a0)
            require(len(length) >= 8 and len(index) >= 8 and len(geom) >= 24
                    and struct.unpack_from('<Q', length)[0] == self.size
                    and struct.unpack_from('<I', index, 4)[0] == number
                    and struct.unpack_from('<I', geom, 20)[0] == self.sector,
                    'ディスク番号・容量・論理セクターサイズが選択時と一致しません。')
            self._buffer = None
            if destination:
                self._check_spare(disk)
        except BaseException:
            self.close()
            raise

    def _check_spare(self, disk, *, probe=False):
        status = self._ioctl(0x700f0)
        require(len(status) >= 16, '復元先 SSD の状態を取得できません。')
        version, _, attrs = struct.unpack_from('<IIQ', status)
        require(version >= 16 and attrs & 3 == 1,
                '復元先 SSD がオフラインかつ書き込み可能な状態ではありません。')
        desc = self._ioctl(0x2d1400, bytes(12))
        require(len(desc) >= 36, '復元先 SSD の機器情報を取得できません。')
        pos = struct.unpack_from('<I', desc, 24)[0]
        require(36 <= pos < len(desc), '復元先 SSD のシリアル番号を取得できません。')
        serial = desc[pos:].split(b'\0', 1)[0].strip()
        require(serial and serial.isascii() and serial.decode('ascii') == disk['SerialNumber'].strip(),
                '復元先 SSD のシリアル番号が選択時と一致しません。')

        # No other code, partition data, or metadata is accepted. Even a
        # change between permitted templates invalidates the write plan.
        require(self.size >= 2 * MiB, '復元先 SSD の先頭・末尾を個別に確認できません。')
        first = self.read(0, MiB)
        code = 'raw'
        if 'MbrSignature' in disk:
            code = 'zero'
            if first[:440] != bytes(440):
                require(hashlib.sha256(first[:440]).hexdigest() == WINDOWS_MBR_SHA256,
                        'MBR の起動コード領域に未対応のデータがあります。消去せずに確認してください。')
                code = 'windows'
            if not probe or 'MbrCode' in disk:
                require(disk.get('MbrCode', 'zero') == code, 'MBR の起動コードが確認時と異なります。')
            require(first[440:444] == struct.pack('<I', disk['MbrSignature']),
                    'MBR ディスク署名が選択時と一致しません。')
            require(first[444:510] == bytes(66) and first[510:512] == b'\x55\xaa',
                    'MBR の予約領域・パーティション表または末尾の識別子が空の MBR と一致しません。')
            require(first[512:] == bytes(MiB - 512), 'MBR に続く先頭 1 MiB 内にデータがあります。')
        else:
            require('MbrCode' not in disk, '未初期化 SSD に MBR の記録があります。')
            require(first == bytes(MiB), '未初期化 SSD の先頭 1 MiB にデータがあります。')
        require(self.read(self.size - MiB, MiB) == bytes(MiB),
                '復元先 SSD の末尾 1 MiB が空であることを確認できません。')
        return code

    def _ioctl(self, code, value=b''):
        out = c.create_string_buffer(4096)
        n = w.DWORD()
        if not self.k.DeviceIoControl(self.handle, code, value or None, len(value),
                                      out, len(out), c.byref(n), None):
            raise c.WinError(c.get_last_error())
        return out.raw[:n.value]

    def _transfer(self, write, offset, buf, n):
        require(0 <= offset <= self.size - n and 0 < n <= 32 * MiB
                and not (offset % self.sector or n % self.sector), 'Unaligned or oversized I/O')
        if not self.k.SetFilePointerEx(self.handle, offset, None, 0):
            raise c.WinError(c.get_last_error())
        count = w.DWORD()
        fn = self.k.WriteFile if write else self.k.ReadFile
        if not fn(self.handle, buf, n, c.byref(count), None):
            raise c.WinError(c.get_last_error())
        if count.value != n:
            raise OSError(f'Short physical I/O at {offset}')

    def _aligned(self, n):
        if self._buffer is None or len(self._buffer) < n + 4095:
            self._buffer = c.create_string_buffer(n + 4095)
        return (c.addressof(self._buffer) + 4095) & ~4095

    def read(self, offset, n):
        start = offset - offset % self.sector
        stop = ((offset + n + self.sector - 1) // self.sector) * self.sector
        require(0 < n and stop - start <= 32 * MiB, 'Invalid read')
        buf = self._aligned(stop - start)
        self._transfer(False, start, buf, stop - start)
        return c.string_at(buf + offset - start, n)

    def write(self, offset, data):
        require(self.destination, 'Read-only source')
        buf = self._aligned(len(data))
        c.memmove(buf, data, len(data))
        self._transfer(True, offset, buf, len(data))

    def flush(self):
        if not self.k.FlushFileBuffers(self.handle):
            raise c.WinError(c.get_last_error())

    def close(self):
        if self.handle is not None:
            self.k.CloseHandle(self.handle)
            self.handle = None

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


def gpt(read, disk, *, fingerprint=None):
    """Use both GPT headers and arrays. Never infer an Edge Box partition by size."""
    size, sector = disk['Size'], disk['LogicalSectorSize']
    require(sector in (512, 4096) and size % sector == 0, 'Invalid sector size')
    last = size // sector - 1
    mbr = read(0, sector)
    if fingerprint is not None:
        fingerprint.update(mbr)
    require(mbr[510:512] == b'\x55\xaa' and mbr[450] == 0xee, 'Protective MBR missing')

    def copy(at, alternate):
        raw = bytearray(read(at * sector, sector))
        magic, revision, n, crc = struct.unpack_from('<8sIII', raw)
        require(magic == b'EFI PART' and revision == 65536 and 92 <= n <= sector,
                'Invalid GPT header')
        if fingerprint is not None:
            fingerprint.update(raw)
        raw[16:20] = bytes(4)
        require(zlib.crc32(raw[:n]) == crc, 'GPT header CRC mismatch')
        here, other, first, end, guid, table, count, stride, checksum = struct.unpack_from(
            '<QQQQ16sQIII', raw, 24)
        require((here, other) == (at, alternate) and 1 < first <= end < last and
                UUID(bytes_le=guid) == UUID(disk['DiskGuid']), 'GPT identity mismatch')
        require(1 <= count <= 4096 and stride in (128, 256, 512), 'Unsupported GPT layout')
        blocks = (count * stride + sector - 1) // sector
        require((at == 1 and table >= 2 and table + blocks <= first) or
                (at == last and table > end and table + blocks <= last), 'Invalid GPT bounds')
        entries = read(table * sector, count * stride)
        require(len(entries) == count * stride and zlib.crc32(entries) == checksum,
                'GPT table CRC mismatch')
        if fingerprint is not None:
            fingerprint.update(entries)
        return first, end, stride, entries

    primary = copy(1, last)
    require(primary == copy(last, 1), 'GPT copies differ')
    first, end, stride, entries = primary
    parts = []
    ids = set()
    for i in range(0, len(entries), stride):
        kind, uid, lo, hi = struct.unpack_from('<16s16sQQ', entries, i)
        if kind == bytes(16):
            continue
        require(uid != bytes(16) and uid not in ids and first <= lo <= hi <= end,
                'Invalid GPT partition')
        ids.add(uid)
        parts.append((lo * sector, (hi - lo + 1) * sector, 1 + i // stride,
                      str(UUID(bytes_le=kind))))
    parts.sort()
    require(parts and all(a[0] + a[1] <= b[0] for a, b in zip(parts, parts[1:])),
            'Missing or overlapping partitions')
    return parts
