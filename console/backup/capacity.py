"""Space estimates guide admission only. Always watch the actual destination."""
import json
import re
import shutil
import time

from disk_io import MiB, require

GIB = 1024 * MiB
# Headroom for buffered packs, indexes and in-flight writes. This is not a quota.
BUFFER = 2 * GIB
INTERVAL = 64 * MiB


def verified_history(store, tag, mode):
    """Use only receipts for snapshots still present in this repository."""
    data = json.loads(store.run('snapshots', '--json', '--tag', tag))
    ordered = sorted(data or [], key=lambda row: row['time'], reverse=True)
    history = []
    for row in ordered:
        sid = row['id']
        if not re.fullmatch('[0-9a-f]{64}', sid):
            continue
        path = store.home / (sid + '.json')
        try:
            if path.stat().st_size > MiB:
                continue
            item = json.loads(path.read_text(encoding='utf-8-sig'))
        except (OSError, ValueError, RecursionError):
            continue
        if not isinstance(item, dict) or item.get('mode') != mode or item.get('verified') is not True:
            continue
        if item.get('snapshot') != sid or item.get('repositoryId', store.cfg['RepositoryId']) != store.cfg['RepositoryId']:
            continue
        size = item.get('payload' if mode == 'Databases' else 'read_bytes')
        stored = item.get('stored')
        if type(size) is int and type(stored) is int and 0 < size <= 2**60 and 0 < stored <= 2**61:
            history.append((size, stored))
    return history


def physical_bytes(size, rows, offline):
    # Leave gaps, swap, XFS, unknown filesystems and unverified ranges in the budget.
    # A running VM gives hints only. Never use these hints to skip actual reads.
    total = size
    for row in rows:
        length = row['size']
        if offline:
            skip = row['omitted']
        elif row['filesystem'] == 'btrfs':
            allocated = row.get('allocated_bytes')
            skip = length - allocated if type(allocated) is int and 0 < allocated <= length else 0
        elif row['filesystem'] == 'ext4':
            free = row.get('free_bytes')
            skip = free if type(free) is int and 0 <= free <= length else 0
        else:
            skip = 0
        require(0 <= skip <= length, 'Invalid estimate range')
        total -= skip
    require(0 < total <= size, 'Invalid image size estimate')
    return total


def predicted(size, history):
    # "stored" measures *new* packs and can approach zero after deduplication.
    # Use the largest historical allowance, never extrapolate a tiny last delta.
    # Budget at least 25% of the baseline, 150% of observed writes, and all growth.
    if not history:
        return size
    baseline = min(size, history[0][0])
    peak = max(added for _, added in history)
    growth = size - baseline
    return min(size, max(baseline // 4, (peak * 3 + 1) // 2) + growth)


def estimate(cfg, mode, size, history=(), *, rows=None, offline=False, entries=0):
    adaptive = cfg.get('SpacePolicy', 'Strict') == 'Adaptive' and mode != 'Full'
    policy = 'Adaptive' if adaptive else 'Strict'
    if not adaptive:
        history = ()
    db = mode == 'Databases'
    if db and not offline:
        # Do not open the live database trees. The offline check uses the exact list.
        size = max(GIB, history[0][0] if history else 0)
    source = physical_bytes(size, rows, offline) if adaptive and not db else size
    allowance = predicted(source, history)
    if db and offline:
        budget = allowance + (allowance + 9) // 10 + entries * 4096
    else:
        budget = allowance + allowance // 20
    reserve = cfg['ReserveGiB'] * GIB
    return dict(policy=policy, source=source, estimate=allowance, samples=len(history),
                reserve=reserve, buffer=BUFFER, required=reserve + BUFFER + budget)


class SpaceGuard:
    """Guard the binary pipe so a low-space reader exits before acknowledging success."""

    def __init__(self, store, output):
        self.store, self.output = store, output
        self.minimum = store.cfg['ReserveGiB'] * GIB + BUFFER
        self.pending = 0
        self.next_check = 0

    def check(self, minimum=0):
        limit = max(self.minimum, minimum)
        try:
            free = shutil.disk_usage(self.store.repo).free
        except OSError:
            self.store.report(dict(stage='space-unavailable', required=limit))
            raise
        if free < limit:
            self.store.report(dict(stage='space-aborted', available=free, required=limit))
            raise ValueError(f'Backup stopped: available {free} bytes, need {limit} bytes')
        self.next_check = time.monotonic() + 1
        self.pending = 0

    def write(self, data):
        # The DB manifest may be larger than a check interval.
        written = 0
        while written < len(data):
            if self.pending + len(data) - written >= INTERVAL or time.monotonic() >= self.next_check:
                self.check()
            chunk = data if len(data) <= INTERVAL else memoryview(data)[written:written + INTERVAL]
            count = self.output.write(chunk)
            if count != len(chunk):
                raise OSError('Short backup pipe write')
            written += count
            self.pending += count
        return written

    def flush(self):
        self.output.flush()
        self.check()
