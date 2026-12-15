"""No guest, storage devices, elevation or network needed."""
from io import BytesIO
from pathlib import Path
import struct
import sys
import tarfile
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'console' / 'backup'))
import db_archive as db
import db_reader


class File:
    def __init__(self, contents):
        self.contents = contents
        self.size = len(contents or b'')
        self.mode, self.uid, self.gid, self.mtime_ns = 0o100640, 501, 502, 123000000000

    def is_dir(self):
        return self.contents is None


def entries():
    m = {db.PREFIX + r: None for r in db.ROOTS}
    m.update({
        db.COMMON + 'bsob/moment': None, db.COMMON + 'blob': None,
        db.COMMON + 'bsob/moment/履歴': b'history-data',
        db.ENGINE + 'manage_database.db': b'SQLite format 3\0abcdefgh',
        db.ENGINE + 'a/00001.db': b'SQLite format 3\0payload',
        db.META + 'PG_VERSION': b'14\n', db.META + 'pg_wal': None,
        db.META + 'global/pg_control': bytes(8) + struct.pack('<III', 1300, 202107181, 1),
    })
    return sorted((n, File(v)) for n, v in m.items())


def create(items=None, fragments=lambda x: (x.contents[:5], x.contents[5:])):
    file = BytesIO()
    summary = db.make_tar(file, entries() if items is None else items, 45,
                          time.monotonic() + 5, chunks=fragments)
    return file.getvalue(), summary


class DatabaseTests(unittest.TestCase):
    def test_checked_tar(self):
        data, saved = create()
        self.assertEqual(saved, db.audit(BytesIO(data)))
        self.assertEqual(saved['files'], dict(event=4, common=1))
        with tarfile.open(fileobj=BytesIO(data)) as f:
            item = f.getmember(db.COMMON + 'bsob/moment/履歴')
            self.assertEqual((item.uid, item.gid, item.mode, item.mtime), (501, 502, 0o640, 123))
            self.assertEqual(f.extractfile(item).read(), b'history-data')
            self.assertNotIn('var/field/box', f.getnames())

    def test_reject_corrupt_incomplete_or_unsafe_paths(self):
        data, _ = create()
        for bad in (data[:2048], data.replace(b'history-data', b'history-FAIL')):
            with self.assertRaises((ValueError, tarfile.TarError)):
                db.audit(BytesIO(bad))
        for name in ('var/field/box', db.COMMON + '../bad', db.COMMON + 'sub\\bad', db.COMMON + 'name:ads'):
            with self.assertRaises(ValueError):
                db.valid(name)
        with self.assertRaises(ValueError):
            create(fragments=lambda x: [x.contents[:-1]])

    def test_missing_or_unsafe_service(self):
        for remove in (db.META+'pg_wal', db.COMMON+'bsob/moment/履歴', db.ENGINE+'a/00001.db'):
            with self.assertRaises(ValueError):
                create([e for e in entries() if e[0] != remove])
        for invalid in (db.META+'postmaster.pid', db.META+'pg_tblspc/100'):
            with self.assertRaises(ValueError):
                create(entries()+[(invalid, File(b'unsafe'))])
        with self.assertRaises(ValueError):
            db.check_prefix(db.META+'global/pg_control', bytes(20))
        with self.assertRaises(ValueError):
            db.check_prefix(db.ENGINE+'manage_database.db', b'not sqlite')

    def test_partition_bounds_label_and_duplicate(self):
        part = db.Partition(lambda p,n: bytes([p]) * n, 20, 100)
        self.assertEqual(part.read(5), bytes([20])*5)
        part.seek(-1, 2)
        with self.assertRaises(OSError):
            part.read(2)
        with self.assertRaises(OSError):
            part.seek(-1)
        with self.assertRaises(OSError):
            db.Partition(lambda p,n: b'', 0, 100).read(1)
        sb = bytearray(4096)
        sb[64:72], sb[299:308] = b'_BHRfS_M', b'VAR_FIELD'
        row = (100, 99999, 7, db.LINUX)
        with patch.object(db,'gpt',return_value=[row]) as g:
            self.assertEqual(db.locate(lambda p,n: sb, {})[2], 7)
            for layout in ([], [row,row]):
                g.return_value = layout
                with self.assertRaises(ValueError):
                    db.locate(lambda p,n: sb, {})

    def test_reader_hash_is_mandatory(self):
        with tempfile.TemporaryDirectory() as temp:
            dest = Path(temp)/'db-tools'
            dest.mkdir()
            (dest/next(iter(db_reader.WHEELS))).write_bytes(b'not a wheel')
            with self.assertRaises(ValueError):
                with db_reader.open_reader(temp):
                    self.fail('unexpected import')

    @unittest.skipUnless(sys.platform == 'win32', 'Windows export semantics')
    def test_export_never_overwrites_and_removes_partial(self):
        raw, info = create()
        class Fake:
            def dump(self, sid, filename):
                return BytesIO(self.raw)
            def report(self, fields):
                self.last = fields
        with tempfile.TemporaryDirectory() as home:
            store=Fake()
            store.home=Path(home)
            store.repo=store.home/'repo'
            store.raw=raw
            target=store.home/'out.tar'
            sid='ab'*32
            self.assertEqual(db.export_tar(store,sid,str(target)), info)
            self.assertEqual(target.read_bytes(),raw)
            with self.assertRaises(ValueError):
                db.export_tar(store,sid,str(target))
            store.raw=raw[:-512]
            with self.assertRaises((ValueError,tarfile.TarError)):
                db.export_tar(store,sid,str(target.with_name('bad.tar')))
            self.assertEqual(list(store.home.iterdir()),[target])
