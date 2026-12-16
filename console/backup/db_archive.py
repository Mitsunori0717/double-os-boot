"""Edge Box offline, application-file TARs. Never mount or modify the source."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import re
import struct
import sys
import tarfile
import time
from datetime import datetime, timezone

sys.path.insert(0, str(Path(__file__).resolve().parent))
from repository import Repository, save, read_json, snapshot_id, environment, GIB
from disk_io import PhysicalDisk, require, gpt
from image_stream import LINUX
from capacity import SpaceGuard, estimate
from db_reader import open_reader
from db_btrfs import open_checked, iter_checked

TAG = 'edgebox-database-v1'
NAME = 'edgebox-database.tar'
MANIFEST = 'EDGEBOX-SHA256.json'
ROOTS = ('xa-fsdb-engine', 'xa-fsdb-meta-manager', 'xa-fsdb-service', 'xa-fsdb-collector', 'base-kernel/data')
PREFIX = 'var/field/container/'
ENGINE = PREFIX + ROOTS[0] + '/db-storage/'
META = PREFIX + ROOTS[1] + '/data/'
COMMON = PREFIX + ROOTS[-1] + '/'
MAX_ITEMS = 300000
MAX_MANIFEST = 128 * 1024 * 1024


class Partition:
    def __init__(self, read, start, size):
        self.reader, self.start, self.size, self.pos = read, start, size, 0

    def tell(self):
        return self.pos

    def seek(self, offset, whence=0):
        pos = (0, self.pos, self.size)[whence] + offset
        if not 0 <= pos <= self.size:
            raise OSError('Outside partition')
        self.pos = pos
        return pos

    def read(self, n=-1):
        if n < 0 or n > 32 * 1024 ** 2 or self.pos + n > self.size:
            raise OSError('Invalid Btrfs read length')
        if not n:
            return b''
        data = self.reader(self.start + self.pos, n)
        if len(data) != n:
            raise OSError('Short Btrfs read')
        self.pos += n
        return data


def locate(read, source):
    found = []
    for start, length, number, kind in gpt(read, source):
        if kind == LINUX and length >= 69632:
            sb = read(start + 65536, 4096)
            if sb[64:72] == b'_BHRfS_M' and sb[299:555].split(b'\0')[0] == b'VAR_FIELD':
                found.append((start, length, number, sb))
    require(len(found) == 1, 'Expected a unique VAR_FIELD Btrfs partition')
    return found[0]


def valid(name):
    require(any(name == PREFIX + r or name.startswith(PREFIX + r + '/') for r in ROOTS)
            and len(name.encode()) < 4096 and not re.search(r'[\\:\x00-\x1f\x7f]', name)
            and not set(name.split('/')).intersection({'', '.', '..'}), 'Unsafe or unrelated database path')


def collect(fs):
    paths = {}
    stack = []
    for root in ROOTS:
        node = fs.root
        for part in ('container/' + root).split('/'):
            node = node.listdir()[part]
            require(node.is_dir(), 'Expected a real directory: ' + part)
        stack.append((PREFIX + root, node))
    while stack:
        path, node = stack.pop()
        valid(path)
        require(path not in paths and len(paths) < MAX_ITEMS and path.count('/') < 100,
                'Repeated path or excessive directory size')
        if node.is_dir():
            children = [(name, ino) for name, ino in node.iterdir() if name not in ('.', '..')]
            require(node.size == 2 * sum(len(n.encode()) for n, _ in children),
                    'Incomplete Btrfs directory listing: ' + path)
            for name, child in children:
                require('/' not in name, 'Invalid filename')
                stack.append((path + '/' + name, child))
        else:
            require(node.is_file() and node.inode.nlink == 1, 'Link or special file: ' + path)
        paths[path] = node
    return sorted(paths.items())


def validate_layout(records):
    sizes = {entry[0]: entry[1] for entry in records}
    for directory in [PREFIX + r for r in ROOTS] + [COMMON+'bsob/moment', COMMON+'blob', META+'pg_wal']:
        require(sizes.get(directory) == -1, 'Missing directory: ' + directory)
    for filename in (ENGINE+'manage_database.db', META+'PG_VERSION', META+'global/pg_control'):
        require(sizes.get(filename, 0) > 0, 'Missing file: ' + filename)
    require(META+'postmaster.pid' not in sizes and not any(k.startswith(META+'pg_tblspc/') for k in sizes),
            'PostgreSQL may be running or use external tablespaces')
    require(any(k.startswith(COMMON+'bsob/moment/') and v > 0 for k, v in sizes.items()),
            'Common history not found')
    require(any(k.startswith(ENGINE) and k.endswith('.db') and v > 0 and
                k != ENGINE+'manage_database.db' for k, v in sizes.items()), 'Event database shards not found')


def check_prefix(name, head):
    if name.startswith(ENGINE) and name.endswith('.db'):
        require(head.startswith(b'SQLite format 3\0'), 'Unexpected event file format')
    if name == META + 'PG_VERSION':
        require(head.strip() == b'14', 'Review the database layout after a PostgreSQL upgrade')
    if name == META + 'global/pg_control':
        require(len(head) >= 20 and struct.unpack_from('<III', head, 8) == (1300, 202107181, 1),
                'PostgreSQL 14 clean shutdown not confirmed')


def summary(records, generation):
    validate_layout(records)
    sizes, counts = Counter(), Counter()
    for name, size, *_ in records:
        if size >= 0:
            k = 'common' if name.startswith(COMMON) else 'event'
            counts[k] += 1
            sizes[k] += size
    encoded = json.dumps(dict(format=TAG, generation=generation, records=records), ensure_ascii=False,
                         separators=(',', ':')).encode()
    require(len(encoded) <= MAX_MANIFEST, 'Database manifest too large')
    return encoded, dict(stage='captured', digest=hashlib.sha256(encoded).hexdigest(),
                         files=dict(counts), sizes=dict(sizes), payload=sum(sizes.values()))


def make_tar(out, entries, generation, deadline, chunks=iter_checked):
    def put(b):
        if out.write(b) != len(b):
            raise OSError('Short TAR write')

    def header(path, size, uid=0, gid=0, mode=0o600, timestamp=0):
        info = tarfile.TarInfo(path)
        if size == -1:
            info.type = tarfile.DIRTYPE
        else:
            info.size = size
        info.uid, info.gid, info.mode, info.mtime = uid, gid, mode, timestamp
        put(info.tobuf(tarfile.PAX_FORMAT, 'utf-8', 'strict'))

    records = []
    for name, node in entries:
        valid(name)
        require(time.monotonic() < deadline, 'Database backup timed out')
        size = -1 if node.is_dir() else node.size
        meta = [node.uid, node.gid, node.mode & 0o777, node.mtime_ns // 10**9]
        header(name, size, *meta)
        digest = hashlib.sha256()
        if size >= 0:
            done, head = 0, b''
            for block in chunks(node):
                require(done + len(block) <= size and time.monotonic() < deadline, 'Invalid size or timeout')
                head += block[:32-len(head)]
                digest.update(block)
                put(block)
                done += len(block)
            require(done == size, 'Incomplete database file')
            check_prefix(name, head)
            put(bytes((-size) % 512))
        records.append([name, size, *meta, digest.hexdigest()])
    encoded, report = summary(records, generation)
    header(MANIFEST, len(encoded))
    put(encoded)
    put(bytes((-len(encoded)) % 512 + 1024))
    out.flush()
    return report


def audit(source):
    records = []
    with tarfile.open(fileobj=source, mode='r|', encoding='utf-8', errors='strict') as archive:
        for info in archive:
            if info.name == MANIFEST:
                require(info.isfile() and 0 < info.size <= MAX_MANIFEST, 'Invalid database manifest')
                data = archive.extractfile(info).read()
                doc = json.loads(data)
                encoded, report = summary(records, doc['generation'])
                require(encoded == data and archive.next() is None, 'Database digest or file list mismatch')
                return report
            name = info.name
            valid(name)
            require(len(records) < MAX_ITEMS and (not records or name > records[-1][0]) and
                    (info.type == tarfile.REGTYPE or (info.isdir() and info.size == 0)) and
                    0 <= info.size < 2**50 and not info.linkname, 'Invalid TAR member')
            digest = hashlib.sha256()
            if info.isfile():
                f = archive.extractfile(info)
                done, head = 0, b''
                while data := f.read(1024**2):
                    head += data[:32-len(head)]
                    digest.update(data)
                    done += len(data)
                require(done == info.size, 'Truncated TAR file')
                check_prefix(name, head)
            records.append([name, -1 if info.isdir() else info.size, info.uid, info.gid,
                            info.mode, int(info.mtime), digest.hexdigest()])
    raise ValueError('Missing database manifest')

def emit(store, read, source, deadline):
    require(source['State'] == 'Off', 'An offline VM is required')
    guard = SpaceGuard(store, sys.stdout.buffer)
    guard.check()
    start, size, number, sb = locate(read, source)
    with open_reader(store.home) as Btrfs:
        fs = open_checked(Btrfs, Partition(read, start, size))
        require(fs.label == 'VAR_FIELD', 'Unexpected database partition')
        entries = collect(fs)
        payload = sum(x.size for _, x in entries if x.is_file())
        budget = estimate(store.cfg, 'Databases', payload, json.loads(os.environ['EDGEBOX_SPACE_HISTORY']),
                          offline=True, entries=len(entries))
        guard.check(budget['required'])
        result = make_tar(guard, entries, fs.sb.generation, deadline)
        require(locate(read, source) == (start, size, number, sb), 'Partition changed')
        save(os.environ['EDGEBOX_RECEIPT'], result)


class CheckedStream:
    def __init__(self, src, target):
        self.src, self.target = src, target
        self.tail = b''
        self.count = 0

    def read(self, n):
        b = self.src.read(n)
        self.tail = (self.tail + b)[-1024:]
        self.count += len(b)
        if self.target is not None and self.target.write(b) != len(b):
            raise OSError('Short export write')
        return b


def verify(store, sid, target=None):
    path = store.home / (snapshot_id(sid) + '.json')
    info = json.loads(read_json(path)) if path.is_file() else None
    if info:
        require(info['snapshot'] == sid and info['mode'] == 'Databases', 'Not a database snapshot')
    with store.dump(sid, NAME) as f:
        stream = CheckedStream(f, target)
        result = audit(stream)
        require(not stream.read(1) and stream.tail == bytes(1024), 'Truncated or trailing database data')
    if info:
        require(info['digest'] == result['digest'] and info['stream'] == stream.count, 'Receipt mismatch')
        info.update(verified=True, verifiedUtc=datetime.now(timezone.utc).isoformat())
        save(path, info)
    store.report(dict(stage='db-verified', snapshot=sid, digest=result['digest']))
    return result


def export_tar(store, sid, dest):
    require(re.fullmatch(r'[a-zA-Z]:\\[^:<>|?*"\x00-\x1f]+\.tar', dest, re.I),
            'Specify a new .tar file on a local drive')
    to = Path(dest)
    require(to.parent.is_dir() and not to.exists() and '..' not in to.parts and not to.is_reserved()
            and not to.resolve().is_relative_to(store.repo.resolve()), 'Unsafe export location')
    # A failed copy is never published under the requested file name.
    partial = to.with_suffix('.' + os.urandom(12).hex() + '.partial')
    with partial.open('xb') as f:
        try:
            result = verify(store, sid, f)
            f.flush()
            os.fsync(f.fileno())
        except BaseException:
            f.close()
            partial.unlink()
            raise
    try:
        os.rename(partial, to)  # Windows: fails if to exists
    except BaseException:
        partial.unlink()
        raise
    return result


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('action', choices=['setup','preflight','capture','emit','list','verify','export'])
    ap.add_argument('--config', required=True)
    ap.add_argument('--snapshot')
    ap.add_argument('--output')
    args = ap.parse_args()
    store = Repository(args.config)
    action = args.action
    if action == 'emit':
        src = environment('SOURCE')
        with PhysicalDisk(src) as disk:
            emit(store, disk.read, src, float(os.environ['EDGEBOX_DEADLINE']))
        return
    store.check()
    if action == 'setup':
        with open_reader(store.home, install=True):
            print('Btrfs reader OK')
    elif action == 'preflight':
        with open_reader(store.home):
            with PhysicalDisk(environment('SOURCE'), shared=True) as disk:
                _, _, number, _ = locate(disk.read, environment('SOURCE'))
        budget = store.preflight(GIB, mode='Databases', tag=TAG)
        print(json.dumps(dict(budget, partition=number)))
        if budget['available'] < budget['required']:
            sys.exit(2)
    elif action == 'capture':
        print(store.capture(script=__file__, filename=NAME, tag=TAG, mode='Databases'))
    elif action == 'list':
        store.snapshots(TAG)
    else:
        result = (export_tar(store, args.snapshot, args.output) if action == 'export'
                  else verify(store, args.snapshot))
        print(json.dumps(result))


if __name__ == '__main__':
    try:
        main()
    except Exception as exc:
        print(f'{type(exc).__name__}: {exc}', file=sys.stderr)
        sys.exit(1)
