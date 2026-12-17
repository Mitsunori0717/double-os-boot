"""Offline Edge Box recovery, for the company key custodian only.

Run on a trusted workstation in a private directory. Verify the replacement
TPM's public-key fingerprint independently, never solely from the request.
This tool cannot establish the provenance of the supplied public key.
"""
import argparse
import base64
import getpass
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import sys
import warnings

from cryptography.exceptions import UnsupportedAlgorithm
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa


OAEP = padding.OAEP(mgf=padding.MGF1(hashes.SHA256()), algorithm=hashes.SHA256(), label=None)
REQUEST_FIELDS = {'version', 'repository_id', 'company_id', 'company_wrap', 'binding', 'target', 'key_name'}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def passphrase(confirm):
    require(sys.stdin is sys.__stdin__ and sys.stdin.isatty() and sys.stderr.isatty(),
            'Interactive terminal required')
    with warnings.catch_warnings():
        warnings.simplefilter('error', getpass.GetPassWarning)
        value = getpass.getpass('Company private key passphrase: ')
        encoded = value.encode('utf-8')
        require(len(value.strip()) >= 16 and len(encoded) <= 256, 'Invalid passphrase length')
        if confirm:
            require(getpass.getpass('Confirm passphrase: ') == value, 'Passphrase mismatch')
    return encoded


def read_small(path):
    require(path.is_file() and not path.is_symlink(), 'Expected a regular file')
    with path.open('rb') as f:
        data = f.read(16385)
    require(len(data) <= 16384, 'File too large')
    return data


def write_new(path, data):
    # Private directory ACLs are also required on Windows.
    flags = os.O_WRONLY | os.O_EXCL | os.O_CREAT | getattr(os, 'O_BINARY', 0)
    with os.fdopen(os.open(path, flags, 0o600), 'wb') as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())


def write_json(path, data):
    write_new(path, (json.dumps(data, sort_keys=True, indent=2) + '\n').encode('ascii'))


def fingerprint(modulus):
    return hashlib.sha256(bytes.fromhex(modulus)).hexdigest()


def generate(private, public):
    require(private.resolve() != public.resolve() and not public.exists() and not private.exists(),
            'Choose two new files')
    password = passphrase(confirm=True)
    key = rsa.generate_private_key(public_exponent=65537, key_size=3072)
    pem = key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                            serialization.BestAvailableEncryption(password))
    numbers = key.public_key().public_numbers()
    modulus = format(numbers.n, 'x')
    write_new(private, pem)
    write_json(public, {'n': modulus, 'e': numbers.e})
    print('Company key SHA-256:', fingerprint(modulus))


def unique_fields(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), 'Duplicate JSON field')
    return obj


def read_request(path, target_id, repository_id):
    req = json.loads(read_small(path).decode('utf-8-sig'), object_pairs_hook=unique_fields)
    require(isinstance(req, dict) and req.keys() == REQUEST_FIELDS and
            type(req['version']) is int and req['version'] == 1, 'Invalid request')
    for field in ('repository_id', 'company_id', 'binding'):
        require(isinstance(req[field], str) and re.fullmatch('[0-9a-f]{64}', req[field]), 'Invalid ID')
    require(req['repository_id'] == repository_id, 'Wrong repository ID')
    require(isinstance(req['key_name'], str) and re.fullmatch('EdgeBox-[0-9a-f]{32}', req['key_name']),
            'Invalid key name')
    target = req['target']
    require(isinstance(target, dict) and target.keys() == {'n', 'e'} and
            type(target['e']) is int and target['e'] == 65537 and isinstance(target['n'], str) and
            re.fullmatch('[89a-f][0-9a-f]{510}[13579bdf]', target['n']), 'Invalid target key')
    require(fingerprint(target['n']) == target_id, 'Wrong target fingerprint')
    require(isinstance(req['company_wrap'], str) and
            re.fullmatch('[A-Za-z0-9+/]{512}', req['company_wrap']), 'Invalid ciphertext')
    return req


def rewrap(private, request, target_id, response, repository_id):
    req = read_request(request, target_id, repository_id)
    target = rsa.RSAPublicNumbers(65537, int(req['target']['n'], 16)).public_key()
    pem = read_small(private)
    require(pem.startswith(b'-----BEGIN ENCRYPTED PRIVATE KEY-----'), 'Encrypted PKCS8 required')
    key = serialization.load_pem_private_key(pem, passphrase(confirm=False))
    require(isinstance(key, rsa.RSAPrivateKey) and key.key_size == 3072, 'Invalid company key')
    numbers = key.public_key().public_numbers()
    require(numbers.e == 65537 and fingerprint(format(numbers.n, 'x')) == req['company_id'],
            'Wrong company key')
    ciphertext = base64.b64decode(req['company_wrap'], validate=True)
    secret = key.decrypt(ciphertext, OAEP)
    require(len(secret) == 32, 'Invalid secret length')
    # The new target cannot be bound at enrollment. Its key must be verified independently.
    data = (b'EdgeBox-TPM2-Company-v1\x00' + bytes.fromhex(repository_id)
            + bytes.fromhex(req['company_id']) + ciphertext)
    expected = hmac.new(secret, data, 'sha256').hexdigest()
    require(hmac.compare_digest(req['binding'], expected), 'Invalid repository binding')
    wrapped = target.encrypt(secret, OAEP)
    write_json(response, dict(req, device_wrap=base64.b64encode(wrapped).decode('ascii')))
    print('Recovery response for repository:', req['repository_id'])
    print('Target key SHA-256:', target_id)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    commands = parser.add_subparsers(required=True)
    gen = commands.add_parser('generate', allow_abbrev=False)
    gen.set_defaults(action=generate)
    gen.add_argument('--private', type=Path, required=True)
    gen.add_argument('--public', type=Path, required=True)
    recovery = commands.add_parser('rewrap', allow_abbrev=False)
    recovery.set_defaults(action=rewrap)
    recovery.add_argument('--private', type=Path, required=True)
    recovery.add_argument('--request', type=Path, required=True)
    recovery.add_argument('--target-id', required=True, help='Independently verified TPM modulus SHA-256')
    recovery.add_argument('--repository-id', required=True, help='Original repository ID from asset records')
    recovery.add_argument('--response', type=Path, required=True)
    args = vars(parser.parse_args(argv))
    action = args.pop('action')
    try:
        action(**args)
    except (OSError, EOFError, getpass.GetPassWarning, ValueError, TypeError, UnsupportedAlgorithm,
            RecursionError):
        print('Recovery operation failed. Check paths, permissions, passphrase, key and request.',
              file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
