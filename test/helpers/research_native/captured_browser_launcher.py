#!/usr/bin/python3
# SPDX-License-Identifier: MIT
"""Exec reviewed Node at the original pinned PID; driver owns real admission."""
import json
import os
from pathlib import Path
import sys
import time

root = Path(__file__).parent
if sys.argv[1:] != [str(root / 'driver.mjs')]:
    raise SystemExit('unexpected_driver')
config = json.loads((root / 'runtime.json').read_text())
pid = os.getpid()
birth = Path('/proc/self/stat').read_text().rsplit(')', 1)[1].split()[19]
with (root / 'pids.jsonl').open('a') as output:
    output.write(json.dumps({'helper_pid': pid, 'helper_birth': birth}) + '\n')
# exec retains the Process.start child identity. No nested PID namespace,
# forged owner receipt or sandbox bypass precedes the current driver.
capture = config.get('capture_directory')
if capture is not None:
    token = os.environ['UNBOUND_BROWSER_OWNER']
    group = os.environ['UNBOUND_BROWSER_CGROUP']
    fd = os.open(group, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(fd)
        if (str(info.st_dev), str(info.st_ino)) != (os.environ['UNBOUND_BROWSER_CGROUP_DEV'], os.environ['UNBOUND_BROWSER_CGROUP_INO']):
            raise SystemExit('original_directory_identity_changed')
        caps = {}
        for name in ['memory.max', 'memory.swap.max', 'pids.max']:
            control = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=fd)
            try:
                caps[name] = os.read(control, 64).decode().strip()
            finally:
                os.close(control)
        if caps != {'memory.max': '2147483648', 'memory.swap.max': '0', 'pids.max': '128'}:
            raise SystemExit('original_directory_caps_changed')
        parent = os.getppid()
        parent_birth = Path(f'/proc/{parent}/stat').read_text().rsplit(')', 1)[1].split()[19]
        ready = dict(protocol='captured-browser-owner-v1', token=token, helperPid=pid,
                     helperBirth=birth, parentPid=parent, parentBirth=parent_birth,
                     directoryFd=fd, cgroupPath=group, dev=str(info.st_dev), ino=str(info.st_ino),
                     actualCaps=caps, capturedBeforeExec=True)
        marker = Path(capture) / f'{token}-ready.json'
        temporary = marker.with_suffix('.writing')
        temporary.write_text(json.dumps(ready))
        os.replace(temporary, marker)
        ack = Path(capture) / f'{token}-ack.json'
        until = time.monotonic() + 15
        while not ack.exists():
            if time.monotonic() >= until:
                raise SystemExit('original_directory_capture_ack_missing')
            time.sleep(.01)
        if ack.stat().st_size > 8192:
            raise SystemExit('original_directory_capture_ack_bound')
        accepted = json.loads(ack.read_text())
        for name in ['protocol', 'token', 'helperPid', 'helperBirth', 'parentPid', 'parentBirth', 'dev', 'ino', 'actualCaps']:
            if accepted.get(name) != ready[name]:
                raise SystemExit('original_directory_capture_ack_identity')
        if accepted.get('originalDirectoryFdPinned') is not True:
            raise SystemExit('original_directory_capture_ack_unqualified')
    finally:
        os.close(fd)
os.execv(config['node'], [config['node'], str(root / 'driver.mjs')])
