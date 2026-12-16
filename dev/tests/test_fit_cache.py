"""Exercise the real user-scoped Windows DPAPI using disposable files only."""
import os
from pathlib import Path
import secrets
import sys
import tempfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / 'console/backup'))
import fit_cache as cache

CHUNK = 4 * 1024**2


@unittest.skipUnless(os.name == 'nt', 'Windows DPAPI required')
class CacheTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / '一時.cache'
        self.key = secrets.token_hex(32)

    def test_unaligned_sparse_random_access_and_chunk_reuse(self):
        info = {'status': '完了', 'measures': [True, None, 2**42]}
        block = b'\x00ABC' * (CHUNK // 4)
        pos = 2**41 + 53
        size = pos + CHUNK + 33
        with cache.FitWriter(self.path, self.key, size) as out:
            out.write(pos - 1, b'x')
            out.write(pos, block)
            out.write(pos + CHUNK + 3, b'yz')
            out.finish(info)
        self.assertLess(self.path.stat().st_size, CHUNK // 10)
        with cache.FitReader(self.path, self.key) as src:
            self.assertEqual((src.size, src.info), (size, info))
            with patch.object(cache, '_unseal', wraps=cache._unseal) as decompress:
                self.assertEqual(src.read(0, CHUNK), bytes(CHUNK))
                self.assertEqual(src.read(pos, CHUNK), block)
                self.assertEqual(src.read(pos + 7, 777), block[7:784])
                self.assertEqual(src.read(pos + CHUNK - 3, 5), b'ABC\0\0')
                self.assertEqual(decompress.call_count, 1)
            self.assertEqual(src.read(pos + CHUNK - 2, 10), b'BC\0\0\0yz\0\0\0')
            self.assertEqual(src.read(pos - 4, 9), b'\0\0\0x\0ABC\0')
            self.assertEqual(src.read(size, 0), b'')
            for args in ((-1, 1), (0, -1), (0, CHUNK + 1), (size, 1), (size + 1, 0), (0.1, 1)):
                with self.assertRaises(ValueError):
                    src.read(*args)
        with self.assertRaises(ValueError):
            src.read(pos, 1)

    def test_incompressible_and_no_write_sharing(self):
        data = secrets.token_bytes(CHUNK)
        with cache.FitWriter(self.path, self.key, CHUNK) as out:
            out.write(0, data)
            out.finish({})
        with cache.FitReader(self.path, self.key) as src:
            with self.assertRaises(PermissionError):
                with self.path.open('r+b'):
                    self.fail('Verified file opened for concurrent writing')
            self.assertEqual(src.read(0, CHUNK), data)

    def test_reject_before_decryption_and_release_handle(self):
        with cache.FitWriter(self.path, self.key, 100) as out:
            out.write(3, b'synthetic')
            out.finish({'a': 1})
        original = self.path.read_bytes()
        with patch.object(cache, '_crypt', side_effect=AssertionError('Premature DPAPI call')):
            with self.assertRaises(ValueError):
                with cache.FitReader(self.path, secrets.token_hex(32)):
                    self.fail('Wrong token accepted')
            variants = [original[:-1], original + b'x', b'']
            for i in (0, 25, -35, -1):
                variant = bytearray(original)
                variant[i] ^= 1
                variants.append(variant)
            for variant in variants:
                self.path.write_bytes(variant)
                with self.assertRaises(ValueError):
                    with cache.FitReader(self.path, self.key):
                        self.fail('Damaged cache accepted')

    def test_dpapi_requires_entropy_and_protects_metadata(self):
        key = bytes.fromhex(self.key)
        sealed = cache._crypt(b'abc', key)
        with self.assertRaises(OSError):
            cache._crypt(sealed, secrets.token_bytes(32), decrypt=True)
        with patch.object(cache, '_crypt', wraps=cache._crypt) as protect:
            with cache.FitWriter(self.path, self.key, 99) as out:
                out.finish({'x': 'a' * (1024**2 - 8)})
            protect.assert_called_once()
            self.assertEqual(protect.call_args.args[1], key)
        with cache.FitReader(self.path, self.key) as src:
            self.assertEqual(src.read(0, 99), bytes(99))
            self.assertEqual(len(src.info['x']), 1024**2 - 8)

    def test_validation_incomplete_file_and_no_clobber(self):
        for key in ('', 'A' * 64, 'z' * 64, self.key + '\n', self.key[:-1], None):
            with self.assertRaises(ValueError):
                cache.FitWriter(self.path, key, 10)
        for size in (0, -1, 2**64, True):
            with self.assertRaises(ValueError):
                cache.FitWriter(self.path, self.key, size)
        with cache.FitWriter(self.path, self.key, 2 * CHUNK) as out:
            out.write(6, b'abcd')
            for args in ((-1, b'a'), (2, b'x'), (9, b'y'), (10, b''), (11, b'\0'),
                         (12, b'x' * (CHUNK + 1)), (2 * CHUNK, b'x'), (10, 'abc')):
                with self.assertRaises(ValueError):
                    out.write(*args)
            for info in ([], {'x': 'a' * (1024**2 - 7)}, {'x': float('nan')}):
                with self.assertRaises(ValueError):
                    out.finish(info)
        before = self.path.read_bytes()
        with self.assertRaises(ValueError):
            with cache.FitReader(self.path, self.key):
                self.fail('Unfinished cache accepted')
        with self.assertRaises(FileExistsError):
            with cache.FitWriter(self.path, self.key, 1024):
                self.fail('Existing cache overwritten')
        self.assertEqual(self.path.read_bytes(), before)

    def test_finalisation_is_single_use(self):
        with cache.FitWriter(self.path, self.key, 101) as out:
            out.finish({'ok': True})
            with self.assertRaises(ValueError):
                out.finish({})
            with self.assertRaises(ValueError):
                out.write(3, b'abc')


if __name__ == '__main__':
    unittest.main()
