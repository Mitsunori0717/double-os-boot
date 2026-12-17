"""Edge Box encrypted restic repository, binary streams never cross a PS pipeline."""
import argparse
import base64
from contextlib import contextmanager, ExitStack
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import time
import uuid

BASE = Path(__file__).resolve().parent
sys.path.insert(0, str(BASE))
from disk_io import PhysicalDisk, require, MiB
from image_stream import plan, pack, consume
from capacity import SpaceGuard, estimate, verified_history

TAG = 'edgebox-physical-v1'
IMAGE = 'edgebox.ebk'
BINARY = 'restic_0.20.0_windows_amd64.exe'
BINARY_HASH = '2683eb2b061f11568b9132ac0242f183ba4b3a0ed7630f1186a57e889c82a0e2'
GIB = 1024 * MiB


def save(path, obj):
    path = Path(path)
    tmp = path.with_suffix('.' + uuid.uuid4().hex + '.tmp')
    with tmp.open('x', encoding='utf-8') as f:
        json.dump(obj, f, ensure_ascii=False, indent=2)
        f.flush()
        os.fsync(f.fileno())
    # Brief Windows sharing violations (a reader opening the status file) are transient.
    for attempt in range(11):
        try:
            os.replace(tmp, path)
            return
        except PermissionError:
            if attempt == 10:
                raise
            time.sleep(0.1)


def show_progress(fields):
    # stdout carries the image or a machine-readable result. Use only the interactive console.
    if os.name != 'nt' or os.environ.get('EDGEBOX_PROGRESS') != '1':
        return
    stage = fields['stage']
    labels = {'reading': '取得', 'checking': '検証', 'restoring': '書き込み', 'comparing': '読み戻し照合'}
    if stage not in labels:
        return
    done, total = fields['position'], fields['total']
    unit = '位置'
    if stage == 'reading':
        done = fields['read_bytes']
        total -= sum(p['omitted'] for p in fields['partitions'])
        unit = '読取量'
    try:
        with open('CONOUT$', 'w', encoding='utf-8') as out:
            print(f"  {labels[stage]}中    {unit}  {done/GIB:,.1f} / {total/GIB:,.1f} GiB", file=out)
    except (OSError, ValueError):
        pass


def read_json(path):
    return path.read_text(encoding='utf-8-sig')


def environment(key):
    return json.loads(base64.b64decode(os.environ['EDGEBOX_' + key], validate=True))


def snapshot_id(value):
    require(re.fullmatch('[0-9a-f]{64}', value or ''), 'Specify a complete snapshot ID')
    return value


class Repository:
    def __init__(self, config, init=None):
        self.path = Path(config).resolve()
        self.home = self.path.parent
        self.status = self.home / 'progress.json'
        self.key = self.home / 'repository.key'
        self.exe = self.home / 'tool' / BINARY
        require(hashlib.sha256(self.exe.read_bytes()).hexdigest() == BINARY_HASH,
                'restic executable does not match the verified release')
        if init:
            target, mode = init
            self.cfg = dict(Repository=target, Mode=mode, Threads=4, Compression='auto',
                            ReserveGiB=40, MaxMinutes=90, SpacePolicy='Adaptive')
        else:
            self.cfg = json.loads(read_json(self.path))
        cfg = self.cfg
        cfg.setdefault('SpacePolicy', 'Strict')
        require(cfg['SpacePolicy'] in ('Strict', 'Adaptive'), 'Invalid SpacePolicy')
        require(cfg['Mode'] in ('Full', 'Used') and
                cfg['Compression'] in ('auto', 'fastest', 'better', 'max'), 'Invalid mode')
        for key, lo, hi in [('Threads', 1, 16), ('ReserveGiB', 10, 4096), ('MaxMinutes', 5, 1440)]:
            require(type(cfg[key]) is int and lo <= cfg[key] <= hi, 'Invalid ' + key)
        self.repo = Path(cfg['Repository'])
        require(self.repo.is_absolute() and self.repo != Path(self.repo.anchor)
                and '..' not in self.repo.parts and not str(self.repo).startswith(('\\\\.', '\\\\?'))
                and not self.home.is_relative_to(self.repo.resolve())
                and not self.repo.resolve().is_relative_to(self.home),
                'Choose an independent absolute backup directory')
        # A recovery folder only references its bundled code. Never copy it to
        # the normal backup account or point normal backups at the portable set.
        if 'FolderImage' in cfg:
            require(self.repo.name == 'Physical' and self.home == Path(os.environ['LOCALAPPDATA']) /
                    'EdgeBoxFolderRestore' / snapshot_id(cfg['RepositoryId']), 'Invalid recovery workspace')
            self.key = self.repo.parent / 'RecoveryCode.txt'
        self.env = {k: v for k, v in os.environ.items() if not k.upper().startswith('RESTIC_')}
        # restic already namespaces its cache by repository ID. Avoid a second
        # 64-character component in Windows paths for folder restores.
        cache_root = self.home.parent if 'FolderImage' in cfg else self.home
        self.env.update(RESTIC_REPOSITORY=str(self.repo), RESTIC_PASSWORD_FILE=str(self.key),
                        RESTIC_CACHE_DIR=str(cache_root / 'cache'), GOMAXPROCS=str(cfg['Threads']),
                        RESTIC_COMPRESSION=cfg['Compression'])
        if init:
            require(not self.path.exists() and not self.key.exists() and not self.repo.exists()
                    and self.repo.parent.is_dir(), 'Use a new repository, key and settings path')
            with self.key.open('x', encoding='ascii') as f:
                f.write(secrets.token_urlsafe(48) + '\n')
                f.flush()
                os.fsync(f.fileno())
            self.run('init', '--repository-version', '2')
            cfg['RepositoryId'] = self.identity()
            save(self.path, cfg)
        else:
            require(self.key.is_file() and self.repo.is_dir(), 'Key or repository is missing')

    def report(self, fields):
        status = dict(fields, utc=datetime.now(timezone.utc).isoformat())
        if 'EDGEBOX_CAPTURE_ID' in self.env:
            status['captureId'] = self.env['EDGEBOX_CAPTURE_ID']
        save(self.status, status)
        show_progress(fields)

    def run(self, *args):
        result = subprocess.run([self.exe, *args], env=self.env, stdout=subprocess.PIPE)
        require(result.returncode == 0, 'restic failed: ' + args[0] + ' (' + str(result.returncode) + ')')
        return result.stdout

    def identity(self):
        cfg = json.loads(self.run('cat', 'config'))
        require(cfg['version'] == 2, 'Expected a restic v2 repository')
        return snapshot_id(cfg['id'])

    def check(self):
        require(self.identity() == self.cfg['RepositoryId'], 'Unexpected repository ID')

    def history(self, tag, mode):
        if self.cfg['SpacePolicy'] == 'Strict' or mode == 'Full':
            return []
        samples = verified_history(self, tag, mode)
        # Bound the reader's environment even after many years of daily backups.
        if len(samples) > 32:
            samples = samples[:31] + [max(samples[31:], key=lambda pair: pair[1])]
        return samples

    def preflight(self, size, *, rows=None, tag=TAG, mode=None):
        self.check()
        mode = mode or self.cfg['Mode']
        budget = estimate(self.cfg, mode, size, self.history(tag, mode), rows=rows)
        budget['available'] = shutil.disk_usage(self.repo).free
        if budget['available'] < budget['required']:
            return budget
        probe = self.repo / ('.edge-' + uuid.uuid4().hex)
        with probe.open('xb') as f:
            f.write(b'Edge Box')
            f.flush()
            os.fsync(f.fileno())
        require(probe.read_bytes() == b'Edge Box', 'Repository unavailable')
        probe.unlink()
        return budget

    def capture(self, *, script=__file__, filename=IMAGE, tag=TAG, mode=None):
        child = [sys.executable, '-I', '-B', str(Path(script).resolve()), 'emit',
                 '--config', str(self.path)]
        receipt = self.home / ('captured-' + uuid.uuid4().hex + '.json')
        mode = mode or self.cfg['Mode']
        self.report(dict(stage='starting', mode=mode))
        self.check()
        self.env['EDGEBOX_SPACE_HISTORY'] = json.dumps(self.history(tag, mode))
        self.env['EDGEBOX_RECEIPT'] = str(receipt)
        self.env['EDGEBOX_DEADLINE'] = str(time.monotonic() + 60 * self.cfg['MaxMinutes'])
        # stdin-from-command checks the reader exit code before publishing the snapshot.
        try:
            result = self.run('backup', '--json', '--tag', tag, '--stdin-filename', filename,
                              '--stdin-from-command', '--', *child)
        except Exception:
            # Never leave a receipt for a failed reader.
            if receipt.is_file():
                receipt.unlink()
            try:
                if json.loads(read_json(self.status)).get('stage') not in ('space-aborted', 'space-unavailable'):
                    self.report(dict(stage='capture-failed', mode=mode))
            except (OSError, ValueError):
                pass
            raise
        summary = json.loads(result.splitlines()[-1])
        sid = snapshot_id(summary['snapshot_id'])
        captured = json.loads(read_json(receipt))
        require(summary['message_type'] == 'summary' and captured['stage'] == 'captured',
                'Reader did not finish')
        manifest = dict(captured, snapshot=sid, stored=summary['data_added_packed'],
                        stream=summary['total_bytes_processed'], mode=mode,
                        repositoryId=self.cfg['RepositoryId'], compression=self.cfg['Compression'],
                        spacePolicy=self.cfg['SpacePolicy'],
                        verified=False, utc=datetime.now(timezone.utc).isoformat())
        save(self.home / (sid + '.json'), manifest)
        receipt.unlink()
        self.report(dict(stage='pending-verification', snapshot=sid))
        return sid

    @contextmanager
    def dump(self, sid, filename=IMAGE):
        p = subprocess.Popen([self.exe, 'dump', snapshot_id(sid), '/' + filename],
                             stdout=subprocess.PIPE, env=self.env)
        try:
            yield p.stdout
        finally:
            p.stdout.close()
            try:
                status = p.wait(timeout=30)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()
                raise
        require(status == 0, 'restic dump failed')

    def verify(self, sid):
        with self.dump(sid) as stream:
            result = consume(stream, report=self.report)
        if 'FolderImage' in self.cfg:
            expected = self.cfg['FolderImage']
            require(sid == expected['snapshot'] and result['digest'] == expected['digest']
                    and result['header']['source']['Size'] == expected['size']
                    and result['header']['mode'] == self.cfg['Mode'], 'Recovery folder receipt mismatch')
            self.check()
        path = self.home / (sid + '.json')
        if path.exists():
            manifest = json.loads(read_json(path))
            require(manifest['digest'] == result['digest'] and manifest['snapshot'] == sid,
                    'Receipt mismatch')
            manifest.update(verified=True, verifiedUtc=datetime.now(timezone.utc).isoformat())
            save(path, manifest)
        self.report(dict(stage='verified', snapshot=sid, digest=result['digest']))
        return result

    def _check_prepared_candidate(self, sid, spare):
        # Only a verified recovery-folder selection is eligible for the read-only probe.
        require('FolderImage' in self.cfg and snapshot_id(sid) == self.cfg['FolderImage']['snapshot']
                and spare.get('Ready') is True and spare.get('IsOffline') is True
                and spare.get('UniqueId', '').strip() and spare.get('SerialNumber', '').strip(),
                'Invalid prepared SSD candidate')

    def check_mbr_candidate(self, sid, spare):
        from disk_io import check_empty_mbr
        self._check_prepared_candidate(sid, spare)
        require('MbrSignature' in spare, 'Invalid prepared MBR candidate')
        code = check_empty_mbr(spare)
        require(code in ('zero', 'windows'), 'Empty MBR was not verified')
        return dict(emptyMbr=True, number=spare['Number'], signature=spare['MbrSignature'], code=code)

    def check_raw_candidate(self, sid, spare):
        from disk_io import check_empty_raw
        self._check_prepared_candidate(sid, spare)
        require('MbrSignature' not in spare and check_empty_raw(spare) is True,
                'Empty RAW disk was not verified')
        return dict(emptyRaw=True, number=spare['Number'])

    def _require_mbr_plan(self, sid, spare, expected):
        # The legacy spare and portable paths never create a step 04 write plan.
        require('FolderImage' in self.cfg and spare.get('Ready') is True
                and type(spare['MbrSignature']) is int and 0 < spare['MbrSignature'] < 0xffffffff,
                'An empty MBR is supported only for the registered step 04 SSD')
        plan = json.loads(read_json(self.home / 'prepared.json'))
        local = plan['Local']
        require(plan['Phase'] == 'writing' and plan['Snapshot'] == sid and plan['Digest'] == expected['digest']
                and local['State'] == 'Off' and local['DiskNumber'] == spare['Number']
                and local['UniqueId'] == spare['UniqueId'] and local['DriveId']
                and uuid.UUID(local['VMId']).int != 0
                and uuid.UUID(local['VMId']) != uuid.UUID(expected['header']['source']['VMId'])
                and spare.get('MbrCode', 'zero') in ('zero', 'windows')
                and plan['Spare'].get('MbrCode', 'zero') == spare.get('MbrCode', 'zero')
                and all(plan['Spare'][key] == spare[key] for key in
                        ('Number', 'UniqueId', 'SerialNumber', 'LogicalSectorSize', 'Size', 'MbrSignature')),
                'The step 04 disk or the confirmed MBR signature changed')

    def restore(self, sid, spare, *, larger=None):
        # Revalidate the complete immutable snapshot before allowing the first write.
        expected = self.verify(sid)
        source = expected['header']['source']
        extra = spare['Size'] - source['Size']
        require(type(spare['Size']) is int and type(source['Size']) is int and
                ((larger is None and extra == 0) or
                 ('FolderImage' in self.cfg and ((larger == 'keep' and extra >= 16384 + source['LogicalSectorSize'])
                                                 or (larger == 'grow' and extra >= 16 * GIB)
                                                 or larger == 'fit'))),
                'Disk size or explicit recovery folder layout choice does not match')
        require(spare['IsOffline'] is True
                and spare['LogicalSectorSize'] == source['LogicalSectorSize']
                and spare['SerialNumber'].strip().lower() != source['SerialNumber'].strip().lower()
                and spare['UniqueId'].strip().lower() != source['UniqueId'].strip().lower()
                and spare['UniqueId'].strip() and spare['SerialNumber'].strip()
                and os.environ.get('EDGEBOX_WRITE_CONFIRM') == sid + ':' + spare['SerialNumber'],
                'Spare disk has not been confirmed')
        if 'MbrSignature' in spare:
            self._require_mbr_plan(sid, spare, expected)
        growth = None
        with ExitStack() as context:
            if larger == 'fit':
                from fit_host import check_cache, scratch
                from fit_cache import FitReader
                from fit_image import restore_fit
                cache = context.enter_context(FitReader(*scratch(self.home)))
                info = check_cache(cache, sid, expected['digest'], spare)
            disk = context.enter_context(PhysicalDisk(spare, destination=True))
            if larger == 'fit':
                growth = restore_fit(disk, expected, lambda: self.dump(sid), info, cache.read, self.report)
                require(growth and growth['verified'] is True and growth['targetSize'] == disk.size,
                        'Fitted disk not verified')
                growth['fitVerified'] = True
            elif larger:
                from gpt_expand import restore_larger
                growth = restore_larger(disk, expected, lambda: self.dump(sid), self.report,
                                        grow_data=larger == 'grow')
                if larger == 'grow':
                    require(growth and growth['verified'] is True and growth['targetSize'] == disk.size,
                            'Expanded GPT not verified')
            else:
                with self.dump(sid) as stream:
                    consume(stream, destination=disk, expected=expected, report=self.report)
                disk.flush()
                with self.dump(sid) as stream:
                    consume(stream, destination=disk, compare=True, expected=expected, report=self.report)
        self.report(dict(stage='restored', snapshot=sid, digest=expected['digest']))
        receipt = dict(source=source, spare=spare, snapshot=sid, digest=expected['digest'])
        if larger:
            receipt.update(larger=larger, growth=growth)
        save(self.home / 'restored.json', receipt)

    def snapshots(self, tag=TAG):
        records = json.loads(self.run('snapshots', '--json', '--tag', tag))
        times = {}
        for entry in sorted(records, key=lambda s:s['time'], reverse=True):
            sid = snapshot_id(entry['id'])
            path = self.home / (sid + '.json')
            details = json.loads(read_json(path)) if path.exists() else {}
            print(entry['time'], sid)
            print('  mode:', details.get('mode', '-'), 'added bytes:', details.get('stored', '-'),
                  'verified:', bool(details.get('verified')))
            if details.get('derivedFrom'):
                if not times:
                    times = {r['id']: r['time'] for r in json.loads(self.run('snapshots', '--json', '--tag', TAG))}
                parent = snapshot_id(details['derivedFrom'])
                print('  source SSD:', parent[:12], 'captured:', times.get(parent, details.get('sourceUtc', '-')))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('action', choices=('init', 'inspect', 'preflight', 'capture', 'emit',
                                       'list', 'verify', 'restore', 'check', 'fit-prepare', 'check-mbr', 'check-raw'))
    ap.add_argument('--config', required=True)
    ap.add_argument('--repository')
    ap.add_argument('--snapshot')
    ap.add_argument('--larger', choices=('keep', 'grow', 'fit'))
    ap.add_argument('--distro')
    ap.add_argument('--mode', default='Used', choices=('Used', 'Full'))
    opts = ap.parse_args()
    a = opts.action
    if a == 'inspect':
        target = environment('SOURCE')
        with PhysicalDisk(target, shared=True) as disk:
            rows, _ = plan(disk.read, target, 'Inspect')
        print(json.dumps(rows))
        return
    store = Repository(opts.config, (opts.repository, opts.mode) if a == 'init' else None)
    require('FolderImage' not in store.cfg or a in ('verify', 'restore', 'fit-prepare', 'check-mbr', 'check-raw'),
            'Recovery folders are read-only')
    if a == 'init':
        print('Repository initialized:', store.repo)
    elif a == 'emit':
        source = environment('SOURCE')
        require(source['State'] == 'Off', 'An offline VM is required')
        def report(fields):
            store.report(fields)
            if fields['stage'] == 'captured':
                save(os.environ['EDGEBOX_RECEIPT'], fields)
        guard = SpaceGuard(store, sys.stdout.buffer)
        guard.check()

        def check_plan(rows):
            budget = estimate(store.cfg, store.cfg['Mode'], source['Size'],
                              json.loads(os.environ['EDGEBOX_SPACE_HISTORY']), rows=rows, offline=True)
            guard.check(budget['required'])

        with PhysicalDisk(source) as disk:
            pack(guard, disk.read, source, store.cfg['Mode'], report,
                 float(os.environ['EDGEBOX_DEADLINE']), check_plan=check_plan)
    elif a == 'preflight':
        source = environment('SOURCE')
        rows = None
        if source['State'] == 'Running' or (store.cfg['SpacePolicy'] == 'Adaptive' and store.cfg['Mode'] == 'Used'):
            with PhysicalDisk(source, shared=True) as disk:
                rows, _ = plan(disk.read, source, 'Inspect')
        budget = store.preflight(source['Size'], rows=rows)
        print(json.dumps(budget))
        if budget['available'] < budget['required']:
            sys.exit(2)
    elif a == 'capture':
        print(store.capture())
    else:
        store.check()
        if a == 'list':
            store.snapshots()
        elif a == 'check':
            print(store.run('check', '--read-data').decode('utf-8'))
        elif a == 'verify':
            print(json.dumps(store.verify(opts.snapshot)))
        elif a == 'check-mbr':
            print(json.dumps(store.check_mbr_candidate(opts.snapshot, environment('SPARE'))))
        elif a == 'check-raw':
            print(json.dumps(store.check_raw_candidate(opts.snapshot, environment('SPARE'))))
        elif a == 'fit-prepare':
            from fit_host import prepare
            require('FolderImage' in store.cfg and opts.distro, 'Select a recovery folder and Linux environment')
            print(json.dumps(prepare(store, opts.snapshot, environment('SPARE'), opts.distro)))
        elif a == 'restore':
            store.restore(opts.snapshot, environment('SPARE'), larger=opts.larger)


if __name__ == '__main__':
    try:
        main()
    except Exception as exc:
        print(f'{type(exc).__name__}: {exc}', file=sys.stderr)
        sys.exit(1)
