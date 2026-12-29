# SPDX-License-Identifier: MIT
"""Kernel-backed host admission shared by CI units and local releases.

Lock order and deployment contract: docs/agents/quality.md#host-resources-and-timing.
"""
import argparse
import fcntl
import os
from pathlib import Path
import sys

_held = []


def lock_path():
    # Admission must cross workspaces and cache domains, including local releases
    # without RUNNER_TOOL_CACHE. Never derive it from per-job TMPDIR.
    return Path(os.environ.get(
        'UNBOUND_ADMISSION_LOCK', f'/tmp/unboundchat-host-admission-{os.getuid()}.lock'))


def inherited_mode():
    owner = os.environ.get('UNBOUND_ADMISSION_OWNER', '')
    try:
        pid, fd = map(int, owner.split(':'))
        # A recycled PID or a sibling release's live lock is not inherited
        # ownership. Only ourselves or an ancestor may admit nested commands.
        ancestor = os.getpid()
        seen = set()
        while ancestor != pid:
            if ancestor <= 1 or ancestor in seen:
                return None
            seen.add(ancestor)
            ancestor = int(Path(f'/proc/{ancestor}/stat').read_text()
                           .rsplit(')', 1)[1].split()[1])
        path = Path(f'/proc/{pid}/fd/{fd}')
        expected = lock_path().stat()
        actual = path.stat()
        if (expected.st_dev, expected.st_ino) != (actual.st_dev, actual.st_ino):
            return None
        # An environment flag alone is not ownership. Verify the live kernel
        # lock; Dart/Python subprocesses may close non-stdio inherited FDs while
        # the owning ancestor continues to hold admission for their lifetime.
        info = Path(f'/proc/{pid}/fdinfo/{fd}').read_text()
        for line in info.splitlines():
            fields = line.split()
            if fields[:1] == ['lock:'] and 'FLOCK' in fields:
                if 'WRITE' in fields:
                    return 'exclusive'
                if 'READ' in fields:
                    return 'shared'
    except (ValueError, OSError):
        return None  # Missing/stale ownership must acquire a fresh kernel lock.
    return None


def acquire(mode='shared'):
    existing = inherited_mode()
    if existing:
        if existing == 'shared' and mode == 'exclusive':
            raise RuntimeError('host_admission_upgrade_forbidden')
        return
    path = lock_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor = os.open(path, os.O_CREAT | os.O_RDWR, 0o600)
    print(f'GATE_ADMISSION waiting mode={mode}', flush=True)
    fcntl.flock(descriptor, fcntl.LOCK_EX if mode == 'exclusive' else fcntl.LOCK_SH)
    os.set_inheritable(descriptor, True)
    _held.append(descriptor)
    os.environ['UNBOUND_ADMISSION_LOCK'] = str(path.absolute())
    os.environ['UNBOUND_ADMISSION_OWNER'] = f'{os.getpid()}:{descriptor}'
    print(f'GATE_ADMISSION acquired mode={mode}', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--mode', choices=['shared', 'exclusive'], default='shared')
    parser.add_argument('--check', action='store_true')
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.check:
        mode = inherited_mode()
        return 0 if mode and (args.mode == 'shared' or mode == 'exclusive') else 1
    acquire(args.mode)
    command = args.command
    if command[:1] == ['--']:
        command = command[1:]
    if not command:
        parser.error('command required')
    os.execvpe(command[0], command, os.environ)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, RuntimeError) as error:
        print(f'GATE_ADMISSION failed code={error}', file=sys.stderr)
        sys.exit(64)
