@echo off
rem = r"""
setlocal DisableDelayedExpansion
title Edge Box - Recovery menu 2 update
cd /d "%SystemRoot%\System32" || exit /b 1
echo Edge Box - Offline update for restore menu 2 and 3.
echo Close restore.cmd and setup before continuing. No EdgeBox or physical disk operations.
python.exe -I -B -X utf8 -x "%~f0"
set "result=%errorlevel%"
if not "%result%"=="0" echo STOP. Do not restore. Check the message above.
if "%result%"=="0" echo OK. Reopen restore.cmd and select 2 to check the SSD.
pause
exit /b %result%
"""
# Offline update for the six backup sources shipped in PRs 120 to 125.
# Python -x skips the first batch line. Only known input/output hashes are accepted.
import hashlib
import os
from pathlib import Path
import stat
import sys
import tempfile
import uuid

ROOT = Path(r'C:\double-os-boot')


def regular_path(path):
    while path != path.parent:
        if path.lstat().st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT:
            raise ValueError(f'Unexpected link: {path}')
        path = path.parent


def digest(text):
    return hashlib.sha256(text.encode('utf-8')).hexdigest()


def update_data(name, raw):
    text = raw.decode('utf-8').replace('\r\n', '\n')
    before, after, edits = PATCHES[name]
    if digest(text) == after:
        return raw
    if digest(text) != before:
        raise ValueError(f'Unknown version or local changes: {name}. No update applied.')
    lines = text.splitlines(keepends=True)
    for start, end, inserted in edits:
        lines[start:end] = inserted.splitlines(keepends=True)
    result = ''.join(lines)
    if digest(result) != after:
        raise ValueError(f'Update data did not verify: {name}')
    if b'\r\n' in raw:
        result = result.replace('\n', '\r\n')
    return result.encode('utf-8')


def replace(path, expected, data):
    temp = path.with_name('.edge-' + uuid.uuid4().hex + '.tmp')
    with temp.open('xb') as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    try:
        regular_path(path)
        if path.read_bytes() != expected:
            raise ValueError(f'File changed during update: {path}')
        os.replace(temp, path)
    finally:
        temp.unlink(missing_ok=True)


def install():
    changes = {}
    for name in PATCHES:
        path = ROOT / 'console' / 'backup' / name
        regular_path(path)
        raw = path.read_bytes()
        updated = update_data(name, raw)
        if updated != raw:
            changes[path] = raw, updated
    if not changes:
        print('Already installed.')
        return
    base = Path(os.environ['LOCALAPPDATA']) / 'EdgeBoxRestoreUpdate'
    base.mkdir(exist_ok=True)
    regular_path(base)
    backup = Path(tempfile.mkdtemp(prefix='Before-Empty-MBR-', dir=base))
    for path, (raw, _) in changes.items():
        with (backup / path.name).open('xb') as f:
            f.write(raw)
    print('Original scripts:', backup)
    installed = []
    try:
        for path, (raw, updated) in changes.items():
            replace(path, raw, updated)
            installed.append(path)
        for name, (_, expected, _) in PATCHES.items():
            text = (ROOT / 'console' / 'backup' / name).read_text(encoding='utf-8')
            if digest(text) != expected:
                raise ValueError(f'Final verification failed: {name}')
    except BaseException:
        for path in reversed(installed):
            raw, updated = changes[path]
            try:
                replace(path, updated, raw)
            except Exception as exc:
                print('Rollback failed:', path.name, exc)
        raise
    print('Updated and verified', len(changes), 'files.')


def main():
    if sys.version_info < (3, 11) or sys.maxsize <= 2**32:
        raise ValueError('64-bit Python 3.11 or later required.')
    lock = ROOT / 'setup' / 'setup.lock'
    regular_path(lock.parent)
    if os.path.lexists(lock):
        regular_path(lock)
    with lock.open('a+b'):
        install()


# Each entry is the original hash, updated hash and edits in reverse line order.
PATCHES = {
    'disk_io.py': (
        '6cd645fa73e4d81d4de5210610e6f298d33dccb8c7ffcb25a9da0d0db96999a6',
        'ddacd788e020e8c5686f10daf544b02c64218899d31b71d85ee8bc7bb09f9a59', [
            (65, 65, "\n    def _check_spare(self, disk):\n        status = self._ioctl(0x700f0)\n        require(len(status) >= 16, '\u5fa9\u5143\u5148 SSD \u306e\u72b6\u614b\u3092\u53d6\u5f97\u3067\u304d\u307e\u305b\u3093\u3002')\n        version, _, attrs = struct.unpack_from('<IIQ', status)\n        require(version >= 16 and attrs & 3 == 1,\n                '\u5fa9\u5143\u5148 SSD \u304c\u30aa\u30d5\u30e9\u30a4\u30f3\u304b\u3064\u66f8\u304d\u8fbc\u307f\u53ef\u80fd\u306a\u72b6\u614b\u3067\u306f\u3042\u308a\u307e\u305b\u3093\u3002')\n        desc = self._ioctl(0x2d1400, bytes(12))\n        require(len(desc) >= 36, '\u5fa9\u5143\u5148 SSD \u306e\u6a5f\u5668\u60c5\u5831\u3092\u53d6\u5f97\u3067\u304d\u307e\u305b\u3093\u3002')\n        pos = struct.unpack_from('<I', desc, 24)[0]\n        require(36 <= pos < len(desc), '\u5fa9\u5143\u5148 SSD \u306e\u30b7\u30ea\u30a2\u30eb\u756a\u53f7\u3092\u53d6\u5f97\u3067\u304d\u307e\u305b\u3093\u3002')\n        serial = desc[pos:].split(b'\\0', 1)[0].strip()\n        require(serial and serial.isascii() and serial.decode('ascii') == disk['SerialNumber'].strip(),\n                '\u5fa9\u5143\u5148 SSD \u306e\u30b7\u30ea\u30a2\u30eb\u756a\u53f7\u304c\u9078\u629e\u6642\u3068\u4e00\u81f4\u3057\u307e\u305b\u3093\u3002')\n\n        # The only exception to two all-zero boundaries is an explicitly\n        # selected empty MBR with its original disk signature and 55 AA marker.\n        require(self.size >= 2 * MiB, '\u5fa9\u5143\u5148 SSD \u306e\u5148\u982d\u30fb\u672b\u5c3e\u3092\u500b\u5225\u306b\u78ba\u8a8d\u3067\u304d\u307e\u305b\u3093\u3002')\n        first = self.read(0, MiB)\n        if 'MbrSignature' in disk:\n            require(first[:440] == bytes(440), 'MBR \u306e\u8d77\u52d5\u30b3\u30fc\u30c9\u9818\u57df\u306b\u30c7\u30fc\u30bf\u304c\u3042\u308a\u307e\u3059\u3002')\n            require(first[440:444] == struct.pack('<I', disk['MbrSignature']),\n                    'MBR \u30c7\u30a3\u30b9\u30af\u7f72\u540d\u304c\u9078\u629e\u6642\u3068\u4e00\u81f4\u3057\u307e\u305b\u3093\u3002')\n            require(first[444:510] == bytes(66) and first[510:512] == b'\\x55\\xaa',\n                    'MBR \u306e\u4e88\u7d04\u9818\u57df\u30fb\u30d1\u30fc\u30c6\u30a3\u30b7\u30e7\u30f3\u8868\u307e\u305f\u306f\u672b\u5c3e\u306e\u8b58\u5225\u5b50\u304c\u7a7a\u306e MBR \u3068\u4e00\u81f4\u3057\u307e\u305b\u3093\u3002')\n            require(first[512:] == bytes(MiB - 512), 'MBR \u306b\u7d9a\u304f\u5148\u982d 1 MiB \u5185\u306b\u30c7\u30fc\u30bf\u304c\u3042\u308a\u307e\u3059\u3002')\n        else:\n            require(first == bytes(MiB), '\u672a\u521d\u671f\u5316 SSD \u306e\u5148\u982d 1 MiB \u306b\u30c7\u30fc\u30bf\u304c\u3042\u308a\u307e\u3059\u3002')\n        require(self.read(self.size - MiB, MiB) == bytes(MiB),\n                '\u5fa9\u5143\u5148 SSD \u306e\u672b\u5c3e 1 MiB \u304c\u7a7a\u3067\u3042\u308b\u3053\u3068\u3092\u78ba\u8a8d\u3067\u304d\u307e\u305b\u3093\u3002')\n"),
            (51, 62, '                self._check_spare(disk)\n'),
            (46, 49, "            require(len(length) >= 8 and len(index) >= 8 and len(geom) >= 24\n                    and struct.unpack_from('<Q', length)[0] == self.size\n                    and struct.unpack_from('<I', index, 4)[0] == number\n                    and struct.unpack_from('<I', geom, 20)[0] == self.sector,\n                    '\u30c7\u30a3\u30b9\u30af\u756a\u53f7\u30fb\u5bb9\u91cf\u30fb\u8ad6\u7406\u30bb\u30af\u30bf\u30fc\u30b5\u30a4\u30ba\u304c\u9078\u629e\u6642\u3068\u4e00\u81f4\u3057\u307e\u305b\u3093\u3002')\n"),
            (43, 45, '            length = self._ioctl(0x7405c)\n            index = self._ioctl(0x2d1080)\n'),
            (23, 26, "                and self.size > 0 and self.size % self.sector == 0,\n                '\u30c7\u30a3\u30b9\u30af\u756a\u53f7\u30fb\u5bb9\u91cf\u30fb\u8ad6\u7406\u30bb\u30af\u30bf\u30fc\u30b5\u30a4\u30ba\u3092\u78ba\u8a8d\u3067\u304d\u307e\u305b\u3093\u3002')\n"),
            (18, 18, "        if destination:\n            require(not shared, '\u5fa9\u5143\u5148 SSD \u306b\u306f\u6392\u4ed6\u30a2\u30af\u30bb\u30b9\u304c\u5fc5\u8981\u3067\u3059\u3002')\n            _require_spare(disk)\n"),
            (16, 16, 'def _require_spare(disk):\n    require(disk.get(\'IsOffline\') is True, \'\u5fa9\u5143\u5148 SSD \u304c\u30aa\u30d5\u30e9\u30a4\u30f3\u3067\u306f\u3042\u308a\u307e\u305b\u3093\u3002\')\n    if \'MbrSignature\' in disk:\n        signature = disk[\'MbrSignature\']\n        require(type(signature) is int and 0 < signature < 0xffffffff,\n                \'\u5fa9\u5143\u5148\u306e MBR \u30c7\u30a3\u30b9\u30af\u7f72\u540d\u304c\u4e0d\u6b63\u3067\u3059\u3002\')\n        require(all(type(disk.get(key)) is int for key in (\'Number\', \'Size\', \'LogicalSectorSize\')),\n                \'\u5fa9\u5143\u5148 SSD \u306e\u756a\u53f7\u30fb\u5bb9\u91cf\u30fb\u8ad6\u7406\u30bb\u30af\u30bf\u30fc\u30b5\u30a4\u30ba\u3092\u78ba\u8a8d\u3067\u304d\u307e\u305b\u3093\u3002\')\n    require(isinstance(disk.get(\'SerialNumber\'), str) and disk[\'SerialNumber\'].strip(),\n            \'\u5fa9\u5143\u5148 SSD \u306e\u30b7\u30ea\u30a2\u30eb\u756a\u53f7\u304c\u6307\u5b9a\u3055\u308c\u3066\u3044\u307e\u305b\u3093\u3002\')\n\n\ndef check_empty_mbr(disk: dict) -> bool:\n    """Preflight only. The exclusive destination handle repeats every check."""\n    require(\'MbrSignature\' in disk, \'\u5fa9\u5143\u5148\u306e MBR \u30c7\u30a3\u30b9\u30af\u7f72\u540d\u304c\u6307\u5b9a\u3055\u308c\u3066\u3044\u307e\u305b\u3093\u3002\')\n    _require_spare(disk)\n    with PhysicalDisk(dict(disk, DiskNumber=disk[\'Number\']), shared=True, destination=False) as drive:\n        drive._check_spare(disk)\n    return True\n\n\n'),
        ]),
    'repository.py': (
        'ae968d10c604b1d530468c7697a2d012cd859122a3c772d56739b6cfd12d8305',
        'e82f096426595d7f3029efe4c51565e7377d7a0ec1c817c3177bb0be9f3bd49f', [
            (383, 383, "        elif a == 'check-mbr':\n            print(json.dumps(store.check_mbr_candidate(opts.snapshot, environment('SPARE'))))\n"),
            (342, 343, "    require('FolderImage' not in store.cfg or a in ('verify', 'restore', 'fit-prepare', 'check-mbr'),\n            'Recovery folders are read-only')\n"),
            (326, 327, "                                       'list', 'verify', 'restore', 'check', 'fit-prepare', 'check-mbr'))\n"),
            (273, 273, "        if 'MbrSignature' in spare:\n            self._require_mbr_plan(sid, spare, expected)\n"),
            (255, 255, "    def check_mbr_candidate(self, sid, spare):\n        # Only a verified recovery-folder selection is eligible for the read-only probe.\n        from disk_io import check_empty_mbr\n        require('FolderImage' in self.cfg and snapshot_id(sid) == self.cfg['FolderImage']['snapshot']\n                and spare.get('Ready') is True and spare.get('IsOffline') is True\n                and spare.get('UniqueId', '').strip() and spare.get('SerialNumber', '').strip()\n                and 'MbrSignature' in spare, 'Invalid prepared MBR candidate')\n        require(check_empty_mbr(spare) is True, 'Empty MBR was not verified')\n        return dict(emptyMbr=True, number=spare['Number'], signature=spare['MbrSignature'])\n\n    def _require_mbr_plan(self, sid, spare, expected):\n        # The legacy spare and portable paths never create a step 04 write plan.\n        require('FolderImage' in self.cfg and spare.get('Ready') is True\n                and type(spare['MbrSignature']) is int and 0 < spare['MbrSignature'] < 0xffffffff,\n                'An empty MBR is supported only for the registered step 04 SSD')\n        plan = json.loads(read_json(self.home / 'prepared.json'))\n        local = plan['Local']\n        require(plan['Phase'] == 'writing' and plan['Snapshot'] == sid and plan['Digest'] == expected['digest']\n                and local['State'] == 'Off' and local['DiskNumber'] == spare['Number']\n                and local['UniqueId'] == spare['UniqueId'] and local['DriveId']\n                and uuid.UUID(local['VMId']).int != 0\n                and uuid.UUID(local['VMId']) != uuid.UUID(expected['header']['source']['VMId'])\n                and all(plan['Spare'][key] == spare[key] for key in\n                        ('Number', 'UniqueId', 'SerialNumber', 'LogicalSectorSize', 'Size', 'MbrSignature')),\n                'The step 04 disk or the confirmed MBR signature changed')\n\n"),
        ]),
    'spare.psm1': (
        '22f8bc3f56f8ad6173e02bf3de314494443e4413a4ccdc7058389df09c54f0ec',
        '51245a3129f9efe80da34e75ff016dd6cd31660265a84f2770b3f8df7b7cd093', [
            (159, 160, "        throw '\u69cb\u7bc9\u6642\u3068\u540c\u3058\u5c02\u7528 SSD \u3092\u78ba\u8a8d\u3067\u304d\u307e\u305b\u3093\u3002\u66f8\u304d\u8fbc\u307f\u524d\u306f\u5143\u3068\u540c\u3058\u8ad6\u7406\u30bb\u30af\u30bf\u30fc\u30b5\u30a4\u30ba\u306e\u5185\u8535 SSD\uff08\u672a\u521d\u671f\u5316 RAW \u307e\u305f\u306f\u30d1\u30fc\u30c6\u30a3\u30b7\u30e7\u30f3\u306e\u306a\u3044\u7a7a\u306e MBR\uff09\u3092\u30aa\u30d5\u30e9\u30a4\u30f3\u3067\u4f7f\u7528\u3057\u3066\u304f\u3060\u3055\u3044\u3002'\n"),
            (156, 157, '    $entry=Get-SpareInventory -Source $Source -NewHost -Prepared $Prepared -Restored:$Restored -BeforeRefresh:$BeforeRefresh -ExpectedSpare $ExpectedSpare\n'),
            (152, 153, '    param([Parameter(Mandatory)]$Source,[Parameter(Mandatory)]$Prepared,[switch]$Restored,[switch]$BeforeRefresh,$ExpectedSpare)\n'),
            (145, 145, '        if ($mbrSignature) { $candidate | Add-Member -NotePropertyName MbrSignature -NotePropertyValue $mbrSignature }\n'),
            (137, 138, "        } else {\n            if ($disk.NumberOfPartitions -ne 0 -or $attached.Count) { continue }\n            if ($disk.PartitionStyle -eq 'MBR' -and $registered -and $disk.IsOffline -and\n                $disk.Signature -is [uint32] -and $disk.Signature -gt 0 -and $disk.Signature -lt [uint32]::MaxValue) {\n                $mbrSignature=$disk.Signature\n            } elseif ($disk.PartitionStyle -ne 'RAW') { continue }\n            # Before Update-Disk Windows can still report the original layout.\n            # Never accept a transition between RAW and MBR or another signature.\n            if (($ExpectedSpare -or $Restored) -and [string]$ExpectedSpare.MbrSignature -cne [string]$mbrSignature) { continue }\n        }\n"),
            (128, 129, "        $mbrSignature=$null\n        if ($Restored -and (!$BeforeRefresh -or $disk.PartitionStyle -eq 'GPT')) {\n"),
            (118, 120, '            if (!$registered -or [int64]$disk.Size -le 0 -or\n'),
            (117, 117, '        $registered=$Prepared -and $NewHost -and $disk.Number -eq $Prepared.DiskNumber -and $id -ceq $Prepared.UniqueId\n'),
            (80, 81, "    param($Source, [switch]$Restored, [switch]$BeforeRefresh, [string]$TestId='', [switch]$NewHost, $Prepared, $ExpectedSpare)\n"),
        ]),
    'prepared.ps1': (
        'aececced5ac0a36a52cf7cd4953055a84cf51a78807b83642ebc29d4e3b4e6ac',
        'f0d5aa30ef06ba3a578e498049e1604964bc36f7d5dcc43192b8232af8975548', [
            (501, 501, "        if ($current.Disk.MbrSignature) {\n            Write-Host ('\u624b\u9806 04 \u306e SSD \u306f MBR \u521d\u671f\u5316\u6e08\u307f\u3067\u3059\u3002\u7f72\u540d 0x{0:X8}\u3001\u30d1\u30fc\u30c6\u30a3\u30b7\u30e7\u30f3 0 \u4ef6\u3002' -f $current.Disk.MbrSignature)\n            $null=Test-PreparedMbr $current.Disk\n            Write-Warning '\u5fa9\u5143\u3059\u308b\u3068 MBR \u3092\u542b\u3080 SSD \u5168\u4f53\u304c\u4e0a\u66f8\u304d\u3055\u308c\u307e\u3059\u3002\u30d1\u30fc\u30c6\u30a3\u30b7\u30e7\u30f3\u304c\u306a\u304f\u3066\u3082\u3001\u4ee5\u524d\u306e\u30c7\u30fc\u30bf\u304c\u6b8b\u3063\u3066\u3044\u308b\u53ef\u80fd\u6027\u304c\u3042\u308a\u307e\u3059\u3002'\n        }\n"),
            (305, 305, '    if ($current.Disk.MbrSignature) { $null=Test-PreparedMbr $current.Disk }\n'),
            (268, 268, "    if ([string]$done.spare.MbrSignature -cne [string]$Plan.Spare.MbrSignature) {\n        throw '\u5fa9\u5143\u8a18\u9332\u306e MBR \u7f72\u540d\u304c\u78ba\u8a8d\u6642\u306e\u8a08\u753b\u3068\u4e00\u81f4\u3057\u307e\u305b\u3093\u3002'\n    }\n"),
            (145, 146, "    $spare=Get-PreparedSpare -Source $Source -Prepared $identity -Restored:$restored -BeforeRefresh:($Stage -eq 'Written') -ExpectedSpare $Plan.Spare\n"),
            (18, 19, '    # still empty and Get-RegisteredBackupDisk cannot be used yet.\n'),
        ]),
    'edge-backup.ps1': (
        '4cf08f0ddd2aeffd284e928f9f2ceceba17dad2f7e34fbf50066f689325c2d5e',
        '78b737602b6d45fcd4b7e8b7a3a897b1af6ed8bc48be03b60237851291e41db0', [
            (73, 73, "}\nfunction Test-PreparedMbr($Disk) {\n    if ($Action -notin 'PreparedCandidates','PreparedRestore' -or !$Disk.MbrSignature -or\n        !$Disk.IsOffline -or !$Disk.Ready -or !$localConfig.FolderImage.snapshot) {\n        throw '\u624b\u9806 04 \u306e\u5c02\u7528 SSD \u3092\u78ba\u8a8d\u3067\u304d\u307e\u305b\u3093\u3002'\n    }\n    $previous=$env:EDGEBOX_SPARE\n    try {\n        $env:EDGEBOX_SPARE=ConvertTo-Argument $Disk\n        $result=Invoke-Worker @('check-mbr','--snapshot',$localConfig.FolderImage.snapshot) | ConvertFrom-Json\n        if ($result.emptyMbr -isnot [bool] -or !$result.emptyMbr -or $null -eq $result.number -or\n            $result.number -ne $Disk.Number -or $result.signature -ne $Disk.MbrSignature) {\n            throw 'MBR \u306e\u78ba\u8a8d\u7d50\u679c\u304c\u4e00\u81f4\u3057\u307e\u305b\u3093\u3002'\n        }\n        Write-Host '\u7a7a\u306e MBR \u306e\u7f72\u540d\u3068 SSD \u306e\u5148\u982d\u30fb\u672b\u5c3e\u3092\u8aad\u307f\u53d6\u308a\u78ba\u8a8d\u3057\u307e\u3057\u305f\u3002' -ForegroundColor Green\n    } finally { $env:EDGEBOX_SPARE=$previous }\n"),
        ]),
    'folder.ps1': (
        'f188f78556b8ed84de57ac7ebd4489d220324f96d676e0b0bf2ccc74b7287f0f',
        'd45c99bed1db62e07c10514ec0726f1f83fcd9f31e02062407b1e21814a99468', [
            (74, 75, "    Write-Host '  \u65b0 PC \u306e 04 \u3067\u3001\u5143\u3068\u540c\u3058\u8ad6\u7406\u30bb\u30af\u30bf\u30fc\u306e\u7a7a\u306e\u5185\u8535 SSD\uff08RAW \u307e\u305f\u306f\u7a7a\u306e MBR\uff09\u3068 VM \u3092\u7528\u610f\u3057\u3066\u304f\u3060\u3055\u3044\u3002'\n"),
        ]),
}


if __name__ == '__main__':
    try:
        main()
    except Exception as exc:
        print('Update failed:', exc)
        sys.exit(1)
