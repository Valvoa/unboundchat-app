# SPDX-License-Identifier: MIT
"""Verify the explicitly frozen code and fixtures before and after a trial."""
import hashlib
import json
import os
from pathlib import Path
import re
import stat

MAX_SNAPSHOT_FILES = 8192


def _identity(value):
    return (value.st_dev, value.st_ino, value.st_size, value.st_mode,
            value.st_mtime_ns, value.st_ctime_ns)


def _source_digest(path):
    # A pre-open file check cannot prevent a replacement FIFO from blocking.
    descriptor = os.open(path, os.O_RDONLY | os.O_NONBLOCK |
                         os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        before = os.fstat(descriptor)
        if not stat.S_ISREG(before.st_mode):
            raise ValueError("campaign_source_snapshot_path")
        digest = hashlib.sha256()
        length = 0
        # Never follow a concurrently growing file beyond its captured size.
        while length < before.st_size:
            chunk = os.read(descriptor, min(65536, before.st_size - length))
            if not chunk:
                break
            digest.update(chunk)
            length += len(chunk)
        after = os.fstat(descriptor)
        named = os.stat(path, follow_symlinks=False)
        if (_identity(before) != _identity(after)
                or _identity(after) != _identity(named)
                or length != after.st_size):
            raise ValueError("campaign_source_snapshot_changed")
        return digest.hexdigest()
    finally:
        os.close(descriptor)


def verify_snapshot(snapshot):
    if not isinstance(snapshot, dict) or not 1 <= len(snapshot) <= MAX_SNAPSHOT_FILES:
        raise ValueError("campaign_source_snapshot_shape")
    for name, expected in snapshot.items():
        if not isinstance(name, str) or not isinstance(expected, str) or not re.fullmatch("[0-9a-f]{64}", expected):
            raise ValueError("campaign_source_snapshot_entry")
        path = Path(name)
        if not path.is_absolute() or path.is_symlink() or not path.is_file():
            raise ValueError("campaign_source_snapshot_path")
        try:
            actual = _source_digest(path)
        except OSError as error:
            raise ValueError("campaign_source_snapshot_unreadable") from error
        if actual != expected:
            raise ValueError("campaign_source_snapshot_changed")
    return hashlib.sha256(json.dumps(snapshot, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
