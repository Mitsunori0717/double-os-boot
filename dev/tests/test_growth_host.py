"""Mock all Windows/WSL device access, including the destructive restore API."""
from contextlib import nullcontext
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / 'console/backup'))
import growth_host as host
import growth_linux as worker
import repository


class LargerTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.disk = dict(Number=7, IsOffline=True, Ready=True, SerialNumber='spare',
                         Size=2_000_000_000_000, LogicalSectorSize=512, UniqueId='new')
        self.source = dict(Size=1_024_209_543_168, SerialNumber='old', UniqueId='src',
                           LogicalSectorSize=512, DiskGuid='gpt')
        self.image = dict(header=dict(source=self.source), digest='f' * 64)
        self.sid = '1' * 64
        self.growth = dict(verified=True, targetSize=self.disk['Size'], dataNumber=9, swapNumber=10,
                           dataOffset=140112822272, oldDataSize=851594706944, dataSize=1851389902848,
                           swapOffset=1991502725120, swapSize=8496611328, fsSize=851594706944)
        self.receipt = dict(spare=self.disk, source=self.source, growth=self.growth, larger='grow',
                            snapshot=self.sid, digest=self.image['digest'])
        self.repo = object.__new__(repository.Repository)
        self.repo.home = self.root
        self.repo.verify = Mock(return_value=self.image)
        self.repo.report = Mock()
        self.repo.cfg = {'FolderImage': {}}
        self.env('EDGEBOX_WRITE_CONFIRM', self.sid + ':spare')

    def env(self, key, value):
        if key in os.environ:
            self.addCleanup(os.environ.__setitem__, key, os.environ[key])
        else:
            self.addCleanup(os.environ.pop, key, None)
        os.environ[key] = value

    def test_explicit_layout_and_folder_required_before_disk_open(self):
        with patch.object(repository, 'PhysicalDisk') as physical:
            for layout, changes in ((None, {}), ('', {}), ('grow', {'Size': self.source['Size'] + 1024}),
                                    ('keep', {'Size': 2**30}), ('keep', {'Size': self.source['Size']}),
                                    ('keep', {'LogicalSectorSize': 4096}), ('grow', {'UniqueId': 'src'}),
                                    ('grow', {'IsOffline': False}), ('grow', {'SerialNumber': 'OLD'})):
                with self.assertRaises(ValueError):
                    self.repo.restore(self.sid, dict(self.disk, **changes), larger=layout)
            self.repo.cfg = {}
            with self.assertRaises(ValueError):
                self.repo.restore(self.sid, self.disk, larger='grow')
            physical.assert_not_called()

    def test_separate_layout_receipts_and_failure(self):
        for layout in ('keep', 'grow'):
            path = self.root / 'restored.json'
            result = self.growth if layout == 'grow' else None
            with patch.object(repository, 'PhysicalDisk', return_value=nullcontext(Mock(size=self.disk['Size']))), \
                    patch('gpt_expand.restore_larger', return_value=result) as expand:
                self.repo.restore(self.sid, self.disk, larger=layout)
                receipt = json.loads(path.read_text())
                self.assertEqual(receipt['larger'], layout)
                self.assertEqual(receipt['growth'], result)
                self.assertEqual(receipt['source']['Size'], self.source['Size'])
                self.assertEqual(receipt['spare']['Size'], self.disk['Size'])
                self.assertEqual(expand.call_args.kwargs['grow_data'], layout == 'grow')
                path.unlink()
                expand.side_effect = ValueError('bad disk')
                with self.assertRaises(ValueError):
                    self.repo.restore(self.sid, self.disk, larger=layout)
                self.assertFalse(path.exists())

    def test_receipt_bound_to_current_plan(self):
        self.env('LOCALAPPDATA', str(self.root))
        ident = 'a' * 64
        home = self.root / 'EdgeBoxFolderRestore' / ident
        home.mkdir(parents=True)
        config = home / 'read.json'
        marker = dict(snapshot=self.sid, digest=self.image['digest'])
        selected = dict(marker, growth=self.growth, spare=self.disk, diskGuid='gpt')
        config.write_text(json.dumps(dict(RepositoryId=ident, FolderImage=marker)))
        plan = dict(Phase='growing', Larger='grow', Growth=self.growth, Snapshot=self.sid,
                    Digest=self.image['digest'], Spare=self.disk)
        (home / 'restored.json').write_text(json.dumps(self.receipt))
        path = home / 'prepared.json'
        path.write_text(json.dumps(plan))
        with patch.object(host, 'environment', return_value=selected):
            self.assertEqual(host.load_plan(config), self.receipt)
            for wrong in (dict(Phase='ready'), dict(Larger='keep'), dict(Snapshot='3' * 64),
                          dict(Growth=dict(self.growth, targetSize=99)), dict(Spare=dict(self.disk, Number=8))):
                path.write_text(json.dumps(dict(plan, **wrong)))
                with self.assertRaises(ValueError):
                    host.load_plan(config)

    def test_detach_exact_disk_on_linux_error_and_no_detach_on_failed_attach(self):
        target = r'\\.\PHYSICALDRIVE7'
        check = dict(gptSha256='check')
        with patch.object(host, 'load_plan', return_value=self.receipt), \
                patch.object(host, 'inspect_disk', return_value=check) as inspect, \
                patch.object(host, 'only_selected'), patch.object(host, 'probe', return_value={'before': ['sda']}), \
                patch.object(host, 'wsl') as call, patch.object(host, 'linux') as linux:
            for error in (ValueError, KeyboardInterrupt):
                call.reset_mock()
                linux.side_effect = error
                with self.assertRaises(error):
                    host.apply(None, 'Fixture')
                self.assertEqual([a.args for a in call.call_args_list],
                                 [('--mount', target, '--bare'), ('--unmount', target)])
            linux.side_effect = None
            linux.return_value = dict(size=self.growth['dataSize'], verified=True)
            result = host.apply(None, 'Fixture')
            self.assertTrue(result['verified'])
            self.assertTrue(inspect.call_args.kwargs['finished'])
            call.reset_mock()
            call.side_effect = OSError
            with self.assertRaises(OSError):
                host.apply(None, 'Fixture')
            self.assertEqual(call.call_count, 1)

    def test_no_other_distro_and_no_linux_on_initial_failure(self):
        with patch.object(host, 'distributions', return_value=['Ubuntu', 'Other']), \
                patch.object(host, 'linux') as linux:
            with self.assertRaises(ValueError):
                host.probe('Ubuntu')
            linux.assert_not_called()
        with patch.object(host, 'load_plan', return_value=self.receipt), \
                patch.object(host, 'inspect_disk', side_effect=ValueError), patch.object(host, 'wsl') as call:
            with self.assertRaises(ValueError):
                host.apply(None, 'Fixture')
            call.assert_not_called()

    def test_wrong_device_count_and_verify_before_write(self):
        with patch.object(worker, 'disks', return_value=['sda', 'sdb', 'sdc']):
            for before in (['sda'], ['sda', 'sdb', 'sdc'], ['sda', 'sdb', 'sdd']):
                with self.assertRaises(ValueError):
                    worker.locate(dict(before=before))
        plan = dict(fsSize=2**30, dataSize=2**31, superSha256='a')
        with patch.object(worker, 'inspect', return_value=(2**30, 'a')), patch.object(worker.subprocess, 'run') as cmd:
            with self.assertRaises(ValueError):
                worker.resize('btrfs', 'device', plan, lambda: 'other')
            self.assertEqual(cmd.call_count, 1)
            self.assertEqual(cmd.call_args.args[0], ['btrfs', 'check', '--readonly', 'device'])
            cmd.reset_mock()
            with self.assertRaises(ValueError):
                worker.resize('btrfs', 'device', dict(plan, superSha256='b'), lambda: 'device')
            cmd.assert_not_called()

    def test_growth_no_second_resize_on_resume(self):
        plan = dict(fsSize=2**30, dataSize=2**31, superSha256='a')
        for before in (2**30, 2**31):
            with patch.object(worker, 'inspect', side_effect=[(before, 'a'), (before, 'a'), (2**31, 'b')]), \
                    patch.object(worker.subprocess, 'run') as cmd:
                result = worker.resize('btrfs', 'device', plan, lambda: 'device')
                writes = [c.args[0] for c in cmd.call_args_list if 'resize' in c.args[0]]
                expected = [['btrfs', 'filesystem', 'resize', '--offline', str(2**31), 'device']]
                self.assertEqual(writes, expected if before == 2**30 else [])
                self.assertEqual(result['resized'], before == 2**30)


if __name__ == '__main__':
    unittest.main()
