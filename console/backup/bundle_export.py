"""Create a self-contained, single-generation Edge Box recovery folder."""
import argparse
import base64
import ctypes
from ctypes import wintypes
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import stat
import string
import subprocess
import sys
from threading import Event, Thread

BASE = Path(__file__).resolve().parent
sys.path.insert(0, str(BASE))
from transfer import (BINARY, BINARY_HASH, IMAGE, TAG, Repository, TransferRepository,
                      checked_paths, physical_snapshot, publish, read_json,
                      require, separate, snapshot_id)
from repository import consume, show_progress


def _notice(message):
    # Keep the command's JSON output independent of the console code page.
    if os.name == 'nt' and os.environ.get('EDGEBOX_PROGRESS') == '1':
        try:
            with open('CONOUT$', 'w', encoding='utf-8') as out:
                print(message, file=out)
        except (OSError, ValueError):
            pass


def _copy(dest, source, target, sid):
    stop = Event()

    def report():
        while not stop.wait(30):
            try:
                stored = sum(p.stat().st_size for p in (target / 'data').glob('*/*') if _regular(p))
                _notice(f'  1/3  コピー中    書き出し済み {stored / 2**30:,.2f} GiB')
            except OSError:
                pass

    _notice('  1/3  独立した保管先へコピーしています。')
    thread = Thread(target=report, daemon=True) if os.environ.get('EDGEBOX_PROGRESS') == '1' else None
    if thread:
        thread.start()
    try:
        dest.run('copy', '--from-repo', str(source.repo), '--from-password-file', str(source.key), sid)
    finally:
        stop.set()
        if thread:
            thread.join(timeout=1)


def _read_image(repo, sid):
    with repo.dump(sid) as stream:
        return consume(stream, report=show_progress)


def _regular(path):
    info = path.lstat()
    return stat.S_ISREG(info.st_mode) and not getattr(info, 'st_file_attributes', 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT


def _receipt(source, sid):
    path = source.home / (snapshot_id(sid) + '.json')
    require(_regular(path) and path.stat().st_size <= 2**20, '検証記録を確認できません。')
    record = json.loads(read_json(path))
    require(isinstance(record, dict) and record.get('snapshot') == sid and
            record.get('verified') is True and record.get('mode') in ('Full', 'Used') and
            record.get('repositoryId', source.cfg['RepositoryId']) == source.cfg['RepositoryId'],
            '検証済みの物理バックアップを指定してください。')
    snapshot_id(record['digest'])
    # Imported generations may have no capacity or incremental-storage receipt.
    size, stored = record.get('total'), record.get('stored')
    require((size is None or type(size) is int and 0 < size <= 2**60 and size % 512 == 0)
            and (stored is None or type(stored) is int and 0 <= stored <= 2**61),
            '容量の記録が不正です。')
    return record


def list_snapshots(config):
    source = Repository(config)
    source.check()
    result = []
    for row in json.loads(source.run('snapshots', '--json', '--tag', TAG)) or []:
        try:
            # On Windows restic may prefix the stdin filename with its drive.
            # The file inside the snapshot still has the POSIX path /edgebox.ebk.
            paths = row['paths']
            if (not isinstance(row['tags'], list) or TAG not in row['tags']
                    or not isinstance(paths, list) or len(paths) != 1
                    or not re.fullmatch(r'(?:[a-zA-Z]:)?[\\/]' + re.escape(IMAGE), paths[0])):
                continue
            sid = snapshot_id(row['id'])
            record = _receipt(source, sid)
            when = datetime.fromisoformat(row['time'])
            require(when.tzinfo is not None, '保存時刻が不正です。')
            result.append(dict(snapshot=sid, utc=when.astimezone(timezone.utc).isoformat(),
                               mode=record['mode'], size=record.get('total'), stored=record.get('stored')))
        except (OSError, TypeError, ValueError, KeyError, OverflowError, RecursionError):
            # A stale, incomplete or malformed receipt must never make a generation selectable.
            continue
    return sorted(result, key=lambda r: r['utc'], reverse=True)


def _no_reparse(path):
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and not info.st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT,
            '保存先とその親にリンクやマウントポイントは使えません。')


def _local_parent(folder):
    reserved = getattr(os.path, 'isreserved', lambda part: Path(part).is_reserved())
    require(os.name == 'nt' and folder.is_absolute() and re.fullmatch('[A-Za-z]:', folder.drive)
            and folder != Path(folder.anchor) and '..' not in folder.parts and
            all(not reserved(part) and not part.endswith((' ', '.')) and
                not re.search(r'[:*?"<>|\x00-\x1f]', part) for part in folder.parts[1:]),
            'ローカルドライブ上の新しいフォルダーを絶対パスで指定してください。')
    kernel = ctypes.WinDLL('kernel32', use_last_error=True)
    fs = ctypes.create_unicode_buffer(64)
    flags = wintypes.DWORD()
    require(kernel.GetDriveTypeW(folder.anchor) in (2, 3) and
            kernel.GetVolumeInformationW(folder.anchor, None, 0, None, None, ctypes.byref(flags), fs, len(fs))
            and fs.value.upper() == 'NTFS' and flags.value & 8,  # FILE_PERSISTENT_ACLS
            'アクセス権を保護できるローカル NTFS ドライブを指定してください。')
    for parent in reversed(folder.parents):
        _no_reparse(parent)


def _acl(folder, *, verify):
    # Use .NET directly, including in restricted PowerShell module environments.
    shell = Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'
    script = r"""
$ErrorActionPreference='Stop'
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
if ($env:EDGEBOX_BUNDLE_VERIFY -eq '1') {
    $acl=[IO.Directory]::GetAccessControl($env:EDGEBOX_BUNDLE_PATH)
    $allowed=@($sid,'S-1-5-18','S-1-5-32-544')
    if (!$acl.AreAccessRulesProtected -or $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $allowed) { exit 1 }
    $found=@()
    foreach ($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        if ($rule.IdentityReference.Value -notin $allowed -or $rule.AccessControlType -ne 'Allow' -or
            $rule.FileSystemRights -ne 'FullControl' -or [int]$rule.InheritanceFlags -ne 3 -or
            [int]$rule.PropagationFlags -ne 0 -or $rule.IsInherited) { exit 1 }
        $found+=$rule.IdentityReference.Value
    }
    foreach ($id in $allowed) { if ($id -notin $found) { exit 1 } }
    exit 0
}
$acl=[Security.AccessControl.DirectorySecurity]::new()
$acl.SetSecurityDescriptorSddlForm("O:${sid}D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FA;;;$sid)")
[Convert]::ToBase64String($acl.GetSecurityDescriptorBinaryForm())
"""
    result = subprocess.run([shell, '-NoProfile', '-NonInteractive', '-Command', script],
                            env=dict(os.environ, EDGEBOX_BUNDLE_VERIFY=str(int(verify)), EDGEBOX_BUNDLE_PATH=str(folder)),
                            stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
    require(result.returncode == 0, '移行先のアクセス権を確認できません。')
    return base64.b64decode(result.stdout.strip(), validate=True)


def _private_directory(folder):
    """CreateDirectoryW fails on collision and installs the protected DACL at creation."""
    class Attributes(ctypes.Structure):
        _fields_ = [('length', wintypes.DWORD), ('descriptor', ctypes.c_void_p),
                    ('inherit', wintypes.BOOL)]

    descriptor = ctypes.create_string_buffer(_acl(folder, verify=False))
    require(len(descriptor) >= 21, '移行先のアクセス権を取得できません。')
    _local_parent(folder)
    attrs = Attributes(ctypes.sizeof(Attributes), ctypes.addressof(descriptor), False)
    create = ctypes.WinDLL('kernel32', use_last_error=True).CreateDirectoryW
    create.argtypes = [wintypes.LPCWSTR, ctypes.POINTER(Attributes)]
    create.restype = wintypes.BOOL
    if not create(str(folder), ctypes.byref(attrs)):
        raise ctypes.WinError(ctypes.get_last_error())
    _check_folder(folder)


def _check_folder(folder):
    _local_parent(folder)
    _no_reparse(folder)
    _acl(folder, verify=True)


def _password():
    groups = (string.ascii_lowercase, string.ascii_uppercase, string.digits, '-_')
    alphabet = ''.join(groups)
    while True:
        value = ''.join(secrets.choice(alphabet) for _ in range(48))
        if all(any(c in group for c in value) for group in groups):
            return value


def _template(name):
    path = BASE / name
    require(_regular(path) and 0 < path.stat().st_size <= 2**20, '復元用ファイルを確認できません。')
    return path.read_bytes()


def create(config, sid, folder):
    folder = Path(folder)
    _local_parent(folder)
    config, folder = checked_paths(config, folder)
    source = Repository(config)
    separate(folder, source.repo.resolve())
    require(not os.path.lexists(folder), '既に存在するフォルダーには保存できません。')
    source.check()
    record = _receipt(source, sid)
    physical_snapshot(source, sid)
    launcher, guide = _template('restore-folder.cmd'), _template('restore-guide.txt')
    password = _password()
    require(not secrets.compare_digest(source.key.read_bytes().rstrip(b'\r\n'), password.encode('ascii')),
            '独立した復旧コードを作成できません。')
    target = folder / 'Physical'
    dest = TransferRepository(config.parent, target, password)
    _private_directory(folder)
    target.mkdir()
    offline = folder / 'Offline'
    offline.mkdir()
    tool = offline / BINARY
    binary = source.exe.read_bytes()
    require(hashlib.sha256(binary).hexdigest() == BINARY_HASH, 'restic が変更されました。')
    publish([(tool, binary)])
    del binary
    require(hashlib.sha256(tool.read_bytes()).hexdigest() == BINARY_HASH,
            '同梱する restic の照合に失敗しました。')
    dest.exe = tool
    dest.run('init', '--repository-version', '2')
    identity = dest.identity()
    require(identity != source.cfg['RepositoryId'], '元の保存先と移行先が同一です。')
    _copy(dest, source, target, sid)
    copied = physical_snapshot(dest)
    _notice('  2/3  元のバックアップを検証しています。')
    original = _read_image(source, sid)
    header = original['header']
    size = header['source']['Size']
    require(record['digest'] == original['digest'] and record['mode'] == header['mode']
            and record.get('total', size) == size, '元の物理イメージと検証記録が一致しません。')
    _check_folder(folder)
    _no_reparse(target)
    _no_reparse(offline)
    key = folder / 'RecoveryCode.txt'
    publish([(key, (password + '\n').encode('ascii')), (folder / 'はじめに.txt', guide)])
    # Prove the bundled key and executable can read the complete independent copy.
    # The source key and settings stay in the original account's private directory.
    del dest.env['RESTIC_PASSWORD']
    dest.env['RESTIC_PASSWORD_FILE'] = str(key)
    _notice('  3/3  同梱の復旧コードでコピーを全量検証しています。')
    result = _read_image(dest, copied)
    require(result == original and dest.identity() == identity and physical_snapshot(dest) == copied,
            '移行用セットの全量照合に失敗しました。')
    source.check()
    _check_folder(folder)
    report = dict(verified=True, mode=header['mode'], size=size, snapshot=copied,
                  sourceSnapshot=sid, digest=result['digest'], repositoryId=identity,
                  verifiedLocalTime=datetime.now().astimezone().isoformat(timespec='seconds'))
    publish([(folder / 'Verified.json', json.dumps(report, indent=2).encode('utf-8')),
             (folder / 'restore.cmd', launcher)])
    return report


def main():
    parser = argparse.ArgumentParser(allow_abbrev=False)
    commands = parser.add_subparsers(dest='action', required=True)
    listing = commands.add_parser('list', allow_abbrev=False)
    listing.add_argument('--config', required=True)
    writer = commands.add_parser('create', allow_abbrev=False)
    writer.add_argument('--config', required=True)
    writer.add_argument('--snapshot', required=True)
    writer.add_argument('--folder', required=True)
    args = parser.parse_args()
    result = list_snapshots(args.config) if args.action == 'list' else create(args.config, args.snapshot, args.folder)
    print(json.dumps(result))


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit('移行用セットの処理を中止しました。')
    except Exception as exc:
        # Never echo a subprocess environment, a password, or untrusted receipt fields.
        sys.exit(f'移行用セットの処理に失敗しました。保存先・検証記録を確認してください。({type(exc).__name__})')
