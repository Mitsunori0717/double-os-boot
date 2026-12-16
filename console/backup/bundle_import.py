"""Open a single recovery generation without registering it as a backup destination."""
import argparse
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from bundle_export import (_check_folder, _local_parent, _no_reparse, _private_directory,
                           _regular, BINARY, BINARY_HASH, Repository, physical_snapshot,
                           publish, read_json, require, separate, snapshot_id)


def _bounded(path, limit):
    require(_regular(path) and 0 < path.stat().st_size <= limit, '復旧用ファイルの形式が不正です。')
    return path


def preview(folder):
    folder = Path(folder)
    if folder.name.lower() == 'physical' and not (folder / 'Verified.json').exists():
        folder = folder.parent
    require(os.name == 'nt' and re.fullmatch('[A-Za-z]:', folder.drive)
            and folder.is_absolute() and folder != Path(folder.anchor)
            and '..' not in folder.parts and folder.resolve() == folder
            and all(not p.endswith((' ', '.')) and ':' not in p for p in folder.parts[1:]),
            'ローカルの復旧フォルダーを選択してください。')
    for part in (*reversed(folder.parents), folder, folder / 'Physical', folder / 'Offline'):
        _no_reparse(part)
    record = json.loads(read_json(_bounded(folder / 'Verified.json', 65536)))
    require(record['verified'] is True and record['mode'] in ('Used', 'Full') and
            type(record['size']) is int and 0 < record['size'] < 2**60 and record['size'] % 512 == 0,
            '検証済みの物理バックアップが必要です。')
    stamp = datetime.fromisoformat(record['verifiedLocalTime'].replace('/', '-'))
    _bounded(folder / 'Physical' / 'config', 1024**2)
    _bounded(folder / 'RecoveryCode.txt', 1024)
    tool = _bounded(folder / 'Offline' / BINARY, 128 * 1024**2)
    require(hashlib.sha256(tool.read_bytes()).hexdigest() == BINARY_HASH, '同梱ツールが一致しません。')
    # Return only validated display fields, never secrets or arbitrary media-supplied options.
    return dict(folder=str(folder), snapshot=snapshot_id(record['snapshot']),
                repositoryId=snapshot_id(record['repositoryId']), digest=snapshot_id(record['digest']),
                verifiedLocalTime=stamp.isoformat(timespec='seconds'), mode=record['mode'], size=record['size'])


def _workspace(folder, identity):
    root = Path(os.environ['LOCALAPPDATA']) / 'EdgeBoxFolderRestore'
    separate(root, folder)
    home = root / snapshot_id(identity)
    for directory in (root, home):
        _local_parent(directory)
        if not os.path.lexists(directory):
            _private_directory(directory)
        else:
            _check_folder(directory)
    tool = home / 'tool'
    for directory in (root / 'cache', tool):
        directory.mkdir(exist_ok=True)
        _no_reparse(directory)
    exe = tool / BINARY
    if not os.path.lexists(exe):
        content = _bounded(folder / 'Offline' / BINARY, 128 * 1024**2).read_bytes()
        require(hashlib.sha256(content).hexdigest() == BINARY_HASH, '同梱ツールが一致しません。')
        publish([(exe, content)])
    _bounded(exe, 128 * 1024**2)
    return home


def stage(folder, identity, sid, digest):
    info = preview(folder)
    require((info['repositoryId'], info['snapshot'], info['digest']) == (identity, sid, digest),
            '選択後に復旧フォルダーが変わりました。')
    folder = Path(info['folder'])
    home = _workspace(folder, identity)
    cfg = dict(Repository=str(folder / 'Physical'), RepositoryId=identity, Mode=info['mode'],
               Threads=4, Compression='auto', ReserveGiB=40, MaxMinutes=90,
               FolderImage=dict(snapshot=sid, digest=digest, size=info['size']))
    data = json.dumps(cfg, sort_keys=True).encode('ascii')
    # A new mount letter must not overwrite a running operation's configuration.
    path = home / ('read-' + hashlib.sha256(data).hexdigest()[:32] + '.json')
    if not os.path.lexists(path):
        publish([(path, data)])
    require(_bounded(path, 65536).read_bytes() == data, '専用の復元設定が一致しません。')
    repo = Repository(path)
    repo.check()
    require(physical_snapshot(repo) == sid, '保存 ID が異なります。')
    # Structural check only. The SSD actions all call Get-VerifiedImage before use.
    return dict(config=str(path), snapshot=sid)


def main():
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument('action', choices=('preview', 'stage'))
    parser.add_argument('--folder', required=True)
    parser.add_argument('--repository-id')
    parser.add_argument('--snapshot')
    parser.add_argument('--digest')
    args = parser.parse_args()
    result = preview(args.folder) if args.action == 'preview' else stage(
        args.folder, args.repository_id, args.snapshot, args.digest)
    print(json.dumps(result))


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit('復旧フォルダーの読み込みを中止しました。')
    except Exception as exc:
        sys.exit(f'復旧フォルダーを開けません。検証記録・復旧コード・同梱ファイルを確認してください。({type(exc).__name__})')
