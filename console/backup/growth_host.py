"""Check the Windows identity on both sides of a narrowly scoped WSL 2 hand-off."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
from uuid import UUID

BASE = Path(__file__).resolve().parent
sys.path.insert(0, str(BASE))
from btrfs_blocks import inspect_btrfs
from disk_io import gpt, PhysicalDisk, require
from image_stream import LINUX, SWAP
from repository import environment, read_json, snapshot_id


def wsl(*args, data=b'', limit=60):
    exe = Path(os.environ['SystemRoot']) / 'System32/wsl.exe'
    result = subprocess.run([exe, *args], input=data, capture_output=True, timeout=limit)
    require(result.returncode == 0, 'WSL 2 の操作が失敗しました。Linux 環境と SSD の接続状態を確認してください。')
    return result.stdout


def distributions(*args):
    raw = wsl('--list', *args, '--quiet')
    names = raw.decode('utf-16-le' if b'\0' in raw else 'utf-8').lstrip('\ufeff').splitlines()
    return [n.strip() for n in names if n.strip()]


def only_selected(name):
    require(not set(distributions('--running')).difference([name]),
            'ほかの WSL 環境が稼働中です。作業を保存して終了してからやり直してください。')


def linux(name, *args):
    output = wsl('-d', name, '-u', 'root', '--cd', '/', '--exec', '/usr/bin/python3', '-I', '-B',
                 '-', *args, data=(BASE / 'growth_linux.py').read_bytes(), limit=None)
    return json.loads(output.decode('utf-8'))


def probe(name):
    require(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,99}', name) and name in distributions(),
            '指定した WSL ディストリビューションがありません。')
    only_selected(name)
    result = linux(name, 'probe')
    require(isinstance(result.get('before'), list) and result['before']
            and all(re.fullmatch('sd[a-z]+', x) for x in result['before']) and
            re.fullmatch(r'btrfs-progs v[0-9][0-9.a-zA-Z_-]*', result['version']),
            'WSL 2 と btrfs-progs を確認できません。')
    return result


def load_plan(config):
    root = Path(os.environ['LOCALAPPDATA']) / 'EdgeBoxFolderRestore'
    cfg = json.loads(read_json(config))
    home = config.parent
    require(home == root / snapshot_id(cfg['RepositoryId']) and config.resolve() == config,
            'Invalid private recovery workspace')
    restored = json.loads(read_json(home / 'restored.json'))
    plan = json.loads(read_json(home / 'prepared.json'))
    selected = environment('GROW')
    info, spare, source = restored['growth'], restored['spare'], restored['source']
    require(plan['Phase'] == 'growing' and plan['Larger'] == restored['larger'] == 'grow'
            and plan['Growth'] == info == selected['growth'] and info['verified'] is True
            and plan['Snapshot'] == restored['snapshot'] == selected['snapshot'] == cfg['FolderImage']['snapshot']
            and plan['Digest'] == restored['digest'] == selected['digest'] == cfg['FolderImage']['digest']
            and spare == plan['Spare'] == selected['spare'] and spare['IsOffline'] is True
            and spare['Ready'] is True and type(spare['Number']) is int and 0 <= spare['Number'] < 2**31
            and spare['LogicalSectorSize'] == source['LogicalSectorSize'] in (512, 4096)
            and spare['Size'] == info['targetSize'] >= source['Size'] + 16 * 2**30
            and info['dataNumber'] == 9 and info['swapNumber'] == 10
            and info['dataOffset'] + info['dataSize'] == info['swapOffset'] >= source['Size']
            and info['fsSize'] == info['oldDataSize'] < info['dataSize']
            and source['DiskGuid'] == selected['diskGuid']
            and all(str(spare[k]).strip() and spare[k].strip().lower() != source[k].strip().lower()
                    for k in ('UniqueId', 'SerialNumber')), 'Recovery plan or SSD changed')
    return restored


def inspect_disk(receipt, *, finished):
    info, spare = receipt['growth'], receipt['spare']
    sector = spare['LogicalSectorSize']
    disk = dict(spare, DiskNumber=spare['Number'], DiskGuid=receipt['source']['DiskGuid'])
    with PhysicalDisk(disk) as device:
        parts = gpt(device.read, disk)
        require(len(parts) == 10 and parts[-2:] == [
            (info['dataOffset'], info['dataSize'], 9, LINUX),
            (info['swapOffset'], info['swapSize'], 10, SWAP)], 'Unexpected data or swap partition')
        raw = device.read(0, 2 * sector + 16384)
        for index, key in ((8, 'dataGuid'), (9, 'swapGuid')):
            off = 2 * sector + index * 128 + 16
            require(UUID(bytes_le=raw[off:off + 16]) == UUID(info[key]), 'Partition GUID changed')
        start, length = info['dataOffset'], info['dataSize']
        sb = device.read(start + 65536, 4096)
        fs = inspect_btrfs(device.read, start, length, sparse=True)
        require(fs and not fs['reason'] and str(UUID(bytes=sb[32:48])) == info['fsUuid']
                and sb[299:555].split(b'\0')[0] == b'VAR_FIELD' and
                fs['total_bytes'] in ([length] if finished else [info['fsSize'], length]),
                'Btrfs の識別情報、実容量または割当情報を照合できません。')
        digest = hashlib.sha256()
        for pos in range(0, info['swapSize'], 4 << 20):
            digest.update(device.read(info['swapOffset'] + pos, min(4 << 20, info['swapSize'] - pos)))
        require(digest.hexdigest() == info['swapSha256'], 'Moved swap differs from the original')
        return dict(gptSha256=hashlib.sha256(raw).hexdigest(),
                    superSha256=hashlib.sha256(sb).hexdigest(), sector=sector, total=fs['total_bytes'])


def apply(config, name):
    receipt = load_plan(config)
    info = receipt['growth']
    # Always release Windows' exclusive read handle before attaching the drive.
    before = inspect_disk(receipt, finished=False)
    state = probe(name)
    disk = r'\\.\PHYSICALDRIVE' + str(receipt['spare']['Number'])
    request = dict(info, **before, before=state['before'])
    arg = base64.b64encode(json.dumps(request).encode('ascii')).decode('ascii')
    only_selected(name)
    wsl('--mount', disk, '--bare', limit=None)
    try:
        only_selected(name)
        result = linux(name, 'grow', arg)
        require(result['verified'] is True and result['size'] == info['dataSize'], 'Incomplete Linux check')
    finally:
        # Never detach an unrelated drive or shut down a guest.
        wsl('--unmount', disk, limit=None)
    for retry in range(10):
        try:
            after = inspect_disk(receipt, finished=True)
            break
        except OSError:
            if retry == 9:
                raise
            time.sleep(1)
    require(before['gptSha256'] == after['gptSha256'] and load_plan(config) == receipt,
            'GPT or local restoration receipt changed')
    return result


def main():
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument('action', choices=('list', 'probe', 'grow'))
    parser.add_argument('--distro', default='')
    parser.add_argument('--config', type=Path)
    args = parser.parse_args()
    if args.action == 'list':
        result = dict(names=[n for n in distributions() if re.fullmatch('[A-Za-z0-9][A-Za-z0-9_.-]{0,99}', n)])
    elif args.action == 'probe':
        result = probe(args.distro)
    else:
        result = apply(args.config, args.distro)
    print(json.dumps(result))


if __name__ == '__main__':
    try:
        main()
    except (Exception, KeyboardInterrupt) as e:
        reason = str(e) if type(e) is ValueError else type(e).__name__
        sys.exit('拡張処理を中止しました。' + reason)
