# SPDX-License-Identifier: MIT
"""Verify the reviewed public Linux browser payload before package promotion."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import stat
import tarfile

LOCK = Path(__file__).with_name('browser_runtime.json')
EXECUTABLE = 'headless_shell'
BUNDLED_EXECUTABLE = 'chrome-headless-shell'

NODE_VERSION = '24.21.0'
NODE_SHA256 = 'fd8e59d5a511510f6a298afb548f18c7d2b1be404d8b4a27d94fbe49f56cb2d6'
PLAYWRIGHT_VERSION = '1.63.0'
PLAYWRIGHT_SHA512 = 'rYCsBF/M5HjUch52bbtVONEFjv6Xu8sm8h72dNlR5bzIE1fvC/bxgspzkjSfU+MweEMmPM8KJebG6nnyxo5mCg=='


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(256 * 1024), b''):
            value.update(chunk)
    return value.hexdigest()


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError('Duplicate runtime manifest field.')
        result[key] = value
    return result


def load_lock(path=LOCK):
    lock = json.loads(path.read_text(), object_pairs_hook=_unique_object)
    if lock.get('schema') != 1 or lock.get('platform') != 'linux-x64':
        raise ValueError('Unsupported browser runtime lock.')
    if (lock.get('notices', {}).get('complete') is not True or
            not lock.get('notices', {}).get('files')):
        raise ValueError('Reviewed complete Chromium notices are required.')
    if lock.get('upstreamCommit') != '971a7443b0c9b0a9b2860529b33331b76077ec62':
        raise ValueError('Unreviewed Chromium source identity.')
    return lock


def _relative(value):
    if not isinstance(value, str):
        raise ValueError('Invalid runtime payload path.')
    path = PurePosixPath(value)
    if (not value or value in ('.', '..') or path.is_absolute() or
            '..' in path.parts or '.' in path.parts or str(path) != value or
            '\\' in value or '\x00' in value):
        raise ValueError('Invalid runtime payload path.')
    return path


def _files(root):
    if root.is_symlink() or not root.is_dir():
        raise ValueError('Runtime must be an owned regular directory.')
    for parent in root.parents:
        if parent.is_symlink():
            raise ValueError('Runtime directory has a symlink ancestor.')
    files = set()
    for directory, names, entries in os.walk(root, followlinks=False):
        for name in [*names, *entries]:
            path = Path(directory) / name
            mode = path.lstat().st_mode
            if stat.S_ISLNK(mode) or not (stat.S_ISDIR(mode) or stat.S_ISREG(mode)):
                raise ValueError('Unsupported runtime file type.')
            if stat.S_ISREG(mode):
                files.add(path.relative_to(root).as_posix())
    return files


def _verify_files(root, expected, actual):
    if actual != set(expected):
        raise ValueError('Runtime payload membership mismatch.')
    for relative, pinned in expected.items():
        path = root / str(_relative(relative))
        for parent in path.parents:
            if parent.is_symlink():
                raise ValueError('Runtime file has a symlink ancestor.')
        info = path.lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_size != pinned['bytes'] or
                digest(path) != pinned['sha256']):
            raise ValueError('Runtime payload bytes differ from reviewed lock.')
        # Public packaging normalizes executable/data modes; do not propagate
        # mutable source image ownership or setuid permissions.
        if info.st_mode & (stat.S_ISUID | stat.S_ISGID | stat.S_ISVTX):
            raise ValueError('Unsafe public runtime mode.')
        if pinned.get('executable') and not info.st_mode & stat.S_IXUSR:
            raise ValueError('Required runtime executable is not executable.')


def verify_input(root, lock):
    expected = dict(lock['payload'])
    expected['PROVENANCE.json'] = lock['exportProvenance']
    _verify_files(root, expected, _files(root))
    provenance = json.loads((root / 'PROVENANCE.json').read_text(),
                            object_pairs_hook=_unique_object)
    if (provenance.get('upstreamCommit') != lock['upstreamCommit'] or
            provenance.get('patchedSourceSha256') != lock['patchedSourceSha256'] or
            provenance.get('gnArgs') != lock['gnArgs'] or
            provenance.get('payload') != {
                key: {name: value[name] for name in ('bytes', 'sha256')}
                for key, value in lock['payload'].items()}):
        raise ValueError('Runtime source/export provenance mismatch.')


def verify_source_inputs(root, lock):
    for relative, pin in lock['helpers'].items():
        source = root / 'linux/browser' / relative
        if source.is_symlink() or digest(source) != pin['sha256']:
            raise ValueError('Browser helper differs from reviewed runtime lock.')
    for relative, pin in lock['notices']['files'].items():
        if digest(root / 'tool/linux/chromium-notices' / relative) != pin['sha256']:
            raise ValueError('Reviewed Chromium notices source differs.')


def _archive_files(archive, prefix, selected=lambda name: True):
    expected = {}
    with tarfile.open(archive) as source:
        for member in source:
            if member.isdir() and member.name.rstrip('/') == prefix.rstrip('/'):
                continue
            if not member.name.startswith(prefix):
                raise ValueError('Unexpected execution archive prefix.')
            relative = member.name[len(prefix):]
            if not relative or not selected(relative):
                continue
            _relative(relative)
            if member.isdir():
                continue
            if not member.isfile() or relative in expected:
                raise ValueError('Unsupported execution archive member.')
            with source.extractfile(member) as stream:
                value = hashlib.sha256()
                for chunk in iter(lambda: stream.read(256 * 1024), b''):
                    value.update(chunk)
            expected[relative] = {'bytes': member.size, 'sha256': value.hexdigest(),
                                  'executable': bool(member.mode & 0o111)}
    if not expected:
        raise ValueError('Empty execution archive.')
    return expected


def verify_execution_dependencies(browser):
    # Archives are authenticated by source pins, never by a mutable bundle receipt.
    archives = browser / 'execution-archives'
    _files(archives)
    node = archives / 'node.tar.xz'
    core = archives / 'playwright-core.tgz'
    if digest(node) != NODE_SHA256:
        raise ValueError('Node archive checksum mismatch.')
    value = hashlib.sha512()
    with core.open('rb') as stream:
        for chunk in iter(lambda: stream.read(256 * 1024), b''):
            value.update(chunk)
    if base64.b64encode(value.digest()).decode() != PLAYWRIGHT_SHA512:
        raise ValueError('Playwright archive checksum mismatch.')
    node_files = _archive_files(node, f'node-v{NODE_VERSION}-linux-x64/',
                                lambda name: '/' not in name or name == 'bin/node')
    if 'bin/node' not in node_files or not node_files['bin/node']['executable']:
        raise ValueError('Pinned Node executable missing.')
    _verify_files(browser / 'runtime', node_files, _files(browser / 'runtime'))
    core_files = _archive_files(core, 'package/')
    if not {'package.json', 'browsers.json', 'index.js'} <= core_files.keys():
        raise ValueError('Pinned Playwright entrypoints missing.')
    installed = browser / 'node_modules/playwright-core'
    _verify_files(installed, core_files, _files(installed))
    if json.loads((installed / 'package.json').read_text())['version'] != PLAYWRIGHT_VERSION:
        raise ValueError('Pinned Playwright version mismatch.')


def verify_bundle(browser, lock_path=LOCK):
    lock = load_lock(lock_path)
    lock_digest = digest(lock_path)
    installed_lock = browser / 'runtime-lock.json'
    if (not installed_lock.is_file() or installed_lock.is_symlink() or
            digest(installed_lock) != lock_digest):
        raise ValueError('Installed runtime lock does not match reviewed source.')
    chromium = browser / 'chromium/chrome-headless-shell-linux64'
    expected = {BUNDLED_EXECUTABLE if key == EXECUTABLE else key: value
                for key, value in lock['payload'].items()}
    expected['PROVENANCE.json'] = lock['exportProvenance']
    _verify_files(chromium, expected, _files(chromium))
    for relative, pin in lock['helpers'].items():
        path = browser / str(_relative(relative))
        _verify_files(path.parent, {path.name: pin}, {path.name})
    for relative, pin in lock['notices']['files'].items():
        path = browser / str(_relative(relative))
        if path.is_symlink() or not path.is_file():
            raise ValueError('Complete public Chromium notices are missing.')
        _verify_files(path.parent, {path.name: pin}, {path.name})
    versions = json.loads((browser / 'runtime-versions.json').read_text(),
                          object_pairs_hook=_unique_object)
    if (versions.get('browserRuntimeLockSha256') != lock_digest or
            versions.get('chromiumExecutableSha256') != lock['payload'][EXECUTABLE]['sha256']):
        raise ValueError('Installed browser identity receipt mismatch.')
    verify_execution_dependencies(browser)
    return lock


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--bundle', type=Path)
    mode.add_argument('--check-source', action='store_true')
    parser.add_argument('--lock', type=Path, default=LOCK)
    arguments = parser.parse_args(argv)
    if arguments.check_source:
        verify_source_inputs(Path(__file__).resolve().parents[2], load_lock(arguments.lock))
        print('Browser source inputs match the reviewed runtime lock.')
    else:
        verify_bundle(arguments.bundle, arguments.lock)


if __name__ == '__main__':
    main()
