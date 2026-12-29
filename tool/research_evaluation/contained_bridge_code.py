# SPDX-License-Identifier: MIT
"""Fixed bridge-only staging. Caller owns retained staging; no broad cleanup."""
import hashlib
import os
from pathlib import Path
import stat
import sys

BRIDGE_MODULES = (
    'dispatcher_faults.py', 'filesystem_policy.py', 'isolation.py',
    'launch_hermes.py', 'local_source_observer.py', 'native_parent_owner.py',
    'native_write_witness.py', 'network_delivery_ack.py', 'network_pause_restore.py',
    'original_compression_seam.py', 'original_failed_evidence.py',
    'original_hermes_bridge.py', 'original_image_wire_binding.py',
    'original_model_budget.py', 'original_tool_worker.py',
    'original_user_turn_protocol.py', 'original_vision_proof.py',
    'owned_original_model_exchange.py', 'owned_original_delegation.py',
    'original_child_conflict.py', 'original_common_tool_profile.py',
    'owned_spill_publication.py',
    'permission_faults.py', 'persisted_result_observation.py', 'protocol.py',
    'source_boundary.py', 'source_faults.py', 'startup_tool_graph.py',
    'tool_broker.py', 'tool_worker_client.py', 'workspace_namespace.py',
    # Reviewed zero-inference drivers also execute inside the curated mount.
    'dispatcher_original_qualification.py',
    'local_oversize_original_qualification.py',
    'network_pause_original_qualification.py',
    'original_native_vision_qualification.py',
    'owned_original_native_qualification.py',
    'contained_bridge_code.py',
)
MAX_MODULE_BYTES = 2 * 1024 * 1024
MAX_TOTAL_BYTES = 8 * 1024 * 1024


def _identity(value):
    return (value.st_dev, value.st_ino, value.st_size,
            value.st_mtime_ns, value.st_ctime_ns)


def _directory(path):
    """Open each absolute directory component without following symlinks."""
    path = Path(path)
    if not path.is_absolute() or '..' in path.parts:
        raise ValueError('absolute_non_alias_directory_required')
    fd = os.open('/', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    next_fd = None
    try:
        for part in path.parts[1:]:
            next_fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                              dir_fd=fd)
            prior_fd, fd = fd, None
            os.close(prior_fd)
            fd, next_fd = next_fd, None
        result, fd = fd, None
        return result
    finally:
        primary = sys.exc_info()[1]
        cleanup = []
        for owned_fd in (next_fd, fd):
            if owned_fd is not None:
                try:
                    os.close(owned_fd)
                except BaseException as error:
                    cleanup.append(error)
        if cleanup:
            raise BaseExceptionGroup('bridge_directory_cleanup_failures',
                                     ([primary] if primary else []) + cleanup)


def _read(fd):
    chunks = []
    total = 0
    while True:
        data = os.read(fd, min(65536, MAX_MODULE_BYTES + 1 - total))
        if not data:
            return b''.join(chunks)
        chunks.append(data)
        total += len(data)
        if total > MAX_MODULE_BYTES:
            raise ValueError('bridge_module_too_large')


def _source(fd, name, expected):
    file_fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
    try:
        before = os.fstat(file_fd)
        if not stat.S_ISREG(before.st_mode):
            raise ValueError('bridge_source_not_regular')
        data = _read(file_fd)
        after = os.fstat(file_fd)
        named = os.stat(name, dir_fd=fd, follow_symlinks=False)
        if _identity(before) != _identity(after) or _identity(after) != _identity(named):
            raise ValueError('bridge_source_identity_changed')
        digest = hashlib.sha256(data).hexdigest()
        if expected is not None and digest != expected:
            raise ValueError('bridge_source_hash_changed')
        return data, dict(sha256=digest, identity=list(_identity(after)))
    finally:
        os.close(file_fd)


def _logical_directory_matches(path, retained_fd):
    logical_fd = _directory(path)
    try:
        logical, retained = os.fstat(logical_fd), os.fstat(retained_fd)
        if (logical.st_dev, logical.st_ino) != (retained.st_dev, retained.st_ino):
            raise ValueError('bridge_logical_directory_changed')
    finally:
        os.close(logical_fd)


def capture_bridge_source_pins(source_dir):
    """Capture fixed runtime files without following aliases; no extra discovery."""
    fd = _directory(source_dir)
    try:
        records = {name: _source(fd, name, None)[1] for name in BRIDGE_MODULES}
        for name, record in records.items():
            if _source(fd, name, record['sha256'])[1] != record:
                raise ValueError('bridge_source_epoch_changed')
        _logical_directory_matches(source_dir, fd)
        return {name: record['sha256'] for name, record in records.items()}
    finally:
        os.close(fd)


def verify_staged_bridge_code(receipt):
    """Caller must invoke immediately before existing read-only namespace bind."""
    fd = _directory(receipt['root'])
    try:
        identity = os.fstat(fd)
        if (identity.st_dev, identity.st_ino) != (receipt['root_device'], receipt['root_inode']):
            raise ValueError('bridge_logical_directory_changed')
        if identity.st_mode & 0o777 != 0o555 or set(os.listdir(fd)) != set(BRIDGE_MODULES):
            raise ValueError('bridge_staged_root_changed')
        for name in BRIDGE_MODULES:
            record = receipt['files'][name]
            if _source(fd, name, record['copy']['sha256'])[1] != record['copy']:
                raise ValueError('bridge_copy_epoch_changed')
            if os.stat(name, dir_fd=fd, follow_symlinks=False).st_mode & 0o777 != 0o444:
                raise ValueError('bridge_copy_mode_changed')
        _logical_directory_matches(receipt['root'], fd)
    finally:
        os.close(fd)
    return True


def stage_contained_bridge_code(source_dir, destination, *, expected_sha256):
    """Create a fresh fixed-closure root for existing read-only sandbox binds.

    Every source hash is supplied by the caller's reviewed source epoch. No
    discovery of extra files or reporting metadata is performed. Failure leaves
    only the caller-owned exclusive destination for explicit diagnosis/cleanup.
    Mode bits are read-only, not an OS-level immutable-file claim; callers must
    preserve their existing read-only bind and reverify before dispatch.
    """
    if set(expected_sha256) != set(BRIDGE_MODULES):
        raise ValueError('exact_bridge_closure_hashes_required')
    if any(not isinstance(v, str) or len(v) != 64 or
           any(c not in '0123456789abcdef' for c in v)
           for v in expected_sha256.values()):
        raise ValueError('invalid_bridge_source_hash')
    destination = Path(destination)
    if not destination.is_absolute() or destination.name in ('', '.', '..'):
        raise ValueError('fresh_absolute_destination_required')
    source_fd = parent_fd = destination_fd = None
    try:
        source_fd = _directory(source_dir)
        parent_fd = _directory(destination.parent)
        os.mkdir(destination.name, mode=0o700, dir_fd=parent_fd)
        destination_fd = os.open(destination.name,
            os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_fd)
        root_identity = os.fstat(destination_fd)
        records = {}
        total = 0
        for name in BRIDGE_MODULES:
            data, source = _source(source_fd, name, expected_sha256[name])
            total += len(data)
            if total > MAX_TOTAL_BYTES:
                raise ValueError('bridge_closure_too_large')
            out_fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                             0o600, dir_fd=destination_fd)
            try:
                view = memoryview(data)
                while view:
                    count = os.write(out_fd, view)
                    if count <= 0:
                        raise OSError('bridge_copy_incomplete')
                    view = view[count:]
                os.fsync(out_fd)
                os.fchmod(out_fd, 0o444)
            finally:
                os.close(out_fd)
            copied, copy = _source(destination_fd, name, expected_sha256[name])
            if copied != data:
                raise ValueError('bridge_copy_bytes_changed')
            records[name] = dict(source=source, copy=copy, bytes=len(data), mode='0444')
        # Revalidate the entire source epoch after copying, not just each leaf.
        for name in BRIDGE_MODULES:
            _, current = _source(source_fd, name, expected_sha256[name])
            if current != records[name]['source']:
                raise ValueError('bridge_source_epoch_changed')
        for name in BRIDGE_MODULES:
            _, current_copy = _source(destination_fd, name, expected_sha256[name])
            if current_copy != records[name]['copy']:
                raise ValueError('bridge_copy_epoch_changed')
            if os.stat(name, dir_fd=destination_fd, follow_symlinks=False).st_mode & 0o777 != 0o444:
                raise ValueError('bridge_copy_mode_changed')
        if set(os.listdir(destination_fd)) != set(BRIDGE_MODULES):
            raise ValueError('bridge_destination_extra_files')
        named_root = os.stat(destination.name, dir_fd=parent_fd, follow_symlinks=False)
        if (named_root.st_dev, named_root.st_ino) != (root_identity.st_dev, root_identity.st_ino):
            raise ValueError('bridge_destination_root_changed')
        _logical_directory_matches(source_dir, source_fd)
        _logical_directory_matches(destination.parent, parent_fd)
        _logical_directory_matches(destination, destination_fd)
        os.fchmod(destination_fd, 0o555)
        os.fsync(destination_fd)
        return dict(root=str(destination), root_device=root_identity.st_dev,
                    root_inode=root_identity.st_ino, mode='0555', files=records,
                    total_bytes=total, retained_owned_staging=True,
                    requires_existing_readonly_mount=True)
    finally:
        primary = sys.exc_info()[1]
        cleanup = []
        for fd in (destination_fd, parent_fd, source_fd):
            if fd is not None:
                try:
                    os.close(fd)
                except BaseException as error:
                    cleanup.append(error)
        if cleanup:
            errors = ([primary] if primary is not None else []) + cleanup
            raise BaseExceptionGroup('bridge_staging_cleanup_failures', errors)
