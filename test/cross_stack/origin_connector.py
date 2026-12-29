# SPDX-License-Identifier: MIT
"""Optional offline connector export using loose objects; never executes git."""
from pathlib import Path
import hashlib
import zlib


class OfflineExportUnavailable(Exception):
    pass


def export(repo, destination):
    pointer = (repo / '.git').read_text().strip()
    if not pointer.startswith('gitdir: '):
        raise OfflineExportUnavailable('worktree_gitdir_unavailable')
    gitdir = (repo / pointer[8:]).resolve()
    common = (gitdir / (gitdir / 'commondir').read_text().strip()).resolve()
    ref = common / 'refs/remotes/origin/master'
    if ref.exists():
        revision = ref.read_text().strip()
    else:
        revisions = [line.split()[0] for line in (common / 'packed-refs').read_text().splitlines()
                     if line.endswith(' refs/remotes/origin/master')]
        if len(revisions) != 1:
            raise OfflineExportUnavailable('origin_master_ref_unavailable')
        revision = revisions[0]

    def read(oid, expected):
        path = common / 'objects' / oid[:2] / oid[2:]
        if not path.is_file():
            raise OfflineExportUnavailable('required_object_packed_no_installed_reader')
        data = zlib.decompress(path.read_bytes())
        if hashlib.sha1(data).hexdigest() != oid:
            raise OfflineExportUnavailable('object_integrity_failed')
        header, body = data.split(b'\0', 1)
        if header != f'{expected} {len(body)}'.encode():
            raise OfflineExportUnavailable('object_type_mismatch')
        return body

    def entries(oid):
        body = read(oid, 'tree')
        while body:
            entry, rest = body.split(b'\0', 1)
            mode, name = entry.split(b' ', 1)
            yield mode, name.decode(), rest[:20].hex()
            body = rest[20:]

    tree = read(revision, 'commit').splitlines()[0].split()[1].decode()
    connector = next((oid for _, name, oid in entries(tree) if name == 'connector'), None)
    if connector is None:
        raise OfflineExportUnavailable('connector_tree_unavailable')
    # Collect first: a packed dependency leaves no partial source export.
    files = {}

    def walk(oid, prefix=''):
        for mode, name, child in entries(oid):
            if name in ('.', '..') or '/' in name:
                raise OfflineExportUnavailable('unsafe_tree_path')
            path = prefix + name
            if mode == b'40000':
                walk(child, path + '/')
            elif mode in (b'100644', b'100755'):
                files[path] = read(child, 'blob')
            else:
                raise OfflineExportUnavailable('unsupported_tree_entry')

    walk(connector)
    destination.mkdir(parents=True, exist_ok=True)
    for name, body in files.items():
        path = destination / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(body)
    return {'revision': revision, 'fileCount': len(files), 'method': 'verified_loose_objects_no_git'}
