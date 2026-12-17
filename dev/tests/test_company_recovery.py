"""Exercise the company-only CLI with disposable test keys and no TPM."""
import base64
import contextlib
import hashlib
import hmac
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
try:
    import company_recovery as tool
except ModuleNotFoundError as exc:
    if exc.name != 'cryptography':
        raise
    raise unittest.SkipTest('Company workstation cryptography dependency unavailable') from exc

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

PASSWORD = b'ephemeral-test-passphrase'
OAEP = padding.OAEP(mgf=padding.MGF1(hashes.SHA256()), algorithm=hashes.SHA256(), label=None)


def key_id(key):
    return hashlib.sha256(bytes.fromhex(key['n'])).hexdigest()


class RecoveryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        root = Path(temp.name)
        cls.private = root / 'test.pem'
        cls.public = root / 'test.json'
        cls.out = io.StringIO()
        with patch.object(tool, 'passphrase', return_value=PASSWORD), contextlib.redirect_stdout(cls.out):
            cls.result = tool.main(['generate', '--private', str(cls.private), '--public', str(cls.public)])
        cls.company = json.loads(cls.public.read_text())
        cls.pub = rsa.RSAPublicNumbers(65537, int(cls.company['n'], 16)).public_key()
        cls.tpm = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        cls.target = {'n': format(cls.tpm.public_key().public_numbers().n, 'x'), 'e': 65537}

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.request = Path(temp.name) / 'request.json'
        self.response = Path(temp.name) / 'response.json'
        self.secret = os.urandom(32)
        self.req = dict(version=1, repository_id='f' * 64, company_id=key_id(self.company),
                        target=self.target, key_name='EdgeBox-' + 'a' * 32,
                        company_wrap=base64.b64encode(self.pub.encrypt(self.secret, OAEP)).decode())
        self.req['binding'] = hmac.digest(
            self.secret, b'EdgeBox-TPM2-Company-v1\x00' + bytes.fromhex(self.req['repository_id'])
            + bytes.fromhex(self.req['company_id']) + base64.b64decode(self.req['company_wrap']),
            'sha256').hex()
        self.request.write_text(json.dumps(self.req))
        self.argv = ['rewrap', '--private', str(self.private), '--request', str(self.request),
                     '--response', str(self.response), '--target-id', key_id(self.target),
                     '--repository-id', self.req['repository_id']]

    def test_encrypted_private_public_only_and_no_overwrite(self):
        self.assertEqual(self.result, 0)
        pem = self.private.read_bytes()
        self.assertTrue(pem.startswith(b'-----BEGIN ENCRYPTED PRIVATE KEY-----'))
        self.assertEqual(set(self.company), {'n', 'e'})
        self.assertEqual(self.company['e'], 65537)
        self.assertEqual(self.pub.key_size, 3072)
        self.assertIn(key_id(self.company), self.out.getvalue())
        self.assertNotIn(PASSWORD.decode(), self.out.getvalue())
        if os.name != 'nt':
            self.assertEqual(self.private.stat().st_mode & 0o077, 0)
        with self.assertRaises(TypeError):
            serialization.load_pem_private_key(pem, password=None)
        for pair in [(self.private, self.response), (self.response, self.public), (self.response, self.response)]:
            with self.assertRaises(ValueError):
                tool.generate(*pair)
        self.assertFalse(self.response.exists())
        self.assertEqual(self.private.read_bytes(), pem)

    def test_rewrap_and_no_overwrite(self):
        log = io.StringIO()
        with patch.object(tool, 'passphrase', return_value=PASSWORD), \
                contextlib.redirect_stdout(log), contextlib.redirect_stderr(log):
            self.assertEqual(tool.main(self.argv), 0)
            result = self.response.read_text()
            self.assertNotEqual(tool.main(self.argv), 0)
            self.assertEqual(self.response.read_text(), result)
        data = json.loads(result)
        device_wrap = base64.b64decode(data.pop('device_wrap'), validate=True)
        self.assertEqual(data, self.req)
        self.assertEqual(self.tpm.decrypt(device_wrap, OAEP), self.secret)
        for sensitive in (self.secret.hex(), base64.b64encode(self.secret).decode(), PASSWORD.decode(), 'PRIVATE KEY'):
            self.assertNotIn(sensitive, log.getvalue() + result)

    def test_bad_requests_rejected_before_prompt(self):
        invalid = [dict(self.req, **changes) for changes in (
            dict(extra=True), dict(version=True), dict(repository_id='bad'), dict(key_name='other'),
            dict(binding='!'), dict(repository_id='a' * 64),
            dict(company_id='a' * 63), dict(company_wrap='@' * 512), dict(company_wrap='AAAA'),
            dict(target=dict(self.target, e=3)), dict(target=dict(self.target, d='private')),
            dict(target=dict(self.target, n='0' * 512)), dict(target=self.company))]
        texts = [json.dumps(item) for item in invalid] + [
            '{"version":1,' + json.dumps(self.req)[1:], ' ' * 16385, '[]', '{']
        with patch.object(tool, 'passphrase') as prompt:
            with self.assertRaises(ValueError):
                tool.rewrap(self.private, self.request, '0' * 64, self.response, self.req['repository_id'])
            for index, text in enumerate(texts):
                self.request.write_text(text)
                with self.subTest(index=index), self.assertRaises(ValueError):
                    tool.rewrap(self.private, self.request, key_id(self.target), self.response,
                                self.req['repository_id'])
            prompt.assert_not_called()
        self.assertFalse(self.response.exists())

    def test_wrong_passphrase_key_ciphertext_and_secret_length(self):
        short = base64.b64encode(self.pub.encrypt(self.secret[:-1], OAEP)).decode()
        for password, changes in [(PASSWORD + b'!', {}), (PASSWORD, dict(company_id='0' * 64)),
                                  (PASSWORD, dict(company_wrap='A' * 512)), (PASSWORD, dict(company_wrap=short))]:
            self.request.write_text(json.dumps(dict(self.req, **changes)))
            with patch.object(tool, 'passphrase', return_value=password), self.assertRaises(ValueError):
                tool.rewrap(self.private, self.request, key_id(self.target), self.response,
                            self.req['repository_id'])
            self.assertFalse(self.response.exists())

    def test_reject_relabelled_or_replaced_repository(self):
        replacement = base64.b64encode(self.pub.encrypt(os.urandom(32), OAEP)).decode()
        for change in (dict(binding='0' * 64), dict(repository_id='c' * 64), dict(company_wrap=replacement)):
            req = dict(self.req, **change)
            self.request.write_text(json.dumps(req))
            with patch.object(tool, 'passphrase', return_value=PASSWORD), \
                    self.assertRaisesRegex(ValueError, 'binding'):
                tool.rewrap(self.private, self.request, key_id(self.target), self.response,
                            req['repository_id'])
            self.assertFalse(self.response.exists())

    def test_passphrase_requires_terminal_and_confirmation(self):
        with patch.object(sys, 'stdin', io.StringIO()), self.assertRaises(ValueError):
            tool.passphrase(False)
        tty = Mock()
        tty.isatty.return_value = True
        with patch.multiple(sys, stdin=tty, __stdin__=tty, stderr=tty):
            for weak in ('short', ' ' * 20, 'a' * 257):
                with patch('getpass.getpass', return_value=weak), self.assertRaises(ValueError):
                    tool.passphrase(True)
            with patch('getpass.getpass', side_effect=[PASSWORD.decode(), 'wrong']), self.assertRaises(ValueError):
                tool.passphrase(True)
            with patch('getpass.getpass', return_value=PASSWORD.decode()):
                self.assertEqual(tool.passphrase(True), PASSWORD)


if __name__ == '__main__':
    unittest.main()
