# SPDX-License-Identifier: MIT
"""Admit fresh configuration with only an exactly prepared seed workspace."""
import hashlib
import json
import os
from pathlib import Path
import stat


def _unlinked(path):
    if not isinstance(path, (str, Path)):
        raise ValueError('native_delegation_prepared_path')
    path = Path(path)
    if not path.is_absolute() or any(p.is_symlink() for p in (path, *path.parents)):
        raise ValueError('native_delegation_requires_fresh_profile')
    return path


def require_fresh_delegation_profile(profile):
    profile = _unlinked(profile)
    if profile.exists() and (not profile.is_dir() or any(profile.iterdir())):
        raise ValueError('native_delegation_requires_fresh_profile')


def _read_regular(path, limit):
    path = _unlinked(path)
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    try:
        before = os.fstat(fd)
        if not stat.S_ISREG(before.st_mode) or before.st_size > limit or before.st_nlink != 1:
            raise ValueError('native_delegation_prepared_file')
        with os.fdopen(fd, 'rb', closefd=False) as stream:
            body = stream.read(limit + 1)
        after, named = os.fstat(fd), path.stat(follow_symlinks=False)
        identity = lambda s: (s.st_dev, s.st_ino, s.st_mode, s.st_size, s.st_mtime_ns, s.st_ctime_ns)
        if len(body) > limit or identity(before) != identity(after) or identity(after) != identity(named):
            raise ValueError('native_delegation_prepared_changed')
        return body
    finally:
        os.close(fd)


def _workspace_path(workspace, virtual):
    if (not isinstance(virtual, str) or not virtual.startswith('/chat/') or
            '\\' in virtual or any(p in {'', '.', '..'} for p in virtual[1:].split('/'))):
        raise ValueError('native_delegation_prepared_path')
    return workspace / virtual.removeprefix('/chat/')


def require_prepared_delegation_profile(profile, mapping_path, manifest_path):
    """The wrapper checks freshness BEFORE prepare; launch rechecks exact effects.

    Existing version1 task mapping grants no configuration overwrite. Only its
    declared seed bytes/directories may occupy the otherwise fresh profile.
    """
    profile = _unlinked(profile)
    mapping_path, manifest_path = _unlinked(mapping_path), _unlinked(manifest_path)
    if mapping_path != manifest_path.with_name('task-mapping.json'):
        raise ValueError('native_delegation_prepared_mapping')
    mapping = json.loads(_read_regular(mapping_path, 65536))
    if not isinstance(mapping, dict) or type(mapping.get('version')) is not int or mapping['version'] != 1:
        raise ValueError('native_delegation_prepared_mapping')
    from fixture_blobs import load_fixture_manifest
    from prepare_hermes_task import seed_bytes
    from owned_original_model_exchange import validate_owned_declaration
    task_path = _unlinked(mapping.get('original_task', ''))
    _read_regular(task_path, 8 * 1024 * 1024)
    task = load_fixture_manifest(task_path)
    if not validate_owned_declaration(task.get('qualification')) or mapping.get('task_id') != task['id']:
        raise ValueError('native_delegation_prepared_task')
    workspace = profile / 'workspace'
    seeds, bodies, directories = {}, {}, {workspace}
    rows = task.get('seed_files', [])
    if not isinstance(rows, list) or len(rows) > 128:
        raise ValueError('native_delegation_prepared_seeds')
    for seed in rows:
        path = _workspace_path(workspace, seed['path'])
        data = seed_bytes(seed, bodies)
        if seed['path'] in seeds or len(data) > 8 * 1024 * 1024:
            raise ValueError('native_delegation_prepared_seeds')
        seeds[seed['path']], bodies[seed['path']] = str(path), data
        parent = path.parent
        while parent != profile:
            directories.add(parent)
            parent = parent.parent
    artifacts = {row['path']: str(_workspace_path(workspace, row['path']))
                 for row in task['oracles']['artifacts']}
    if (mapping.get('workspace_root') != str(workspace) or
            mapping.get('seed_paths') != seeds or mapping.get('artifact_paths') != artifacts):
        raise ValueError('native_delegation_prepared_mapping')
    if not seeds and (not profile.exists() or (profile.is_dir() and not any(profile.iterdir()))):
        require_fresh_delegation_profile(profile)
        return
    _unlinked(workspace)
    if not profile.is_dir() or set(profile.iterdir()) != {workspace} or not workspace.is_dir():
        raise ValueError('native_delegation_requires_fresh_profile')
    actual_files, actual_dirs = set(), {workspace}
    for root, dirs, files in os.walk(workspace, followlinks=False):
        for name in dirs + files:
            path = _unlinked(Path(root) / name)
            if path.is_dir():
                actual_dirs.add(path)
            else:
                actual_files.add(path)
    if actual_files != {Path(p) for p in seeds.values()} or actual_dirs != directories:
        raise ValueError('native_delegation_prepared_contents')
    for virtual, path in seeds.items():
        actual = _read_regular(path, 8 * 1024 * 1024)
        if len(actual) != len(bodies[virtual]) or hashlib.sha256(actual).digest() != hashlib.sha256(bodies[virtual]).digest():
            raise ValueError('native_delegation_prepared_seed_changed')
