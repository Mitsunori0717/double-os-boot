"""Customer key policy and recovery state. Only disposable software keys in tests."""
import base64
from contextlib import redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / 'console/backup'), str(HERE.parent / 'tools'), str(HERE)]
import customer_keys as keys
import repository
from test_restic_pipeline import simulated_tpm, TEST_PASSWORD
try:
    import company_recovery
except ModuleNotFoundError as exc:
    if exc.name != 'cryptography':
        raise
    raise unittest.SkipTest('Company workstation cryptography dependency unavailable') from exc


class CustomerKeyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.base = Path(tmp.name).resolve()
        cls.private = cls.base / 'offline.pem'
        pub = cls.base / 'company-public.json'
        with patch.object(company_recovery, 'passphrase', return_value=TEST_PASSWORD), redirect_stdout(io.StringIO()):
            company_recovery.generate(cls.private, pub)
        (cls.base / 'company-id.txt').write_text(keys.fingerprint(keys.read(pub)))
        cls.pin = patch.object(keys, 'BASE', cls.base)
        cls.pin.start()
        cls.addClassCleanup(cls.pin.stop)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.home = self.root / 'EdgeBoxCustomerBackup'
        self.config = self.home / 'config.json'
        self.repo = self.root / 'repository'
        self.location = self.repo / keys.ENVELOPE
        self.rid = '1' * 64
        (self.home / 'tool').mkdir(parents=True)
        (self.home / 'tool' / repository.BINARY).write_bytes(b'test')
        self.other = self.root / 'other'
        self.other.mkdir()
        for obj in (patch.dict(os.environ, LOCALAPPDATA=str(self.root), EDGEBOX_TEST_TPM=str(self.root),
                               RESTIC_PASSWORD='ignore', RESTIC_PASSWORD_COMMAND='ignore',
                               RESTIC_PASSWORD_FILE='ignore'),
                    patch.object(repository, 'BINARY_HASH', hashlib.sha256(b'test').hexdigest()),
                    patch.object(keys, 'tpm', simulated_tpm),
                    patch.object(repository.Repository, 'run', side_effect=self.run_restic)):
            obj.start()
            self.addCleanup(obj.stop)

    def run_restic(self, *args):
        if args[0] == 'init':
            self.repo.mkdir()
        else:
            self.assertEqual(args, ('cat', 'config'))
            return json.dumps(dict(version=2, id=self.rid)).encode()

    def init(self):
        return repository.Repository(self.config, (str(self.repo), 'Full'))

    def request(self):
        return repository.Repository(self.config, recover=('request', str(self.repo))).result

    def test_customer_envelope_and_same_tpm(self):
        src = self.init()
        self.assertFalse(any(k.startswith('RESTIC_PASSWORD') for k in src.env))
        secret = src._password().strip()
        self.assertEqual(len(base64.b64decode(secret, validate=True)), 32)
        for path in (self.config, self.location):
            self.assertNotIn(secret, path.read_bytes())
        self.assertEqual(repository.Repository(self.config)._password().strip(), secret)
        self.assertTrue(self.request()['reopened'])
        self.assertEqual(keys.read(self.config)['Mode'], 'Full')
        self.assertFalse((self.home / 'repository.key').exists())
        with self.assertRaises(ValueError):
            self.init()

    def test_no_transfer_or_plaintext_fallback(self):
        self.init()
        initial = self.config.read_bytes()
        with patch.dict(os.environ, EDGEBOX_TEST_TPM=str(self.other)), self.assertRaises(keys.TpmError):
            repository.Repository(self.config)
        self.assertEqual(self.config.read_bytes(), initial)
        for change in ({'KeyProtection': None}, {'FolderImage': {}}, {'RepositoryId': 'f' * 64}):
            repository.save(self.config, dict(json.loads(initial), **change))
            with self.assertRaises(ValueError):
                repository.Repository(self.config)
        self.config.write_bytes(initial)
        (self.home / 'repository.key').write_text('fake')
        with self.assertRaises(ValueError):
            repository.Repository(self.config)

    def test_reject_corrupt_key_envelope(self):
        self.init()
        meta = keys.read(self.location)
        for field, bad in (('version', True), ('extra', ''), ('target', dict(meta['target'], e=3)),
                           ('key_name', 'path'), ('binding', '0' * 64), ('company_id', '0' * 64),
                           ('company_wrap', 'A' * 512), ('device_wrap', 'A' * 342 + '==')):
            with self.subTest(field=field), self.assertRaises(ValueError):
                keys.unlock(dict(meta, **{field: bad}))
        self.location.write_text('{"version":1,"version":1}')
        with self.assertRaises(ValueError):
            repository.Repository(self.config)

    def test_no_fallback_if_unprovisioned_or_tpm_unavailable(self):
        with patch.object(keys, 'BASE', self.root), self.assertRaises(ValueError):
            self.init()
        with patch.object(keys, 'tpm', side_effect=keys.TpmError), self.assertRaises(keys.TpmError):
            self.init()
        self.assertFalse(self.config.exists())
        self.assertFalse(self.repo.exists())

    def test_response_must_match_latest_request_tpm_and_real_repository(self):
        src = self.init()
        before = self.config.read_bytes()
        os.environ['EDGEBOX_TEST_TPM'] = str(self.other)
        def approve(filename):
            result = self.request()
            response = self.root / filename
            with patch.object(company_recovery, 'passphrase', return_value=TEST_PASSWORD), redirect_stdout(io.StringIO()):
                company_recovery.rewrap(self.private, Path(result['request']), result['target_id'], response, self.rid)
            return response

        def apply_response(path):
            return repository.Repository(self.config, recover=('apply', str(path)))

        obsolete = approve('first.json')
        current = approve('second.json')
        with self.assertRaises(ValueError):
            apply_response(obsolete)
        with patch.dict(os.environ, EDGEBOX_TEST_TPM=str(self.root)), self.assertRaises(keys.TpmError):
            apply_response(current)
        with patch.object(self, 'rid', '2' * 64), self.assertRaises(ValueError):
            apply_response(current)
        self.assertEqual(self.config.read_bytes(), before)
        apply_response(current)
        self.assertEqual(repository.Repository(self.config)._password(), src._password())
        self.assertEqual(keys.read(self.config)['Mode'], 'Full')
        with self.assertRaises(ValueError):
            apply_response(current)
