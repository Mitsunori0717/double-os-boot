"""Sparse, authenticated DPAPI scratch file for a single Windows restore job."""
from bisect import bisect_right
import ctypes as c
import hmac
import json
import os
import re
import struct
import zlib

_MIB = 1024**2
_MAX = 4 * _MIB
# (logical offset, raw length, sealed length). A zero raw length marks
# the encrypted JSON trailer, whose offset is the logical size of the image.
_RECORD = struct.Struct('<QII')


class _Blob(c.Structure):
    _fields_ = [('size', c.c_uint32), ('data', c.c_void_p)]


if os.name == 'nt':
    _dpapi = c.WinDLL('crypt32', use_last_error=True, winmode=0x800)
    _free = c.WinDLL('kernel32', winmode=0x800).LocalFree
    _free.argtypes, _free.restype = [c.c_void_p], c.c_void_p
    for fn in (_dpapi.CryptProtectData, _dpapi.CryptUnprotectData):
        fn.argtypes = [c.POINTER(_Blob), c.c_void_p, c.POINTER(_Blob), c.c_void_p,
                       c.c_void_p, c.c_uint32, c.POINTER(_Blob)]


def _crypt(data, key, *, decrypt=False):
    fn = _dpapi.CryptUnprotectData if decrypt else _dpapi.CryptProtectData
    src = _Blob(len(data), c.cast(data, c.c_void_p))
    entropy = _Blob(len(key), c.cast(key, c.c_void_p))
    dst = _Blob()
    # Current user's DPAPI key, CRYPTPROTECT_UI_FORBIDDEN.
    if not fn(src, None, entropy, None, None, 1, dst):
        raise c.WinError(c.get_last_error())
    try:
        return c.string_at(dst.data, dst.size)
    finally:
        c.memset(dst.data, 0, dst.size)
        _free(dst.data)


def _unseal(data, key, limit):
    stream = zlib.decompressobj()
    raw = stream.decompress(_crypt(data, key, decrypt=True), limit + 1)
    if len(raw) > limit or not stream.eof or stream.unused_data:
        raise ValueError('Invalid compressed cache record')
    return raw


def _readonly(path, flags):
    # FILE_SHARE_READ only. Keep the same handle from HMAC check to final read.
    import _winapi
    import msvcrt
    handle = _winapi.CreateFile(path, _winapi.GENERIC_READ, 1, 0, _winapi.OPEN_EXISTING, 0, 0)
    try:
        return msvcrt.open_osfhandle(handle, os.O_RDONLY | os.O_BINARY)
    except BaseException:
        _winapi.CloseHandle(handle)
        raise


class _Cache:
    def __init__(self, path, token):
        if os.name != 'nt':
            raise OSError('Windows DPAPI is required')
        if not isinstance(token, str) or not re.fullmatch('[0-9a-f]{64}', token):
            raise ValueError('Invalid cache token')
        self._path, self._key = path, bytes.fromhex(token)

    def _mac(self):
        return hmac.new(self._key, b'EdgeBox/FitCache/v1\0', 'sha256')

    def __exit__(self, *args):
        self._last = None
        self._file.close()


class FitWriter(_Cache):
    def __init__(self, path, token, size):
        super().__init__(path, token)
        if type(size) is not int or not 0 < size < 2**64:
            raise ValueError('Invalid cache size')
        self.size = size

    def __enter__(self):
        self._end, self._hash = 0, self._mac()
        self._file = open(self._path, 'xb')
        return self

    def __exit__(self, *args):
        try:
            super().__exit__(*args)
        finally:
            if args[0] is not None:
                os.unlink(self._path)

    def _append(self, pos, length, raw):
        if self._hash is None:
            raise ValueError('Cache already finished')
        sealed = _crypt(zlib.compress(raw, 1), self._key)
        for part in (_RECORD.pack(pos, length, len(sealed)), sealed):
            self._file.write(part)
            self._hash.update(part)

    def write(self, pos, data):
        if (type(pos) is not int or pos < self._end or not isinstance(data, bytes)
                or not 0 < len(data) <= _MAX or pos + len(data) > self.size
                or data.count(0) == len(data)):
            raise ValueError('Invalid sparse cache extent')
        self._append(pos, len(data), data)
        self._end = pos + len(data)

    def finish(self, info):
        if not isinstance(info, dict):
            raise ValueError('Expected a cache metadata object')
        raw = json.dumps(info, ensure_ascii=False, separators=(',', ':'), allow_nan=False).encode()
        if len(raw) > _MIB:
            raise ValueError('Cache metadata too large')
        self._append(self.size, 0, raw)
        self._file.write(self._hash.digest())
        self._hash = None
        self._file.flush()
        os.fsync(self._file.fileno())


class FitReader(_Cache):
    def __enter__(self):
        self._file = open(self._path, 'rb', opener=_readonly)
        try:
            self._index, self._last = [], None
            self._verify()
            return self
        except BaseException:
            self._file.close()
            raise

    def _exact(self, length):
        data = self._file.read(length)
        if len(data) != length:
            raise ValueError('Incomplete cache file')
        return data

    def _verify(self):
        digest, end = self._mac(), 0
        while True:
            head = self._exact(_RECORD.size)
            pos, length, count = _RECORD.unpack(head)
            if pos < end or length > _MAX or not 0 < count <= _MAX + _MIB:
                raise ValueError('Invalid cache record')
            offset = self._file.tell()
            data = self._exact(count)
            digest.update(head)
            digest.update(data)
            if not length:
                break
            self._index.append((pos, length, offset, count))
            end = pos + length
        if not hmac.compare_digest(self._exact(digest.digest_size), digest.digest()) or self._file.read(1):
            raise ValueError('Cache authentication failed')
        info = json.loads(_unseal(data, self._key, _MIB))
        if not pos or not isinstance(info, dict):
            raise ValueError('Invalid cache metadata')
        self.size, self.info = pos, info

    def read(self, pos, n):
        if (self._file.closed or type(pos) is not int or type(n) is not int or
                pos < 0 or not 0 <= n <= _MAX or pos + n > self.size):
            raise ValueError('Invalid cache read')
        result = bytearray(n)
        i = max(0, bisect_right(self._index, (pos, _MAX + 1)) - 1)
        while i < len(self._index):
            start, length, offset, count = self._index[i]
            if start >= pos + n:
                break
            lo, hi = max(start, pos), min(start + length, pos + n)
            if lo < hi:
                if self._last is None or self._last[0] != i:
                    self._file.seek(offset)
                    raw = _unseal(self._exact(count), self._key, length)
                    if len(raw) != length:
                        raise ValueError('Invalid cache extent size')
                    self._last = (i, raw)
                result[lo-pos:hi-pos] = self._last[1][lo-start:hi-start]
            i += 1
        return bytes(result)
