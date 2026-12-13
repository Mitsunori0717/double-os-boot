"""お客様用 / 初期設定用 / 開発用 の一覧が、リポジトリの全ファイルを重複なく分けていることを確認する。"""
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
LISTS = ('customer-files.txt', 'initial-setup-files.txt', 'dev-files.txt')


def load(name):
    text = (ROOT / 'setup' / 'engine' / name).read_text(encoding='utf-8-sig')
    return [s.strip() for s in text.splitlines() if s.strip() and not s.strip().startswith('#')]


def covers(entry, path):
    return path == entry or (entry.endswith('/') and path.startswith(entry))


class DeployListTests(unittest.TestCase):
    @unittest.skipUnless((ROOT / '.git').exists(), 'Git index required')
    def test_every_tracked_file_is_in_exactly_one_list(self):
        tracked = subprocess.check_output(['git', 'ls-files', '-z'], cwd=ROOT).decode().split('\0')[:-1]
        lists = {name: load(name) for name in LISTS}
        for path in tracked:
            hits = [name for name, entries in lists.items() for e in entries if covers(e, path)]
            self.assertEqual(len(hits), 1, f'{path}: {hits}')

    def test_every_entry_exists(self):
        for name in LISTS:
            for entry in load(name):
                self.assertTrue((ROOT / entry.rstrip('/')).exists(), f'{name}: {entry}')

    @unittest.skipUnless((ROOT / '.git').exists(), 'Git index required')
    def test_customer_files_do_not_reference_removed_scripts(self):
        # console (お客様 PC に残す) のスクリプトが、初期設定後に消す setup のスクリプトを読み込んでいないこと。
        # (『Edge Box 起動』『設定』の 00 / 08 は、残っているときだけアイコンを作り直す任意の対象なので除く)
        optional = {'00-field-launcher.ps1', '08-settings-console.ps1'}
        tracked = subprocess.check_output(['git', 'ls-files', 'setup'], cwd=ROOT).decode().split()
        names = sorted({Path(f).name for f in tracked if f.endswith(('.ps1', '.psm1', '.cs'))} - optional)
        for entry in load('customer-files.txt'):
            path = ROOT / entry
            if path.suffix not in ('.ps1', '.psm1') or not path.is_file():
                continue
            for lineno, line in enumerate(path.read_text(encoding='utf-8-sig').splitlines(), 1):
                code = line.split('#', 1)[0]
                if 'Join-Path' not in code and 'Import-Module' not in code:
                    continue
                if ('setup\\' in code or 'setup/' in code) and not any(o in code for o in optional):
                    self.fail(f'{entry}:{lineno} が初期設定フォルダーを参照しています')
                for n in names:
                    self.assertNotIn(n, code, f'{entry}:{lineno} が初期設定用の {n} を使っています')


if __name__ == '__main__':
    unittest.main()
