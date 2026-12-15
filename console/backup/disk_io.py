"""Bounded Windows disk I/O. No mount, initialization or online/offline changes."""
import ctypes as c
from ctypes import wintypes as w
import os
import struct
from uuid import UUID
import zlib

MiB = 1024**2


def require(cond, message):
    if not cond:
        raise ValueError(message)


class PhysicalDisk:
    def __init__(self, disk, *, shared=False, destination=False):
        self.size = int(disk['Size'])
        self.sector = int(disk['LogicalSectorSize'])
        number = int(disk['Number' if destination else 'DiskNumber'])
        self.destination = destination
        require(os.name == 'nt' and self.sector in (512, 4096) and number >= 0
                and self.size > 0 and self.size % self.sector == 0, 'Invalid disk geometry')
        require(not destination or (not shared and disk['IsOffline'] is True),
                'An offline spare is required')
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
            length, = struct.unpack_from('<Q', self._ioctl(0x7405c))
            index = struct.unpack_from('<I', self._ioctl(0x2d1080), 4)[0]
            geom = self._ioctl(0x700a0)
            require(index == number and length == self.size and
                    struct.unpack_from('<I', geom, 20)[0] == self.sector,
                    'Physical disk or sector size changed')
            self._buffer = None
            if destination:
                version, _, attrs = struct.unpack_from('<IIQ', self._ioctl(0x700f0))
                require(version >= 16 and attrs & 3 == 1, 'Spare must remain offline and writable')
                desc = self._ioctl(0x2d1400, bytes(12))
                pos = struct.unpack_from('<I', desc, 24)[0]
                require(36 <= pos < len(desc), 'Spare serial unavailable')
                serial = desc[pos:].split(b'\0', 1)[0].decode('ascii').strip()
                require(serial and serial == disk['SerialNumber'].strip(),
                        'Spare serial changed')
                # A RAW target must still be empty at both ends after locking.
                for start in (0, self.size - MiB):
                    require(not any(self.read(start, MiB)), 'Spare is not blank')
        except BaseException:
            self.close()
            raise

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
