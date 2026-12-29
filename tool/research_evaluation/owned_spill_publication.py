# SPDX-License-Identifier: MIT
"""Publish only registered native spill bytes using retained directory identities.

Only the broker may publish; native workers receive a read-only directory bind.
Pre/post checks withhold invalid results; they cannot revoke already-read bytes.
"""
import hashlib
import os
from pathlib import Path
import stat

MAX_BYTES = 8 * 1024 * 1024
MAX_TOTAL = 32 * 1024 * 1024
PRODUCERS = frozenset({'web_extract', 'web_search', 'read_file', 'execute_code', 'terminal'})
DIRECTORY_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


def directory_identity(info):
    return info.st_dev, info.st_ino


def read_leaf(directory, name, logical_path):
    if not name or name in {'.', '..'} or '/' in name or '\\' in name:
        raise ValueError('publication_nonleaf')
    descriptor = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                         dir_fd=directory)
    try:
        before = os.fstat(descriptor)
        if not stat.S_ISREG(before.st_mode) or before.st_size > MAX_BYTES:
            raise ValueError('publication_file_type_or_bound')
        data = bytearray()
        while chunk := os.read(descriptor, min(65536, MAX_BYTES + 1 - len(data))):
            data.extend(chunk)
            if len(data) > MAX_BYTES:
                raise ValueError('publication_file_bound')
        after = os.fstat(descriptor)
        def identity(info):
            return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
        if identity(before) != identity(after) or len(data) != after.st_size:
            raise ValueError('publication_file_changed')
        return bytes(data), dict(path=str(logical_path), device=after.st_dev,
            inode=after.st_ino, bytes=len(data), mtime_ns=after.st_mtime_ns,
            ctime_ns=after.st_ctime_ns, sha256=hashlib.sha256(data).hexdigest())
    finally:
        os.close(descriptor)


class OwnedSpillPublication:
    def __init__(self, root, anchor):
        self.root = Path(root).absolute()
        self.anchor = Path(anchor).absolute()
        if self.root.exists() or self.root.is_symlink():
            raise ValueError('publication_root_existing')
        if (not self.root.parent.is_dir()
                or any(p.is_symlink() for p in self.root.parents)
                or any(p.is_symlink() for p in (self.anchor, *self.anchor.parents))):
            raise ValueError('publication_parent_invalid')
        self.parent_fd = os.open(self.root.parent, DIRECTORY_FLAGS)
        self.root_fd = None
        self.anchor_fd = None
        self.entries = {}
        self.retired = False
        self.closed = False
        try:
            os.mkdir(self.root.name, mode=0o700, dir_fd=self.parent_fd)
            self.root_fd = os.open(self.root.name, DIRECTORY_FLAGS, dir_fd=self.parent_fd)
            self.root_identity = directory_identity(os.fstat(self.root_fd))
        except BaseException as primary:
            try:
                self.close_handles()
            except BaseException as cleanup:
                raise BaseExceptionGroup('publication_acquisition_and_cleanup_failure', [primary, cleanup]) from primary
            raise

    def _root_current(self):
        if self.retired:
            raise ValueError('publication_retired')
        if self.closed:
            raise ValueError('publication_handles_closed')
        try:
            parent_now = self.root.parent.lstat()
            root_now = os.stat(self.root.name, dir_fd=self.parent_fd, follow_symlinks=False)
            logical_now = self.root.lstat()
        except OSError as error:
            raise ValueError('publication_root_changed') from error
        if (not stat.S_ISDIR(root_now.st_mode)
                or directory_identity(parent_now) != directory_identity(os.fstat(self.parent_fd))
                or directory_identity(root_now) != self.root_identity
                or directory_identity(logical_now) != self.root_identity):
            raise ValueError('publication_root_changed')

    def _anchor_current(self):
        try:
            if any(p.is_symlink() for p in (self.anchor, *self.anchor.parents)):
                raise ValueError('publication_anchor_changed')
            if self.anchor_fd is None:
                self.anchor_fd = os.open(self.anchor, DIRECTORY_FLAGS)
                self.anchor_identity = directory_identity(os.fstat(self.anchor_fd))
            now = self.anchor.lstat()
            if not stat.S_ISDIR(now.st_mode) or directory_identity(now) != self.anchor_identity:
                raise ValueError('publication_anchor_changed')
        except OSError as error:
            raise ValueError('publication_anchor_changed') from error

    def publish_registered(self, entry, *, producer):
        self._root_current()
        if producer not in PRODUCERS:
            raise ValueError('publication_unknown_producer')
        self._anchor_current()
        original = entry['original']
        source = Path(original['path'])
        if source.parent != self.anchor or source.name in self.entries:
            raise ValueError('publication_unqualified_path_or_duplicate')
        data, actual = read_leaf(self.anchor_fd, source.name, source)
        if actual != original:
            raise ValueError('publication_original_changed')
        if sum(e['publication']['bytes'] for e in self.entries.values()) + len(data) > MAX_TOTAL:
            raise ValueError('publication_unique_aggregate_bound')
        target = self.root / source.name
        descriptor = os.open(source.name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                             0o400, dir_fd=self.root_fd)
        try:
            with os.fdopen(descriptor, 'wb') as stream:
                stream.write(data)
                stream.flush()
                os.fsync(stream.fileno())
            copied, identity = read_leaf(self.root_fd, source.name, target)
            _, rechecked = read_leaf(self.anchor_fd, source.name, source)
            self._root_current()
            self._anchor_current()
            if copied != data or rechecked != original:
                raise ValueError('publication_changed_during_publish')
        except BaseException:
            # Retained FD only: never traverse a replaced root to unlink.
            os.unlink(source.name, dir_fd=self.root_fd)
            raise
        self.entries[source.name] = dict(original=original.copy(), publication=identity)
        return dict(path=str(source), bytes=len(data), sha256=identity['sha256'])

    def validate(self):
        self._root_current()
        if set(os.listdir(self.root_fd)) - set(self.entries):
            raise ValueError('publication_unregistered_neighbor')
        try:
            if self.entries:
                self._anchor_current()
        except ValueError:
            self._invalidate(list(self.entries))
            raise
        invalid = []
        for name, entry in self.entries.items():
            try:
                _, original = read_leaf(self.anchor_fd, name, entry['original']['path'])
                _, published = read_leaf(self.root_fd, name, self.root / name)
                if original != entry['original'] or published != entry['publication']:
                    invalid.append(name)
            except (OSError, ValueError):
                invalid.append(name)
        self._root_current()
        if self.entries:
            try:
                self._anchor_current()
            except ValueError:
                invalid = list(self.entries)
        self._invalidate(invalid)
        if invalid:
            raise ValueError('publication_registered_source_invalidated')

    def _invalidate(self, names):
        for name in names:
            try:
                os.unlink(name, dir_fd=self.root_fd)
            except FileNotFoundError:
                pass  # known leaf already absent; visible validation refusal follows
            del self.entries[name]

    def close_handles(self):
        """Attempt every acquired handle once; never retry an uncertain reused FD."""
        if self.closed:
            return
        errors = []
        for name in ('root_fd', 'parent_fd', 'anchor_fd'):
            descriptor = getattr(self, name, None)
            setattr(self, name, None)
            if descriptor is not None:
                try:
                    os.close(descriptor)
                except OSError as error:
                    errors.append(error)
        self.closed = True
        if errors:
            raise ExceptionGroup('publication_fd_cleanup_unproven', errors)

    def retire(self):
        """Worker close+broker settlement must precede caller-owned cleanup.

        Keep the now-empty unique directory: POSIX rmdir by name has no atomic
        inode predicate and could remove a concurrently replaced empty directory.
        Retained-FD leaf cleanup cannot redirect to a substituted directory.
        """
        try:
            self._root_current()
            if set(os.listdir(self.root_fd)) - set(self.entries):
                raise ValueError('publication_unregistered_neighbor')
            self._invalidate(list(self.entries))
            self._root_current()
        finally:
            self.close_handles()
        self.retired = True
