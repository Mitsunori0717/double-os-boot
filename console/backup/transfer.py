"""Move one physical image between independently encrypted restic repositories."""
import argparse
from datetime import datetime, timezone
import getpass
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import warnings

sys.path.insert(0, str(Path(__file__).resolve().parent))
from repository import (BINARY, BINARY_HASH, IMAGE, TAG, Repository, consume, read_json,
                        require, snapshot_id)


def ask_password():
    require(sys.stdin is sys.__stdin__ and sys.stdin.isatty() and sys.stderr.isatty(),
            '対話端末で実行してください。')
    with warnings.catch_warnings():
        warnings.simplefilter('error', getpass.GetPassWarning)
        password = getpass.getpass('移行用パスフレーズ（半角英字・数字・記号を含む16文字以上） ')
        require(re.fullmatch(r'[!-~]{16,}', password) and re.search('[a-zA-Z]', password)
                and re.search('[0-9]', password) and re.search('[^a-zA-Z0-9]', password),
                '半角英字、数字、記号すべてを含む16文字以上で入力してください。空白は使えません。')
        confirm = getpass.getpass('確認のため、もう一度入力してください。 ')
        require(confirm.isascii() and secrets.compare_digest(password, confirm),
                'パスフレーズが一致しません。')
    return password


def separate(path, other):
    require(not path.is_relative_to(other) and not other.is_relative_to(path),
            '設定、元の保存先、移行先は独立したフォルダーにしてください。')


def checked_paths(config, repository):
    config, target = Path(config), Path(repository)
    for path in (config, target):
        require(path.is_absolute() and path != Path(path.anchor) and '..' not in path.parts
                and not str(path).startswith(('\\\\.', '\\\\?')) and path.resolve() == path
                and all(not part.endswith((' ', '.')) and not re.search(r'[:*?"<>|\x00-\x1f]', part)
                        for part in path.parts[1:]), 'リンクを含まない絶対パスを指定してください。')
    require(config.suffix.lower() == '.json' and config.parent.is_dir(),
            '既存の設定用フォルダーを指定してください。')
    separate(config.parent, target)
    return config, target


class TransferRepository(Repository):
    """Use the existing verified restic reader, without creating any key file on export."""

    def __init__(self, home, target, password):
        self.repo = target
        self.exe = home / 'tool' / BINARY
        require(hashlib.sha256(self.exe.read_bytes()).hexdigest() == BINARY_HASH,
                'restic の実行ファイルを確認できません。')
        self.env = {k: v for k, v in os.environ.items() if not k.upper().startswith('RESTIC_')}
        self.env.update(RESTIC_PASSWORD=password, RESTIC_REPOSITORY=str(target),
                        RESTIC_CACHE_DIR=str(home / 'cache'), GOMAXPROCS='4', RESTIC_COMPRESSION='auto')


def physical_snapshot(repo, sid=None):
    # A transfer repository must contain exactly one snapshot. Never select "latest".
    args = [snapshot_id(sid)] if sid is not None else []
    rows = json.loads(repo.run('snapshots', '--json', *args))
    require(len(rows) == 1 and TAG in rows[0].get('tags', []),
            '物理バックアップを1世代だけ指定してください。')
    selected = snapshot_id(rows[0]['id'])
    require(sid is None or sid == selected, '指定された世代がありません。')
    items = [json.loads(line) for line in repo.run('ls', '--json', selected).splitlines()]
    require(len(items) == 2 and items[1].get('type') == 'file' and items[1].get('path') == '/' + IMAGE,
            '物理イメージ以外の内容が含まれています。')
    return selected


def read_image(repo, sid):
    with repo.dump(sid) as stream:
        return consume(stream)


def export_snapshot(config, repository, sid):
    config, target = checked_paths(config, repository)
    source = Repository(config)
    separate(target, source.repo.resolve())
    require(target.parent.is_dir() and not os.path.lexists(target),
            '既存のフォルダーの下に、新しい移行先フォルダーを指定してください。')
    source.check()
    sid = physical_snapshot(source, snapshot_id(sid))
    password = ask_password()
    require(not secrets.compare_digest(source.key.read_bytes().rstrip(b'\r\n'), password.encode('ascii')),
            '元の復号鍵とは異なる移行用パスフレーズを使ってください。')
    dest = TransferRepository(config.parent, target, password)
    target.mkdir()  # Refuse an existing directory even if it appeared during the prompt.
    dest.run('init', '--repository-version', '2')
    repo_id = dest.identity()
    require(repo_id != source.cfg['RepositoryId'], '移行先の識別子が元の保存先と同じです。')
    dest.run('copy', '--from-repo', str(source.repo), '--from-password-file', str(source.key), sid)
    copied = physical_snapshot(dest)
    original = read_image(source, sid)
    receipt = config.parent / (sid + '.json')
    if receipt.is_file():
        record = json.loads(read_json(receipt))
        require(record['snapshot'] == sid and record['digest'] == original['digest'],
                '元イメージの検証記録と一致しません。')
    result = read_image(dest, copied)
    require(result['digest'] == original['digest'] and dest.identity() == repo_id,
            '移行先のイメージを照合できません。')
    return dict(snapshot=copied, sourceSnapshot=sid, digest=result['digest'], repositoryId=repo_id)


def publish(files):
    # Exclusive creation only. The config becomes visible after its key and receipt.
    created = []
    try:
        for path, data in files:
            with path.open('xb') as output:
                created.append(path)
                output.write(data)
                output.flush()
                os.fsync(output.fileno())
    except BaseException:
        for path in reversed(created):
            path.unlink(missing_ok=True)
        raise


def require_private_home(home):
    """Fail closed if called without the launcher's account-specific ACL setup."""
    require(os.name == 'nt', 'Windows で受け取ってください。')
    powershell = Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'
    script = r"""
$ErrorActionPreference='Stop'
$user=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$allowed=@($user,'S-1-5-18','S-1-5-32-544')
$folder=Get-Item -LiteralPath $env:EDGEBOX_TRANSFER_HOME -Force
if (!$folder.PSIsContainer -or ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) { exit 1 }
$acl=Get-Acl -LiteralPath $folder.FullName
if (!$acl.AreAccessRulesProtected -or $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $allowed) { exit 1 }
$found=@()
foreach ($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
    if ($rule.IdentityReference.Value -notin $allowed -or $rule.AccessControlType -ne 'Allow') { exit 1 }
    if ($rule.FileSystemRights -eq 'FullControl' -and
        ($rule.InheritanceFlags -band [Security.AccessControl.InheritanceFlags]::ObjectInherit)) {
        $found+=$rule.IdentityReference.Value
    }
}
foreach ($sid in $allowed) { if ($sid -notin $found) { exit 1 } }
exit 0
"""
    probe = subprocess.run([powershell, '-NoProfile', '-NonInteractive', '-Command', script],
                           env=dict(os.environ, EDGEBOX_TRANSFER_HOME=str(home)), capture_output=True,
                           stdin=subprocess.DEVNULL, timeout=30)
    require(probe.returncode == 0, '復号鍵の保管先のアクセス権を確認できません。')


def import_snapshot(config, repository, sid=None):
    config, target = checked_paths(config, repository)
    home = config.parent
    # The Windows launcher secures this directory before installing the verified tool.
    require(config == Path(os.environ['LOCALAPPDATA']) / 'EdgeBoxBackup' / 'config.json',
            '受け取りには実行ユーザー専用の設定先を使用してください。')
    key = home / 'repository.key'
    require(target.is_dir() and not os.path.lexists(config) and not os.path.lexists(key),
            '移行先が見つからないか、設定または復号鍵が既にあります。')
    require_private_home(home)
    password = ask_password()
    dest = TransferRepository(home, target, password)
    repo_id = dest.identity()
    copied = physical_snapshot(dest)
    require(sid is None or snapshot_id(sid) == copied, '移行先の世代が指定と異なります。')
    result = read_image(dest, copied)
    require(dest.identity() == repo_id, '移行先が変更されました。')
    mode = result['header']['mode']
    cfg = dict(Repository=str(target), RepositoryId=repo_id, Mode=mode, Threads=4,
               Compression='auto', ReserveGiB=40, MaxMinutes=90)
    receipt = dict(snapshot=copied, digest=result['digest'], mode=mode, verified=True,
                   verifiedUtc=datetime.now(timezone.utc).isoformat())
    require_private_home(home)
    publish([(key, (password + '\n').encode('ascii')),
             (home / (copied + '.json'), json.dumps(receipt).encode('utf-8')),
             (config, json.dumps(cfg, ensure_ascii=False, indent=2).encode('utf-8'))])
    return dict(snapshot=copied, digest=result['digest'], repositoryId=repo_id)


def main():
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument('action', choices=('export', 'import'))
    parser.add_argument('--config', required=True)
    parser.add_argument('--repository', required=True)
    parser.add_argument('--snapshot')
    options = parser.parse_args()
    action = export_snapshot if options.action == 'export' else import_snapshot
    result = action(options.config, options.repository, options.snapshot)
    print(json.dumps(result))


if __name__ == '__main__':
    try:
        main()
    except (EOFError, KeyboardInterrupt):
        sys.exit('移行を中止しました。')
    except Exception as exc:
        sys.exit(f'移行処理に失敗しました。{exc}')
