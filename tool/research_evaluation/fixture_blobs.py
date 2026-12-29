# SPDX-License-Identifier: MIT
"""Sealed fixture packaging, resolved before admission; no tool/model dispatch.

Integration: validate the small manifest first, expand blobs, then run existing
seed/task validation. Campaign staging copies only referenced sealed blobs into
its private manifest directory and retains the unchanged compact manifest.
"""
import base64
import copy
import hashlib
import json
import os
from pathlib import Path
import re
import stat

MAX_SEEDS = 128
MAX_BLOB_BYTES = 8 * 1024 * 1024
MAX_UNIQUE_BLOB_BYTES = 32 * 1024 * 1024
_DIGEST = re.compile(r'[0-9a-f]{64}\Z')
_BLOB_FIELDS = {'path', 'mime_type', 'content_blob_sha256', 'sha256'}


def _directory(path):
    for directory in (path, *path.parents):
        if not stat.S_ISDIR(directory.lstat().st_mode):
            raise ValueError('fixture_blob_directory')


def _references(task):
    seeds = task.get('seed_files', [])
    if not isinstance(seeds, list) or len(seeds) > MAX_SEEDS:
        raise ValueError('fixture_blob_seed_count')
    references = []
    for seed in seeds:
        if not isinstance(seed, dict):
            raise ValueError('fixture_blob_seed_shape')
        if 'content_blob_sha256' not in seed:
            continue
        digest = seed['content_blob_sha256']
        if not isinstance(digest, str) or not _DIGEST.fullmatch(digest) or \
                seed.get('sha256') != digest or set(seed) - _BLOB_FIELDS or \
                not isinstance(seed.get('path'), str):
            raise ValueError('fixture_blob_reference')
        references.append(digest)
    return references


def _read_blob(directory, digest, available=MAX_BLOB_BYTES):
    bound = min(MAX_BLOB_BYTES, available)
    _directory(directory.parent)
    _directory(directory)
    path = directory / digest
    if not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError('fixture_blob_file')
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(descriptor, 'rb') as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > bound:
            raise ValueError('fixture_blob_size')
        data, hasher = bytearray(), hashlib.sha256()
        while True:
            chunk = stream.read(min(65536, bound + 1 - len(data)))
            if not chunk:
                break
            data.extend(chunk)
            if len(data) > bound:
                raise ValueError('fixture_blob_size')
            hasher.update(chunk)
        if hasher.hexdigest() != digest:
            raise ValueError('fixture_blob_sha256')
    return bytes(data)


def _load(task, manifest_path):
    references = _references(task)
    directory = Path(manifest_path).absolute().parent.resolve(strict=True) / 'blobs'
    blobs, total = {}, 0
    for digest in references:
        if digest in blobs:
            continue
        data = _read_blob(directory, digest, MAX_UNIQUE_BLOB_BYTES - total)
        total += len(data)
        if total > MAX_UNIQUE_BLOB_BYTES:
            raise ValueError('fixture_blob_total')
        blobs[digest] = data
    return blobs


def resolve_fixture_blobs(task, manifest_path):
    """Return a copy with ordinary base64 seeds; never follows manifest paths."""
    blobs = _load(task, manifest_path)
    resolved = copy.deepcopy(task)
    for seed in resolved.get('seed_files', []):
        if 'content_blob_sha256' in seed:
            digest = seed.pop('content_blob_sha256')
            seed['content_base64'] = base64.b64encode(blobs[digest]).decode('ascii')
    return resolved


def copy_referenced_fixture_blobs(task, manifest_path, destination_manifest):
    """Stage only verified references; destination is a trusted campaign path."""
    blobs = _load(task, manifest_path)
    requested = Path(destination_manifest).absolute().parent
    destination = requested.parent.resolve(strict=True) / requested.name
    for ancestor in (destination, *destination.parents):
        if ancestor.exists() or ancestor.is_symlink():
            if not stat.S_ISDIR(ancestor.lstat().st_mode):
                raise ValueError('fixture_blob_directory')
    destination.mkdir(mode=0o700, parents=True, exist_ok=True)
    _directory(destination)
    directory = destination / 'blobs'
    directory.mkdir(mode=0o700, exist_ok=True)
    _directory(directory)
    if destination.stat().st_mode & 0o077 or directory.stat().st_mode & 0o077:
        raise ValueError('fixture_blob_destination_not_private')
    for digest, data in blobs.items():
        path = directory / digest
        try:
            descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        except FileExistsError:
            if _read_blob(directory, digest) != data:
                raise ValueError('fixture_blob_existing_changed')
        else:
            with os.fdopen(descriptor, 'wb') as stream:
                stream.write(data)
                stream.flush()
                os.fsync(stream.fileno())
    return {digest: len(data) for digest, data in blobs.items()}


def load_fixture_manifest(manifest_path):
    """Bound compact bytes before expansion; existing admission validates seeds."""
    with Path(manifest_path).open('rb') as stream:
        raw = stream.read(4 * 1024 * 1024 + 1)
    if len(raw) > 4 * 1024 * 1024:
        raise ValueError('fixture_manifest_file_bound')
    task = json.loads(raw)
    if not isinstance(task, dict):
        raise ValueError('fixture_manifest_shape')
    return resolve_fixture_blobs(task, manifest_path)
