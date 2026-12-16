"""WSL 2 worker. No mount, device-node creation, shell, or repair mode."""
import base64
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import stat
import struct
import subprocess
import sys
import time
from uuid import UUID


def ensure(test, message):
    if not test:
        raise ValueError(message)


def tools():
    os.environ.update(PATH='/usr/sbin:/usr/bin:/sbin:/bin', LC_ALL='C')
    ensure(os.geteuid() == 0 and 'wsl2' in platform.release().lower(), 'WSL 2 required')
    binary = shutil.which('btrfs')
    ensure(binary, 'Install btrfs-progs 6.17 or later')
    version = subprocess.check_output([binary, '--version'], text=True).splitlines()[0]
    match = re.match(r'btrfs-progs v(\d+)\.(\d+)', version)
    ensure(match and tuple(map(int, match.groups())) >= (6, 17), 'btrfs-progs 6.17 or later required')
    help_text = subprocess.run([binary, 'filesystem', 'resize', '--help'],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT).stdout
    ensure(b'--offline' in help_text, 'Offline resize unavailable')
    return binary, version


def disks():
    return sorted(p.name for p in Path('/sys/block').iterdir() if re.fullmatch(r'sd[a-z]+', p.name))


def block(entry):
    node = Path('/dev') / entry.name
    status = node.stat()
    ensure(stat.S_ISBLK(status.st_mode) and not node.is_symlink() and
           f'{os.major(status.st_rdev)}:{os.minor(status.st_rdev)}' == (entry / 'dev').read_text().strip(),
           'Device node changed')
    return node


def value(path):
    return int(path.read_text().strip())


def locate(plan):
    added = set(disks()).difference(plan['before'])
    ensure(len(added) == 1 and set(plan['before']).issubset(disks()), 'Ambiguous new disk')
    disk = Path('/sys/block') / added.pop()
    sector = plan['sector']
    ensure(value(disk / 'size') * 512 == plan['targetSize'] and value(disk / 'ro') == 0
           and value(disk / 'queue/logical_block_size') == sector, 'Invalid disk geometry')
    entries = {value(p / 'partition'): p for p in disk.iterdir() if (p / 'partition').is_file()}
    ensure(set(entries) == set(range(1, 11)), 'Unexpected partition list')
    mounted = {line.split()[2] for line in Path('/proc/self/mountinfo').read_text().splitlines()}
    active = {line.split()[0] for line in Path('/proc/swaps').read_text().splitlines()[1:]}
    for p in (disk, *entries.values()):
        ensure((p / 'dev').read_text().strip() not in mounted and str(block(p)) not in active
               and not any((p / 'holders').iterdir()) and value(p / 'ro') == 0, 'Disk is in use')
    for key, n in (('data', 9), ('swap', 10)):
        ensure(value(entries[n] / 'start') * 512 == plan[key + 'Offset'] and
               value(entries[n] / 'size') * 512 == plan[key + 'Size'], 'Partition bounds changed')
    with block(disk).open('rb', buffering=0) as handle:
        table = handle.read(2 * sector + 16384)
    ensure(hashlib.sha256(table).hexdigest() == plan['gptSha256'], 'Wrong GPT')
    return block(entries[9])


def inspect(path, plan):
    with path.open('rb', buffering=0) as handle:
        handle.seek(65536)
        sb = handle.read(4096)
    ensure(len(sb) == 4096 and sb[64:72] == b'_BHRfS_M' and
           sb[299:555].split(b'\0')[0] == b'VAR_FIELD' and
           str(UUID(bytes=sb[32:48])) == plan['fsUuid'] and sb[32:48] == sb[283:299] and
           struct.unpack_from('<Q', sb, 136)[0] == 1 and
           struct.unpack_from('<Q', sb, 201)[0] == plan['deviceId'] and
           not any(sb[96:112]), 'Unexpected Btrfs device or pending log')
    total = struct.unpack_from('<Q', sb, 112)[0]
    ensure(total in (plan['fsSize'], plan['dataSize']) and total == struct.unpack_from('<Q', sb, 209)[0],
           'Unexpected Btrfs size')
    return total, hashlib.sha256(sb).hexdigest()


def resize(binary, path, plan, revalidate):
    # The command-line entry point obtains this path solely from locate().
    old, digest = inspect(path, plan)
    ensure(digest == plan['superSha256'] and 0 < plan['fsSize'] < plan['dataSize']
           and plan['dataSize'] % 1048576 == 0, 'Btrfs metadata changed')
    check = [binary, 'check', '--readonly', str(path)]
    subprocess.run(check, check=True, stdout=subprocess.DEVNULL)
    ensure(revalidate() == path and inspect(path, plan) == (old, digest), 'Device changed before resize')
    if old < plan['dataSize']:
        subprocess.run([binary, 'filesystem', 'resize', '--offline', str(plan['dataSize']), str(path)],
                       check=True, stdout=subprocess.DEVNULL)
        subprocess.run(check, check=True, stdout=subprocess.DEVNULL)
    ensure(revalidate() == path and inspect(path, plan)[0] == plan['dataSize'], 'Resize not verified')
    return dict(size=plan['dataSize'], resized=old < plan['dataSize'], verified=True)


def main():
    binary, version = tools()
    if sys.argv[1:] == ['probe']:
        print(json.dumps(dict(version=version, before=disks())))
        return
    ensure(len(sys.argv) == 3 and sys.argv[1] == 'grow', 'Invalid operation')
    plan = json.loads(base64.b64decode(sys.argv[2], validate=True))
    for _ in range(20):
        if set(disks()) != set(plan['before']):
            break
        time.sleep(0.25)
    path = locate(plan)
    print(json.dumps(resize(binary, path, plan, lambda: locate(plan))))


if __name__ == '__main__':
    main()
