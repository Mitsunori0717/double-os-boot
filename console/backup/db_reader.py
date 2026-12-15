"""Isolated, hash-pinned read-only Btrfs reader. Never install system-wide."""
from contextlib import contextmanager
from io import BytesIO
import hashlib
from pathlib import Path
import sys
import tempfile
from urllib.request import urlopen
from zipfile import ZipFile

from disk_io import require

# Official pure Python wheels. Keep licenses with the cached distribution.
WHEELS = {
    'dissect_btrfs-1.10-py3-none-any.whl': (
        'a8/24/717afae59efd76fb85d882af52eeea827207776dd8bfdcd24916a0de5288',
        '22569fba43c1740aa998544998beee09b599ff95f45d4fe3e05a47fac689d938'),
    'dissect_util-3.24-py3-none-any.whl': (
        'f6/b0/497528520d16c9c3040a6d275a8605812d9166002b3361bbe365831c03ec',
        '031f91d7523818a3aced4d17594996bcc39bc4d93ffacc0b15a7b718c9b437cb'),
    'dissect_cstruct-4.7-py3-none-any.whl': (
        '37/1c/dc626b1b0e477546c8e80d8cb028442ef4602af276c405f7a5ccc85b0b5a',
        '0427621ce67baa3106df2dc63a320d0a7f5c2da88ba3faf2ef5886a1a6b458fd'),
}


@contextmanager
def open_reader(home, *, install=False):
    directory = Path(home) / 'db-tools'
    if install:
        directory.mkdir(exist_ok=True)
    require(directory.is_dir(), 'D > 1: prepare the database reader first')
    with tempfile.TemporaryDirectory(dir=home) as tmp:
        for name, (parent, checksum) in WHEELS.items():
            wheel = directory / name
            if not wheel.exists() and install:
                url = f'https://files.pythonhosted.org/packages/{parent}/{name}'
                with urlopen(url, timeout=45) as response:
                    content = response.read(2 ** 20)
                require(hashlib.sha256(content).hexdigest() == checksum, 'Download mismatch: ' + name)
                with wheel.open('xb') as out:
                    out.write(content)
            with wheel.open('rb') as source:
                content = source.read(2 ** 20)
                require(not source.read(1) and hashlib.sha256(content).hexdigest() == checksum,
                        'Reader digest mismatch: ' + name)
            with ZipFile(BytesIO(content)) as archive:
                for entry in archive.namelist():
                    if entry.startswith('dissect/') and entry.endswith('.py'):
                        archive.extract(entry, tmp)
        # Supply a regular package, avoiding namespace resolution from other installations.
        (Path(tmp) / 'dissect' / '__init__.py').touch()
        sys.path.insert(0, tmp)
        try:
            from dissect.btrfs import Btrfs
            yield Btrfs
        finally:
            sys.path.remove(tmp)
