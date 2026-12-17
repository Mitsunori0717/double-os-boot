"""Distribution boundaries, without a TPM or any company private key material."""
import hashlib
import io
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest import mock
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'dev/tools'))
import customer_package as customer


class CustomerPackageTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.output = self.folder / 'client.zip'
        self.public = self.folder / 'public.json'
        self.key = dict(n='ab' * 384, e=65537)
        self.public.write_text(json.dumps(self.key))
        self.company_id = hashlib.sha256(bytes.fromhex(self.key['n'])).hexdigest()
        self.files = dict.fromkeys(customer.RUNTIME, b'committed')
        self.files[customer.package.SPEC] = '\n'.join(sorted(self.files)).encode('ascii')

    def archive(self, args, cwd):
        self.assertEqual(cwd, ROOT)
        if args[:2] == ['git', 'rev-parse']:
            return b'0' * 40 + b'\n'
        self.assertEqual(args[:5], ['git', 'archive', '--format=tar', '0' * 40, '--'])
        self.assertEqual(set(args[5:]), customer.RUNTIME | {customer.package.SPEC})
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode='w') as archive:
            for name, content in self.files.items():
                entry = tarfile.TarInfo(name)
                if content is None:
                    entry.type = tarfile.SYMTYPE
                    entry.linkname = 'untrusted'
                    archive.addfile(entry)
                else:
                    entry.size = len(content)
                    archive.addfile(entry, io.BytesIO(content))
        return data.getvalue()

    def build(self):
        with mock.patch.object(subprocess, 'check_output', side_effect=self.archive):
            return customer.build(self.public, self.company_id, self.output)

    def test_customer_zip_includes_setup_and_pins_only_requested_public_key(self):
        result = self.build()
        self.assertEqual(result['sha256'], hashlib.sha256(self.output.read_bytes()).hexdigest())
        self.assertEqual(result['company_id'], self.company_id)
        self.assertEqual(result['commit'], '0' * 40)
        with zipfile.ZipFile(self.output) as archive:
            names = archive.namelist()
            self.assertEqual(result['files'], len(names))
            self.assertEqual(len(names), len(set(names)))
            self.assertEqual({'console/backup/company-public.json', 'console/backup/company-id.txt'},
                             set(names) - customer.RUNTIME)
            self.assertEqual(archive.read('console/backup/company-id.txt'), (self.company_id + '\n').encode())
            self.assertEqual(json.loads(archive.read('console/backup/company-public.json')), self.key)
            for name in ('customer_keys.py', 'customer-tpm.ps1', 'portable.ps1', 'recovery.ps1',
                         'repository.py', 'db_archive.py', 'console.ps1', 'README.md'):
                self.assertEqual(archive.read('console/backup/' + name), b'committed')
            for name in ('transfer.py', 'bundle_export.py', 'bundle_import.py', 'folder.ps1',
                         'restore-folder.cmd', 'restore-guide.txt', 'prepared.ps1', 'growth.ps1'):
                self.assertNotIn('console/backup/' + name, names)
            for name in names:
                self.assertTrue(name.startswith(('console/', 'setup/')) or name == 'start.cmd')
                self.assertNotIn('/tests/', name)
                self.assertNotIn('.git', name)
            for filename in ('00-check-all.cmd', '04-edgebox-vm.cmd', '99-remove-setup.cmd'):
                self.assertIn('setup/' + filename, names)
            keep = (ROOT / 'setup/engine/customer-files.txt').read_text(encoding='utf-8-sig')
            for item in keep.splitlines():
                if item and not item.startswith('#'):
                    self.assertTrue(any(n.startswith(item) if item.endswith('/') else n == item
                                        for n in names), item)

    def test_rejects_mismatch_and_noncanonical_or_private_key_fields(self):
        for key in (dict(self.key, d='private'), dict(self.key, e=65537.0),
                    dict(self.key, n=self.key['n'].upper()), dict(self.key, n='01'*384),
                    dict(self.key, n='aa'*384), dict(self.key, n='bb'*384), []):
            with self.subTest(field_type=type(key)):
                self.public.write_text(json.dumps(key))
                with self.assertRaises(ValueError):
                    self.build()
        self.public.write_text('{"e":65537,' + json.dumps(self.key)[1:])
        with self.assertRaisesRegex(ValueError, 'DUPLICATE_PUBLIC_KEY_FIELD'):
            self.build()
        self.assertFalse(self.output.exists())

    def test_excludes_unlisted_files_and_rejects_missing_or_linked_sources(self):
        self.files['console/backup/private.txt'] = b'private'
        with self.assertRaisesRegex(ValueError, 'UNEXPECTED_GIT_ENTRY'):
            self.build()
        del self.files['console/backup/private.txt']
        self.files['start.cmd'] = None
        with self.assertRaisesRegex(ValueError, 'UNEXPECTED_GIT_ENTRY'):
            self.build()
        del self.files['start.cmd']
        with self.assertRaisesRegex(ValueError, 'MISSING_CUSTOMER_COMPONENT'):
            self.build()
        self.files['start.cmd'] = b'ok'
        self.files[customer.package.SPEC] = b'start.cmd\n'
        with self.assertRaisesRegex(ValueError, 'CHECK_CUSTOMER_FILE_INVENTORY'):
            self.build()
        self.assertFalse(self.output.exists())

    def test_no_replacement(self):
        for path in (self.output, self.output.with_suffix('.zip.partial')):
            path.write_bytes(b'prior')
            with self.assertRaisesRegex(ValueError, 'OUTPUT_ALREADY_EXISTS'):
                self.build()
            self.assertEqual(path.read_bytes(), b'prior')
            path.unlink()

    @unittest.skipUnless(shutil.which('powershell') or shutil.which('pwsh'), 'PowerShell required')
    def test_updater_stops_before_download(self):
        pwsh = shutil.which('powershell') or shutil.which('pwsh')
        shutil.copyfile(ROOT / 'update.ps1', self.folder / 'update.ps1')
        script = """
$ErrorActionPreference = 'Stop'
function Invoke-WebRequest { throw 'unexpected download' }
function Invoke-RestMethod { throw 'unexpected request' }
function Test-Blocked {
    param([hashtable]$Options)
    try { & (Join-Path $PWD 'update.ps1') @Options }
    catch { if ($_.Exception.Message -like 'TPM *') { return }; throw }
    throw 'unexpected success'
}
Test-Blocked @{}
New-Item -ItemType Directory -Path 'console/backup' | Out-Null
New-Item -ItemType File -Path 'console/backup/company-id.txt' | Out-Null
Test-Blocked @{Repo='example/repo';Ref='fixture'}
"""
        subprocess.run([pwsh, '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                        '-Command', script], cwd=self.folder, check=True, capture_output=True, timeout=15)


if __name__ == '__main__':
    unittest.main()
