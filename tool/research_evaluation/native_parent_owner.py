# SPDX-License-Identifier: MIT
"""Known Popen/session ownership only; no unrelated process-group signaling."""
import os
import signal
import subprocess
import time


def identity(pid):
    try:
        with open(f'/proc/{pid}/stat') as stream:
            raw = stream.read()
    except FileNotFoundError:
        return None
    fields = raw[raw.rfind(')') + 2:].split()
    return dict(pid=pid, start=int(fields[19]), pgrp=int(fields[2]), session=int(fields[3]))


def retire_native_parent(process, captured, *, deadline):
    if process is None:
        return dict(acquired=False, reaped=False)
    if process.poll() is None:
        if captured is None or identity(process.pid) != captured or captured['pgrp'] != process.pid or captured['session'] != process.pid:
            raise RuntimeError('native_parent_owner_identity_unproven')
        os.killpg(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=max(0, min(.3, deadline - time.monotonic())))
        except subprocess.TimeoutExpired:
            if identity(process.pid) != captured:
                raise RuntimeError('native_parent_owner_changed_during_retirement')
            os.killpg(process.pid, signal.SIGKILL)
            process.wait(timeout=max(0, deadline - time.monotonic()))
    else:
        process.wait(timeout=max(0, deadline - time.monotonic()))
    # An extant leaderless/reused group cannot be signaled using a stale pid.
    # Refuse to retire its publication, retaining explicit unknown-owner proof.
    try:
        os.killpg(process.pid, 0)
    except ProcessLookupError:
        return dict(acquired=True, pid=process.pid, identity=captured, reaped=True, group_absent=True)
    raise RuntimeError('native_parent_group_retirement_unproven')
