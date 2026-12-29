# SPDX-License-Identifier: MIT
"""Publish verified stock inputs once; readers never mutate the cache.

Publication follows stock_prepare_cache's pin/dependency/import verification and
runs under its exclusive cache lock. A manifest is the commit point. Existing
publications are verified, never repaired or overwritten.
"""
import argparse
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import tempfile


def _open_directory(path, *, dir_fd=None):
    return os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                   dir_fd=dir_fd)


def _directory_identity(descriptor):
    metadata = os.fstat(descriptor)
    return metadata.st_dev, metadata.st_ino


def _require_contained(descriptor, root_identity):
    """Check current ancestry through directory fds, without following links."""
    ancestor = os.dup(descriptor)
    try:
        while True:
            identity = _directory_identity(ancestor)
            if identity == root_identity:
                return
            parent = _open_directory('..', dir_fd=ancestor)
            os.close(ancestor)
            ancestor = parent
            if _directory_identity(ancestor) == identity:
                raise ValueError('stock_remove_refused: directory left containment root')
    finally:
        os.close(ancestor)


def _remove_entry(parent_fd, name, root_identity, *, top=False):
    try:
        metadata = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        if top:
            return
        raise
    if not stat.S_ISDIR(metadata.st_mode):
        if top:
            raise ValueError('stock_remove_refused: target is not a directory')
        _require_contained(parent_fd, root_identity)
        os.unlink(name, dir_fd=parent_fd)
        return
    try:
        descriptor = _open_directory(name, dir_fd=parent_fd)
    except OSError as error:
        if not top and error.errno in (errno.ELOOP, errno.ENOTDIR):
            # A child replaced by a symlink after stat is an entry to unlink,
            # never a new pathname to traverse or chmod.
            _require_contained(parent_fd, root_identity)
            os.unlink(name, dir_fd=parent_fd)
            return
        raise
    try:
        _require_contained(descriptor, root_identity)
        os.fchmod(descriptor, stat.S_IMODE(os.fstat(descriptor).st_mode) | stat.S_IWUSR)
        with os.scandir(descriptor) as entries:
            names = [entry.name for entry in entries]
        for child in names:
            _remove_entry(descriptor, child, root_identity)
        _require_contained(descriptor, root_identity)
        _require_contained(parent_fd, root_identity)
        try:
            os.rmdir(name, dir_fd=parent_fd)
        except NotADirectoryError:
            # unlink never follows a substituted link and refuses directories.
            _require_contained(parent_fd, root_identity)
            os.unlink(name, dir_fd=parent_fd)
    finally:
        os.close(descriptor)


def remove_tree(path, root):
    """Delete a strict descendant of root, restoring write on directories only.

    Recheck open-directory ancestry before every mutation and stop on escape.
    This narrows races; a same-user mover between check and mutation is outside
    the threat model. Callers must exclude concurrent movers for the whole
    removal. Exclusion requires cooperating movers to honor exclusive host
    admission or an exclusive hermes-pinned, hermes-native, or hermes-latest
    resource lock. Cache preparation also uses the exclusive .prepare.lock.
    Shared resource locks do not exclude movers,
    and .prepare.lock does not cover pruning or run/smoke cleanup after release.
    Direct callers must supply exclusion; this helper acquires no lock.
    """
    if not os.fspath(path) or not os.fspath(root):
        raise ValueError('stock_remove_refused: empty path or containment root')
    target, boundary = Path(path), Path(root)
    if not target.is_absolute() or not boundary.is_absolute():
        raise ValueError('stock_remove_refused: absolute paths required')
    if target.is_symlink() or boundary.is_symlink():
        raise ValueError('stock_remove_refused: symlink root')
    if '..' in target.parts:
        raise ValueError('stock_remove_refused: parent traversal')
    original_target = target
    target, boundary = target.resolve(), boundary.resolve(strict=True)
    if (target in (Path('/'), Path.home().resolve(), Path.cwd().resolve(), boundary)
            or not target.is_relative_to(boundary)):
        raise ValueError('stock_remove_refused: target outside safe containment')
    # Anchor every component, including the boundary's ancestors. Resolving
    # above checks containment; O_NOFOLLOW also rejects later link substitution.
    # Keep the boundary inode alive until removal ends, preventing reuse.
    root_fd = _open_directory(boundary)
    try:
        root_identity = _directory_identity(root_fd)
        descriptor = _open_directory('/')
        try:
            for component in original_target.parent.parts[1:]:
                child_fd = _open_directory(component, dir_fd=descriptor)
                os.close(descriptor)
                descriptor = child_fd
            _remove_entry(descriptor, original_target.name, root_identity, top=True)
        finally:
            os.close(descriptor)
    finally:
        os.close(root_fd)


def inventory(root):
    rows = {}
    for path in sorted(root.rglob('*')):
        name = path.relative_to(root).as_posix()
        if name == 'snapshot.json':
            continue
        if path.is_symlink():
            target = os.readlink(path)
            # Interpreter links intentionally resolve to the provisioned toolchain.
            rows[name] = {'link': target}
            if path.is_dir() and not path.resolve().is_relative_to(root.resolve()):
                raise ValueError('stock_snapshot_external_directory_link_refused')
            if path.is_file():
                with path.open('rb') as stream:
                    rows[name]['sha256'] = hashlib.file_digest(stream, 'sha256').hexdigest()
        elif path.is_file():
            with path.open('rb') as stream:
                rows[name] = {'sha256': hashlib.file_digest(stream, 'sha256').hexdigest(),
                              'mode': stat.S_IMODE(path.stat().st_mode) & ~0o222}
        elif path.is_dir():
            rows[name] = {'directory': True, 'mode': stat.S_IMODE(path.stat().st_mode) & ~0o222}
        else:
            raise ValueError('stock_snapshot_special_file')
    return rows


def verify(root, pin):
    if re.fullmatch(r'[0-9a-f]{40}', pin) is None:
        raise ValueError('stock_snapshot_pin_refused')
    if root.is_symlink() or (root / 'snapshot.json').is_symlink():
        raise ValueError('stock_snapshot_link_refused')
    manifest = json.loads((root / 'snapshot.json').read_text())
    if manifest['pin'] != pin or inventory(root) != manifest['files']:
        raise ValueError('stock_snapshot_integrity_failed')
    for path in [root, *root.rglob('*')]:
        if not path.is_symlink() and path.stat().st_mode & 0o222:
            raise ValueError('stock_snapshot_writable')
    return root


def publish(cache, pin):
    if re.fullmatch(r'[0-9a-f]{40}', pin) is None:
        raise ValueError('stock_snapshot_pin_refused')
    # Include the prepared runtime stamp: different runtimes never replace an
    # existing snapshot for the same source pin.
    key = hashlib.sha256((cache / 'venv/.inputs').read_bytes()).hexdigest()
    root = cache / 'snapshots' / pin / key
    if root.exists():
        return verify(root, pin)
    root.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix='.pending-', dir=root.parent))
    try:
        for name in ('source', 'venv'):
            shutil.copytree(cache / name, staging / name, symlinks=True)
        (staging / 'snapshot.json').write_text(json.dumps(
            {'version': 1, 'pin': pin, 'files': inventory(staging)}, sort_keys=True) + '\n')
        for path in [*staging.rglob('*'), staging]:
            if not path.is_symlink():
                path.chmod(stat.S_IMODE(path.stat().st_mode) & ~0o222)
        staging.rename(root)
    except BaseException:
        if staging.exists():
            remove_tree(staging, cache)
        raise
    return verify(root, pin)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=('publish', 'verify', 'remove'))
    parser.add_argument('root')
    parser.add_argument('--within', type=Path)
    parser.add_argument('--pin')
    args = parser.parse_args()
    if args.mode == 'remove':
        if args.within is None:
            parser.error('--within is required for remove')
        try:
            remove_tree(args.root, args.within)
        except (OSError, ValueError) as error:
            parser.exit(1, f'stock_remove_failed: {error}\n')
        return
    if args.pin is None:
        parser.error('--pin is required for publish and verify')
    root = publish(Path(args.root), args.pin) if args.mode == 'publish' else verify(Path(args.root), args.pin)
    print(root.resolve())


if __name__ == '__main__':
    main()
