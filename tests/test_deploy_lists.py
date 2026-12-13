"""お客様用 / 初期設定用 / 開発用 の一覧が、リポジトリの全ファイルを重複なく分けていることを確認する。"""
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
LISTS = ('customer-files.txt', 'initial-setup-files.txt', 'dev-files.txt')


def load(name):
    text = (ROOT / 'deploy' / name).read_text(encoding='utf-8-sig')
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

    def test_customer_files_do_not_reference_removed_scripts(self):
        # お客様 PC に残すスクリプトが、初期設定後に消すファイルを読み込んでいないこと。
        # (コンソールの「ショートカットを作り直す」だけは setup\setup-all.ps1 を探し、無ければ案内を出す既知の例外)
        removed = [e for e in load('initial-setup-files.txt') if not e.endswith('/') and e.endswith(('.ps1', '.psm1', '.cs'))]
        names = [Path(e).name for e in removed]
        for entry in load('customer-files.txt'):
            path = ROOT / entry
            if path.suffix not in ('.ps1', '.psm1') or not path.is_file():
                continue
            for lineno, line in enumerate(path.read_text(encoding='utf-8-sig').splitlines(), 1):
                code = line.split('#', 1)[0]
                if 'Join-Path' not in code and 'Import-Module' not in code:
                    continue
                for n in names:
                    self.assertNotIn(n, code, f'{entry}:{lineno} が初期設定用の {n} を使っています')


if __name__ == '__main__':
    unittest.main()
