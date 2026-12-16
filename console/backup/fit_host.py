"""Fit a private copy of partition 9 before allowing any change to the destination."""
from contextlib import contextmanager, nullcontext
import hashlib
import json
import os
from pathlib import Path
import re
import struct
import subprocess

from btrfs_blocks import inspect_btrfs
from disk_io import require, MiB
from fit_cache import FitReader, FitWriter
from fit_image import geometry, stage_fit
from growth_host import probe
from image_stream import MAGIC, ZERO

BASE = Path(__file__).resolve().parent
RECORD = struct.Struct('<QI')


def scratch(home):
    token = os.environ.get('EDGEBOX_FIT_TOKEN', '')
    require(re.fullmatch('[0-9a-f]{64}', token), 'Missing one-time FIT session')
    return home / ('fit-' + hashlib.sha256(bytes.fromhex(token)).hexdigest()[:32] + '.tmp'), token


def worker_code():
    helper = (BASE / 'growth_linux.py').read_text(encoding='utf-8-sig')
    worker = (BASE / 'fit_linux.py').read_text(encoding='utf-8-sig')
    return ("import sys,types\n"
            "helper=sys.modules['growth_linux']=types.ModuleType('growth_linux')\n"
            f"exec({helper!r},helper.__dict__)\n" + worker).encode('utf-8')


@contextmanager
def linux_copy(name, old, new):
    probe(name)
    # No disk is attached to WSL. Only bytes from the backup go to the worker.
    payload = worker_code()
    command = [Path(os.environ['SystemRoot']) / 'System32/wsl.exe', '-d', name, '-u', 'root',
               '--cd', '/', '--exec', '/usr/bin/python3', '-I', '-B', '-c',
               'import sys;exec(sys.stdin.buffer.read(int(sys.argv.pop())))',
               str(old), str(new), str(len(payload))]
    env = {k: v for k, v in os.environ.items() if not k.upper().startswith(('EDGEBOX_', 'RESTIC_'))}
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env) as proc:
        try:
            proc.stdin.write(payload)
            proc.stdin.flush()
            require(proc.stdout.read(4) == b'FIT1',
                    'Linux の作業領域・Btrfs カーネル機能・ループデバイスを確認してください。')
            yield proc.stdin, proc.stdout
            require(proc.wait() == 0, 'Linux FIT worker failed')
        finally:
            # EOF cancels an incomplete transfer. Let the worker unmount and remove its own copy.
            proc.stdout.close()
            if not proc.stdin.closed:
                try:
                    proc.stdin.close()
                except BrokenPipeError:
                    pass


class Transfer:
    def __init__(self, stream, size):
        self.stream, self.size = stream, size
        self.cursor = 0
        self.digest = hashlib.sha256()

    def frame(self, pos, data):
        require(self.cursor <= pos <= self.size - len(data) and len(data) <= len(ZERO),
                'Invalid FIT transfer range')
        self.cursor = pos + len(data)
        self.digest.update(RECORD.pack(pos, len(data)))
        self.digest.update(data)

    def send(self, pos, data):
        self.frame(pos, data)
        self.stream.write(RECORD.pack(pos, len(data)))
        self.stream.write(data)

    def finish(self, info):
        self.send(self.size, b'')
        self.stream.write(self.digest.digest())
        plan = {key: info[key] for key in ('fsSize', 'deviceId', 'fsUuid', 'dataSize')}
        self.stream.write(json.dumps(plan).encode('ascii') + b'\n')
        self.stream.close()

    def receive(self, cache):
        while True:
            raw = self.stream.read(RECORD.size)
            require(len(raw) == RECORD.size,
                    'Linux でサイズ調整またはデータ照合に失敗しました。必要容量と作業用空きを確認してください。')
            pos, count = RECORD.unpack(raw)
            require(count <= len(ZERO), 'Invalid FIT transfer length')
            data = self.stream.read(count)
            require(len(data) == count, 'Truncated FIT transfer')
            self.frame(pos, data)
            if not count:
                require(pos == self.size and self.stream.read(32) == self.digest.digest()
                        and not self.stream.read(1), 'FIT transfer digest mismatch')
                return
            if data != ZERO[:count]:
                cache.write(pos, data)


class HeaderReader:
    """Read the authenticated header and then replay it for consume's full SHA-256 check."""
    def __init__(self, stream):
        self.stream = stream
        start = stream.read(len(MAGIC) + 4)
        require(start.startswith(MAGIC), 'Invalid physical image')
        size, = struct.unpack('<I', start[len(MAGIC):])
        require(0 < size <= MiB, 'Invalid header length')
        data = stream.read(size)
        require(len(data) == size, 'Truncated header')
        self.head = start + data
        self.header = json.loads(data)

    def read(self, n):
        if not self.head:
            return self.stream.read(n)
        part, self.head = self.head[:n], self.head[n:]
        return part if len(part) == n else part + self.stream.read(n - len(part))


def identity(spare):
    return {key: spare[key] for key in ('Number', 'Size', 'LogicalSectorSize', 'SerialNumber', 'UniqueId')}


def check_cache(cache, sid, digest, spare):
    info = cache.info
    require(info['_snapshot'] == sid and info['_digest'] == digest and info['_spare'] == identity(spare)
            and info['targetSize'] == spare['Size'] and info['dataSize'] == cache.size
            and info['verified'] is True, 'FIT session or destination changed')
    fs = inspect_btrfs(cache.read, 0, cache.size, sparse=True)
    require(fs and not fs['reason'] and fs['total_bytes'] == cache.size,
            'サイズ調整後の Btrfs の容量または割当情報が不正です。')
    return info


def prepare(repo, sid, spare, name):
    binding = repo.cfg['FolderImage']
    path, token = scratch(repo.home)
    require(sid == binding['snapshot'] and spare['IsOffline'] is True and spare['Ready'] is True,
            'Invalid FIT request')
    with repo.dump(sid) as stream:
        tap = HeaderReader(stream)
        image = dict(header=tap.header, digest=binding['digest'])
        source = tap.header['source']
        require(source['Size'] == binding['size'] and tap.header['mode'] == repo.cfg['Mode']
                and spare['LogicalSectorSize'] == source['LogicalSectorSize']
                and all(spare[k].strip() and spare[k].strip().lower() != source[k].strip().lower()
                        for k in ('UniqueId', 'SerialNumber')), 'Invalid recovery source or disk')
        sizes = geometry(image, spare['Size'])
        old, new = sizes['oldDataSize'], sizes['dataSize']
        require(old == tap.header['partitions'][8]['total_bytes'], 'Unexpected filesystem size')
        with linux_copy(name, old, new) as (writer, reader):
            upload = Transfer(writer, old)
            info = stage_fit(image, spare['Size'], lambda: nullcontext(tap), upload.send, repo.report)
            upload.finish(info)
            with FitWriter(path, token, new) as out:
                Transfer(reader, new).receive(out)
                out.finish(dict(info, _snapshot=sid, _spare=identity(spare)))
    repo.check()
    with FitReader(path, token) as cached:
        check_cache(cached, sid, binding['digest'], spare)
    return dict(fitVerified=True, dataSize=new, oldDataSize=old, targetSize=spare['Size'])
