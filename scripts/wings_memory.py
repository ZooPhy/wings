"""Memory admission, scheduling reservations and per-attempt OOM evidence.

These are scheduler reservations, not OS memory limits or a live supervisor.
"""
from __future__ import annotations

from pathlib import Path, PurePosixPath
import platform
import re

MB = 1_000_000
GIB = 1024 ** 3


def _number(path):
    value = path.read_text().strip()
    return None if value == 'max' else int(value)


def _unescape(value):
    return re.sub(r'\\([0-7]{3})', lambda m: chr(int(m[1], 8)), value)


def _cgroups(proc):
    """Resolve this process through mount roots, including namespaced Docker roots."""
    memberships = {}
    for line in (proc / 'self/cgroup').read_text().splitlines():
        _, controllers, member = line.split(':', 2)
        if not controllers:
            memberships['cgroup2'] = member
        elif 'memory' in controllers.split(','):
            memberships['cgroup'] = member
    result = []
    for line in (proc / 'self/mountinfo').read_text().splitlines():
        left, right = line.split(' - ', 1)
        fields, fs = left.split(), right.split()
        kind = fs[0]
        if kind not in memberships:
            continue
        if kind == 'cgroup' and 'memory' not in fs[2].split(','):
            continue
        root = PurePosixPath(_unescape(fields[3]))
        member = PurePosixPath(memberships[kind])
        mount = Path(_unescape(fields[4])).resolve()
        try:
            relative = member.relative_to(root)
        except ValueError:
            # In a private cgroup namespace membership is relative to its mount.
            if member != PurePosixPath('/'):
                raise ValueError('Cannot resolve the current memory cgroup')
            relative = PurePosixPath('.')
        if '..' in relative.parts:
            raise ValueError('Cannot resolve the current memory cgroup')
        leaf = (mount / str(relative)).resolve()
        leaf.relative_to(mount)
        result.append((kind, mount, leaf))
    if memberships and not result:
        raise ValueError('Cannot locate the mounted memory cgroup')
    return result


def snapshot(proc=Path('/proc')):
    """Use available VM/host RAM, constrained by all visible cgroup ancestors."""
    try:
        if platform.system() == 'Linux':
            info = {}
            for line in (proc / 'meminfo').read_text().splitlines():
                key, value = line.split(':', 1)
                info[key] = int(value.split()[0]) * 1024
            total, available = info['MemTotal'], info['MemAvailable']
            groups = _cgroups(proc)
        else:
            import psutil
            memory = psutil.virtual_memory()
            total, available, groups = memory.total, memory.available, []
        limits = []
        evidence = None
        for kind, mount, leaf in groups:
            current = leaf
            while True:
                limit_name, usage_name = ('memory.max', 'memory.current') if kind == 'cgroup2' else ('memory.limit_in_bytes', 'memory.usage_in_bytes')
                limit_path = current / limit_name
                if limit_path.exists():
                    limit = _number(limit_path)
                    usage = _number(current / usage_name)
                    if limit is not None:
                        total = min(total, limit)
                        available = min(available, max(0, limit - usage))
                    limits.append({'path': str(current), 'limit_bytes': limit, 'used_bytes': usage})
                elif current != mount:
                    raise ValueError('Memory cgroup accounting is unavailable')
                if current == mount:
                    break
                current = current.parent
            events = leaf / 'memory.events'
            if kind == 'cgroup2' and events.exists():
                counters = dict(line.split() for line in events.read_text().splitlines())
                stat = leaf.stat()
                boot = (proc / 'sys/kernel/random/boot_id').read_text().strip()
                evidence = {'identity': f'{boot}:{stat.st_dev}:{stat.st_ino}',
                            'oom_kill': int(counters.get('oom_kill', 0)),
                            'peak_bytes': _number(leaf / 'memory.peak') if (leaf / 'memory.peak').exists() else None}
        if total <= 0 or available < 0:
            raise ValueError('Invalid memory accounting')
        return {'total_bytes': total, 'available_bytes': min(total, available),
                'cgroup_limits': limits, 'oom': evidence}
    except (OSError, KeyError, ImportError, TypeError, ValueError) as error:
        raise ValueError(f'Cannot check available memory. Restart the WINGS service and retry. Details: {error}') from error


def plan(config, observed, reserved_mb=0):
    total = int(observed['total_bytes'])
    available = int(observed['available_bytes'])
    # Keep at least 10% of capacity (or 2 GiB) free, and never budget over 80%.
    headroom = max(2 * GIB, (total + 9) // 10)
    budget = max(0, min(total * 8 // 10, available - headroom) // MB - reserved_mb)
    minimum = max(1, int(config.get('porechop_mem_mb', 64000)))
    if budget < minimum:
        raise ValueError(
            f'Not enough available memory to start: {budget / 1000:.1f} GB remains in the analysis budget '
            f'after headroom and other WINGS reservations; Porechop is configured for at least {minimum / 1000:.1f} GB. '
            'Wait for other analyses to finish or free Docker memory, then retry. Completed outputs are preserved.')
    return {'policy': 'wings.memory.v1', 'budget_mb': budget,
            'headroom_bytes': headroom, 'other_runs_reserved_mb': reserved_mb,
            'porechop_slots': 1, 'porechop_mem_mb': budget,
            'minimum_porechop_mb': minimum}


def failure(log, before=None, after=None):
    """Do not equate SIGKILL with OOM or attribute old counters to this attempt."""
    killed = bool(re.search(r'(?:exit (?:status|code)|exited with (?:status|code))\s*[:=]?\s*137\b', log, re.I))
    first, last = (before or {}).get('oom'), (after or {}).get('oom')
    delta = 0
    if first and last and first['identity'] == last['identity']:
        delta = max(0, last['oom_kill'] - first['oom_kill'])
    if delta:
        return {'category': 'oom_observed', 'oom_kill_delta': delta,
                'message': 'An out-of-memory kill was recorded in the WINGS container since this attempt started. '
                           'Wait for other analyses to finish, then resume with one task. Completed outputs remain on disk.'}
    if killed:
        return {'category': 'possible_oom',
                'message': 'A task was killed (exit 137). Memory exhaustion is possible but is not confirmed. '
                           'Check memory use and the failure log; you can resume with one task.'}
    return None
