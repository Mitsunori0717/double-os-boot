"""Capacity decisions and interrupted streams. No physical disks or real tasks."""
import io
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / 'console' / 'backup'), str(HERE)]
import capacity
from capacity import BUFFER, GIB, INTERVAL, SpaceGuard, estimate, verified_history
import image_stream
from test_image_stream import MemoryDisk

CFG = dict(ReserveGiB=40, SpacePolicy='Adaptive')
ROWS = [dict(filesystem='btrfs', size=800*GIB, allocated_bytes=20*GIB,
             used_bytes=GIB, omitted=760*GIB),
        dict(filesystem='ext4', size=10*GIB, free_bytes=4*GIB, omitted=3*GIB),
        dict(filesystem='XFS', size=100*GIB, free_bytes=75*GIB, omitted=0),
        dict(filesystem='unknown', size=4*GIB, omitted=0)]


class ForecastTests(unittest.TestCase):
    def test_live_and_confirmed_map_are_distinct(self):
        size = 930*GIB
        live = estimate(CFG, 'Used', size, rows=ROWS)
        confirmed = estimate(CFG, 'Used', size, rows=ROWS, offline=True)
        self.assertEqual(live['source'], 146*GIB)
        self.assertEqual(live['estimate'], live['source'])
        self.assertEqual(confirmed['source'], 167*GIB)
        self.assertEqual(confirmed['required'], 167*GIB + 167*GIB//20 + 40*GIB + BUFFER)
        failed = [dict(row, omitted=0) for row in ROWS]
        self.assertEqual(estimate(CFG, 'Used', size, rows=failed, offline=True)['source'], size)
        self.assertEqual(capacity.physical_bytes(size, [dict(ROWS[0], allocated_bytes=None)], False), size)
        with self.assertRaises(ValueError):
            capacity.physical_bytes(size, [dict(ROWS[0], omitted=size)], True)

    def test_full_and_legacy_keep_full_disk_check(self):
        for cfg, mode in [(CFG,'Full'), (dict(ReserveGiB=40),'Used'), (dict(CFG,SpacePolicy='Strict'),'Used')]:
            result = estimate(cfg, mode, 100*GIB, [(100*GIB,1)], rows=ROWS)
            self.assertEqual((result['policy'],result['required'],result['samples']), ('Strict',145*GIB+BUFFER,0))

    def test_ignore_tiny_delta_and_allow_uncompressed_growth(self):
        size = 930*GIB
        history = [(145*GIB, 10), (140*GIB, 40*GIB)]
        live = estimate(CFG, 'Used', size, history, rows=ROWS)
        self.assertEqual(live['estimate'], 61*GIB)
        self.assertEqual(capacity.predicted(500*GIB, [(500*GIB,10),(GIB,GIB//4)]),125*GIB)
        self.assertEqual(capacity.predicted(100*GIB, [(100*GIB,100)]),25*GIB)
        self.assertEqual(capacity.predicted(100*GIB, [(100*GIB,95*GIB)]),100*GIB)

    def test_database_recalculates_after_stop(self):
        history = [(12*GIB,10)]
        live = estimate(CFG, 'Databases', GIB, history)
        self.assertEqual(live['source'], 12*GIB)
        actual = estimate(CFG, 'Databases', 22*GIB, history, offline=True, entries=30)
        self.assertEqual(actual['estimate'], 13*GIB)
        self.assertEqual(actual['required'], 40*GIB + BUFFER + 13*GIB + (13*GIB+9)//10 + 30*4096)
        self.assertEqual(estimate(CFG,'Databases',GIB)['required'],40*GIB+BUFFER+GIB+GIB//20)
        self.assertEqual(estimate(dict(ReserveGiB=40), 'Databases', 20*GIB, history, offline=True)['required'],62*GIB+BUFFER)

    def test_only_live_ids_with_verified_receipts(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            snapshots = []
            for i, overrides in enumerate([{}, dict(mode='Databases'),dict(verified=False),
                      dict(repositoryId='elsewhere'), dict(snapshot='wrong'),dict(stored=-5),
                      dict(read_bytes=True),dict(stored=0),{}, {}, {}]):
                sid = f'{i:064x}'
                rec = dict(snapshot=sid, verified=True, read_bytes=3000, stored=400+i, mode='Used')
                rec.update(overrides)
                if i != 8:
                    (root/(sid+'.json')).write_text('{' if i == 9 else json.dumps(rec))
                if i != 10:
                    snapshots.append(dict(id=sid,time=str(i)))
            store = SimpleNamespace(home=root,cfg={'RepositoryId':'current'},run=Mock(return_value=json.dumps(snapshots)))
            self.assertEqual(verified_history(store,'test-tag','Used'),[(3000,400)])
            store.run.assert_called_once_with('snapshots','--json','--tag','test-tag')

    def test_reject_offline_estimate_before_first_byte(self):
        disk, output = MemoryDisk(), io.BytesIO()
        def check(rows):
            self.assertTrue(rows)
            raise ValueError('space recheck')
        with self.assertRaisesRegex(ValueError, 'space recheck'):
            image_stream.pack(output, disk.read, disk.info, 'Used', Mock(), float('inf'), check_plan=check)
        self.assertEqual(output.tell(),0)


class GuardTests(unittest.TestCase):
    def setUp(self):
        self.store = SimpleNamespace(cfg=CFG, repo=Path('dummy'),report=Mock())
        self.sink = io.BytesIO()
        self.guard = SpaceGuard(self.store, self.sink)
        self.limit = 40*GIB+BUFFER

    @patch('capacity.shutil.disk_usage')
    def test_byte_trigger_and_reserved_space(self, usage):
        usage.return_value.free = self.limit
        self.guard.check()
        self.guard.pending = INTERVAL - 1
        usage.return_value.free = self.limit - 1
        with self.assertRaisesRegex(ValueError, 'Backup stopped'):
            self.guard.write(b'x')
        self.assertEqual(self.sink.tell(),0)
        self.store.report.assert_called_once_with(dict(stage='space-aborted',available=self.limit-1,required=self.limit))

    @patch('capacity.shutil.disk_usage')
    def test_final_check_with_unavailable_destination(self, usage):
        usage.return_value.free = self.limit+GIB
        self.guard.check()
        self.guard.write(b'tar end')
        usage.side_effect = OSError('removed')
        with self.assertRaises(OSError):
            self.guard.flush()
        self.assertEqual(self.store.report.call_args.args[0]['stage'],'space-unavailable')

    @patch('capacity.INTERVAL', 4)
    @patch('capacity.shutil.disk_usage')
    def test_large_tar_field_is_checked_mid_write(self, usage):
        usage.side_effect = [SimpleNamespace(free=self.limit),SimpleNamespace(free=self.limit-1)]
        with self.assertRaisesRegex(ValueError,'Backup stopped'):
            self.guard.write(b'123456')
        self.assertEqual(self.sink.getvalue(), b'1234')

    @patch('capacity.shutil.disk_usage')
    def test_db_tar_guard_and_recheck(self, usage):
        from test_db_archive import db, entries
        usage.return_value.free = self.limit + GIB
        with patch('capacity.INTERVAL', 512):
            result = db.make_tar(self.guard, entries(), 45, float('inf'), chunks=lambda f: [f.contents])
            self.assertEqual(db.audit(io.BytesIO(self.sink.getvalue())),result)
            self.assertGreater(usage.call_count, 4)
            usage.side_effect = [SimpleNamespace(free=self.limit),SimpleNamespace(free=self.limit-1)]
            with self.assertRaisesRegex(ValueError, 'Backup stopped'):
                db.make_tar(self.guard, entries(), 45, float('inf'), chunks=lambda f: [f.contents])

    @patch('capacity.shutil.disk_usage')
    def test_higher_offline_budget(self, usage):
        usage.return_value.free = self.limit + 42
        with self.assertRaises(ValueError):
            self.guard.check(self.limit+43)
        self.assertEqual(self.sink.tell(),0)
