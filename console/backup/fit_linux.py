"""Private WSL 2 filesystem sizing. Only a temporary regular file may be attached."""
import ctypes
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time

# growth_linux is supplied in memory by the installed Windows controller.
import growth_linux as fs

CHUNK = 4 * 1024 * 1024
RECORD = struct.Struct('<QI')


def run(*args):
    return subprocess.run(args, stdin=subprocess.DEVNULL, check=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE).stdout


def namespace():
    libc = ctypes.CDLL(None, use_errno=True)
    fs.ensure(libc.unshare(0x00020000) == 0, 'Private mount namespace unavailable')
    run('mount', '--make-rprivate', '/')
    if 'btrfs' not in Path('/proc/filesystems').read_text().split():
        run('modprobe', 'btrfs')
    fs.ensure('btrfs' in Path('/proc/filesystems').read_text().split(), 'Btrfs kernel module unavailable')
    fs.ensure(all(shutil.which(tool) for tool in ('losetup', 'mount', 'umount')), 'Install util-linux')
    run('losetup', '--find')


def shrink(binary, image, folder, plan):
    # Only attach our scratch copy, never a drive specified by a caller.
    fs.ensure(image.parent == folder and image.is_file() and not image.is_symlink() and
              image.stat().st_nlink == 1 and not Path('/sys/fs/btrfs', plan['fsUuid']).exists(),
              'Unexpected image or duplicate mounted filesystem')
    mnt = folder / 'mnt'
    mnt.mkdir(mode=0o700)
    loop = run('losetup', '--find', '--show', '--nooverlap', str(image)).decode().strip()
    fs.ensure(re.fullmatch('/dev/loop[0-9]+', loop), 'Unexpected loop device')
    backing = Path('/sys/block', Path(loop).name, 'loop/backing_file')

    def verify_loop():
        fs.ensure(backing.read_text().strip() == str(image), 'Loop binding changed')

    try:
        verify_loop()
        fs.ensure(fs.inspect(Path(loop), plan)[0] == plan['fsSize'], 'Invalid source size')
        run('mount', '-t', 'btrfs', '-o', 'subvolid=5,noatime,nodev,nosuid,noexec,nodiscard,skip_balance',
            loop, str(mnt))
        try:
            verify_loop()
            fs.ensure(os.path.ismount(mnt), 'Scratch filesystem is not mounted')
            run(binary, 'filesystem', 'resize', str(plan['deviceId']) + ':' + str(plan['dataSize']), str(mnt))
            run(binary, 'filesystem', 'sync', str(mnt))
        finally:
            run('umount', str(mnt))
    finally:
        verify_loop()
        run('losetup', '--detach', loop)
    for _ in range(50):
        if not backing.exists():
            break
        time.sleep(.1)
    fs.ensure(not backing.exists() and fs.inspect(image, plan)[0] == plan['dataSize'],
              'Filesystem not detached or size mismatch')
    # The filesystem was reduced and unmounted before truncating the file.
    with image.open('r+b') as output:
        output.truncate(plan['dataSize'])
        os.fsync(output.fileno())


def adjust(image, plan, folder):
    binary, _ = fs.tools()
    old, new = plan['fsSize'], plan['dataSize']
    fs.ensure(0 < old == image.stat().st_size and new > 0 and new % 1048576 == 0
              and fs.inspect(image, plan)[0] == old, 'Unexpected Btrfs geometry')
    check = (binary, 'check', '--readonly', '--check-data-csum', str(image))
    run(*check)
    if new < old:
        shrink(binary, image, folder, plan)
    elif new > old:
        run(binary, 'filesystem', 'resize', '--offline', str(new), str(image))
    fs.ensure(image.stat().st_size == new and fs.inspect(image, plan)[0] == new,
              'Adjusted filesystem size mismatch')
    run(*check)


def receive(source, image, old, new):
    digest = hashlib.sha256()
    cursor = 0
    with image.open('xb', buffering=0) as file:
        file.truncate(old)
        while True:
            raw = source.read(RECORD.size)
            pos, count = RECORD.unpack(raw)
            digest.update(raw)
            fs.ensure(cursor <= pos <= old - count and count <= CHUNK, 'Invalid image range')
            if not count:
                fs.ensure(pos == old and source.read(32) == digest.digest(), 'Invalid scratch image hash')
                break
            data = source.read(count)
            digest.update(data)
            file.seek(pos)
            fs.ensure(len(data) == count and file.write(data) == count, 'Short image transfer')
            cursor = pos + count
        os.fsync(file.fileno())
    plan = json.loads(source.readline(4096))
    fs.ensure(plan['fsSize'] == old and plan['dataSize'] == new and not source.read(1), 'Invalid geometry')
    return plan


def transmit(image, output):
    digest = hashlib.sha256()
    size = image.stat().st_size
    cursor = 0
    with image.open('rb', buffering=0) as file:
        while cursor < size:
            try:
                pos = file.seek(cursor, os.SEEK_DATA)
            except OSError as exc:
                if exc.errno != errno.ENXIO:
                    raise
                break
            end = file.seek(pos, os.SEEK_HOLE)
            fs.ensure(cursor <= pos < end <= size, 'Invalid sparse file map')
            file.seek(pos)
            while pos < end:
                data = file.read(min(end - pos, CHUNK))
                fs.ensure(data, 'Short resized file read')
                record = RECORD.pack(pos, len(data))
                digest.update(record)
                digest.update(data)
                output.write(record)
                output.write(data)
                pos += len(data)
            cursor = end
    record = RECORD.pack(size, 0)
    digest.update(record)
    output.write(record)
    output.write(digest.digest())
    output.flush()


def main(old, new):
    fs.tools()
    if new < old:
        namespace()
    with tempfile.TemporaryDirectory(prefix='edge-fit-', dir='/var/tmp') as tmp:
        folder = Path(tmp)
        image = folder / 'var-field.img'
        # Announce readiness before Windows reads a potentially very large snapshot.
        sys.stdout.buffer.write(b'FIT1')
        sys.stdout.buffer.flush()
        plan = receive(sys.stdin.buffer, image, old, new)
        adjust(image, plan, folder)
        transmit(image, sys.stdout.buffer)


if __name__ == '__main__':
    try:
        main(int(sys.argv[1]), int(sys.argv[2]))
    except (Exception, KeyboardInterrupt) as exc:
        step = ' '.join(exc.cmd[:2]) if isinstance(exc, subprocess.CalledProcessError) else type(exc).__name__
        sys.exit('FIT failed: ' + step)
