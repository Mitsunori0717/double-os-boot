"""Build the Edge Box customer ZIP from committed sources and a verified public key."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'dev/tools'))
import package
from package import require

# Both the release inventory and this narrower list must authorize each file.
# The standard edition's exports and the company's offline tools stay out.
RUNTIME = {name for name in package.REQUIRED
           if name.startswith(('setup/', 'console/')) and '/tests/' not in name
           and not name.startswith('console/backup/')}
# setup/99-remove-setup.cmd verifies console/README.md before cleanup.
RUNTIME.update(('start.cmd', 'console/README.md'))
RUNTIME.update('console/backup/' + name for name in (
    'README.md', 'console.ps1', 'edge-backup.ps1', 'customer-tpm.ps1', 'customer_keys.py',
    'recovery.ps1', 'portable.ps1', 'schedule.ps1', 'spare.psm1', 'vm-guard.psm1',
    'repository.py', 'capacity.py', 'disk_io.py', 'image_stream.py', 'btrfs_blocks.py',
    'ext_blocks.py', 'xfs_blocks.py', 'db_archive.py', 'db_btrfs.py', 'db_reader.py',
))


def public_files(public, company_id):
    def unique(pairs):
        require(len(dict(pairs)) == len(pairs), 'DUPLICATE_PUBLIC_KEY_FIELD')
        return dict(pairs)

    package.local_regular(public)
    with public.open('rb') as stream:
        raw = stream.read(4097)
    require(len(raw) <= 4096, 'PUBLIC_KEY_TOO_LARGE')
    key = json.loads(raw.decode('utf-8-sig'), object_pairs_hook=unique)
    require(isinstance(key, dict) and set(key) == {'n', 'e'}
            and type(key['e']) is int and key['e'] == 65537
            and isinstance(key['n'], str) and re.fullmatch('[89a-f][0-9a-f]{766}[13579bdf]', key['n']),
            'EXPECTED_RSA3072_PUBLIC_KEY')
    require(hashlib.sha256(bytes.fromhex(key['n'])).hexdigest() == company_id, 'WRONG_COMPANY_ID')
    return {
        'console/backup/company-public.json': (json.dumps(key, sort_keys=True, separators=(',', ':')) + '\n').encode('ascii'),
        'console/backup/company-id.txt': (company_id + '\n').encode('ascii'),
    }


def committed_sources():
    # Never copy settings, private keys, or edited local code from the build PC.
    commit = subprocess.check_output(['git', 'rev-parse', '--verify', 'HEAD'], cwd=ROOT).decode('ascii').strip()
    expected = RUNTIME | {package.SPEC}
    archive = subprocess.check_output(['git', 'archive', '--format=tar', commit, '--', *sorted(expected)], cwd=ROOT)
    sources = {}
    with tarfile.open(fileobj=io.BytesIO(archive), mode='r:') as tar:
        for entry in tar:
            if entry.isdir():
                continue
            require(entry.isfile() and entry.name in expected and entry.name not in sources
                    and entry.size <= package.MAX_FILE_SIZE, 'UNEXPECTED_GIT_ENTRY')
            package.source_name(entry.name)
            sources[entry.name] = tar.extractfile(entry).read()
    require(set(sources) == expected, 'MISSING_CUSTOMER_COMPONENT')
    spec = sources.pop(package.SPEC).decode('utf-8-sig')
    names = [s.strip() for s in spec.splitlines() if s.strip() and not s.lstrip().startswith('#')]
    require(len(names) == len({n.casefold() for n in names}) and RUNTIME <= set(names),
            'CHECK_CUSTOMER_FILE_INVENTORY')
    return commit, sources


def build(public, company_id, output):
    public, output = Path(public).absolute(), Path(output).absolute()
    require(output.suffix.lower() == '.zip' and output.parent.is_dir(), 'NEW_ZIP_PATH_REQUIRED')
    partial = Path(str(output) + '.partial')
    for path in (partial, output, *output.parents):
        require(not path.is_symlink() and not (path.exists() and
                getattr(path.lstat(), 'st_file_attributes', 0) & 0x400), 'REPARSE_POINT_FORBIDDEN')
    require(not output.exists() and not partial.exists(), 'OUTPUT_ALREADY_EXISTS')
    public_data = public_files(public, company_id)
    commit, sources = committed_sources()
    sources.update(public_data)
    require(sum(map(len, sources.values())) <= package.MAX_TOTAL_SIZE, 'PACKAGE_TOTAL_SIZE_EXCEEDED')
    with partial.open('xb') as stream:
        with zipfile.ZipFile(stream, 'w') as archive:
            for name, data in sorted(sources.items()):
                archive.writestr(zipfile.ZipInfo(name), data, compress_type=zipfile.ZIP_DEFLATED)
        stream.flush()
        os.fsync(stream.fileno())
    with zipfile.ZipFile(partial) as archive:
        require(archive.namelist() == sorted(sources) and
                all(archive.read(n) == data for n, data in sources.items()), 'ZIP_VERIFICATION_FAILED')
    digest = hashlib.sha256(partial.read_bytes()).hexdigest()
    os.link(partial, output)  # Publish only after verification, without replacing an existing file.
    partial.unlink()
    return dict(files=len(sources), sha256=digest, company_id=company_id, commit=commit)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--public', required=True, help='Company RSA public JSON')
    parser.add_argument('--company-id', required=True, help='Independently confirmed modulus SHA-256')
    parser.add_argument('--output', required=True, help='New ZIP file on a disk supporting hard links')
    args = parser.parse_args()
    try:
        print(json.dumps(build(args.public, args.company_id, args.output)))
        return 0
    except (OSError, ValueError, subprocess.CalledProcessError, tarfile.TarError, zipfile.BadZipFile,
            RecursionError) as exc:
        print('Build failed:', exc, file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
