#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Prepare the pinned browser runtime for a Linux application bundle."""
import argparse
import base64
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import time
import urllib.request

from verify_browser_runtime import (LOCK, NODE_VERSION, NODE_SHA256,
                                    PLAYWRIGHT_VERSION, PLAYWRIGHT_SHA512,
                                    digest, load_lock, verify_bundle, verify_input,
                                    verify_source_inputs)

CHROMIUM_REVISION = '1243'
CHROMIUM_VERSION = '153.0.8010.12'
ROOT = Path(__file__).resolve().parents[2]
NODE_ARCHIVE_MAX_BYTES = 128 * 1024 * 1024
NODE_REQUEST_TIMEOUT_SECONDS = 15
NODE_TRANSFER_DEADLINE_SECONDS = 120
NODE_CACHE_LOCK_TIMEOUT_SECONDS = 180


def _archive_digest(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(64 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def ensure_node_archive(cache: Path) -> Path:
    """Return only verified bytes; serialize publishers on a retained lock inode.

    The Linux cache directory is private to the build owner. Each download has
    a unique partial name, bounded bytes, socket timeout and transfer deadline.
    A corrupt warm entry is evicted and downloaded once; invalid new bytes are
    never promoted. A later invocation can retry after a failed transfer.
    """
    cache.mkdir(parents=True, exist_ok=True)
    archive = cache / f'node-v{NODE_VERSION}-linux-x64.tar.xz'
    with (cache / f'{archive.name}.lock').open('a+b') as lock:
        lock_deadline = None
        while True:
            try:
                fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                now = time.monotonic()
                if lock_deadline is None:
                    lock_deadline = now + NODE_CACHE_LOCK_TIMEOUT_SECONDS
                elif now >= lock_deadline:
                    raise TimeoutError('Node cache owner did not settle')
                time.sleep(0.05)
        if archive.exists():
            if _archive_digest(archive) == NODE_SHA256:
                return archive
            archive.unlink()
        descriptor, partial_name = tempfile.mkstemp(
            prefix=f'.{archive.name}.', suffix='.download', dir=cache)
        partial = Path(partial_name)
        try:
            started = time.monotonic()
            total = 0
            with os.fdopen(descriptor, 'wb') as target:
                with urllib.request.urlopen(
                        f'https://nodejs.org/dist/v{NODE_VERSION}/{archive.name}',
                        timeout=NODE_REQUEST_TIMEOUT_SECONDS) as response:
                    while True:
                        if time.monotonic() - started >= NODE_TRANSFER_DEADLINE_SECONDS:
                            raise TimeoutError('Node transfer deadline exceeded')
                        chunk = response.read(64 * 1024)
                        if time.monotonic() - started >= NODE_TRANSFER_DEADLINE_SECONDS:
                            raise TimeoutError('Node transfer deadline exceeded')
                        if not chunk:
                            break
                        total += len(chunk)
                        if total > NODE_ARCHIVE_MAX_BYTES:
                            raise ValueError('Node archive exceeds download limit')
                        target.write(chunk)
                target.flush()
                os.fsync(target.fileno())
            if _archive_digest(partial) != NODE_SHA256:
                raise SystemExit('Node archive checksum mismatch.')
            partial.replace(archive)
            return archive
        finally:
            partial.unlink(missing_ok=True)


def validate_code_helpers(stage: Path):
    for name in ('sandbox.mjs', 'code_process_owner.mjs'):
        if not (stage / name).is_file():
            raise SystemExit(f'Code sandbox helper is missing from bundle: {name}')


def prepare(output: Path, cache: Path, chromium_runtime: Path | None = None):
    if output.exists():
        raise SystemExit('Output already exists; choose a new staging directory.')
    # Refuse unsafe stock Chromium before any network or staging side effect.
    lock = load_lock()
    selected = chromium_runtime or (
        Path(os.environ['UNBOUND_CHROMIUM_RUNTIME'])
        if os.environ.get('UNBOUND_CHROMIUM_RUNTIME') else
        cache / 'qualified-chromium' / digest(LOCK))
    verify_input(selected, lock)
    verify_source_inputs(ROOT, lock)
    helper = ROOT / 'linux/browser'
    notices = ROOT / 'tool/linux/chromium-notices'
    archive = ensure_node_archive(cache)
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='browser-stage-', dir=output.parent) as temporary:
        stage = Path(temporary)
        with tarfile.open(archive) as bundle:
            bundle.extractall(stage, filter='data')
        runtime = stage / f'node-v{NODE_VERSION}-linux-x64'
        runtime.rename(stage / 'runtime')
        runtime = stage / 'runtime'
        node = runtime / 'bin/node'
        shutil.copy2(helper / 'package.json', stage)
        shutil.copy2(helper / 'package-lock.json', stage)
        for source in helper.glob('*.mjs'):
            shutil.copy2(source, stage)
        for name in ('launch.sh', 'chromium.sh'):
            shutil.copy2(helper / name, stage / name)
            (stage / name).chmod(0o755)
        validate_code_helpers(stage)
        subprocess.run([str(node), str(runtime / 'lib/node_modules/npm/bin/npm-cli.js'),
                        'ci', '--cache', str(stage / '.npm'), '--omit=dev', '--ignore-scripts', '--no-audit', '--no-fund'], cwd=stage, check=True)
        # Preserve authenticated inputs for offline byte verification at every
        # later promotion; a bundle-local hash receipt cannot authenticate itself.
        archives = stage / 'execution-archives'
        archives.mkdir()
        shutil.copyfile(archive, archives / 'node.tar.xz')
        integrity = base64.b64decode(PLAYWRIGHT_SHA512).hex()
        cached_core = stage / '.npm/_cacache/content-v2/sha512' / integrity[:2] / integrity[2:4] / integrity[4:]
        shutil.copyfile(cached_core, archives / 'playwright-core.tgz')
        shutil.rmtree(stage / '.npm')
        core = stage / 'node_modules/playwright-core'
        package = json.loads((core / 'package.json').read_text())
        browser = next(entry for entry in json.loads((core / 'browsers.json').read_text())['browsers']
                       if entry['name'] == 'chromium-headless-shell')
        if (package['version'], browser['revision'], browser['browserVersion']) != (
                PLAYWRIGHT_VERSION, CHROMIUM_REVISION, CHROMIUM_VERSION):
            raise SystemExit('Pinned browser versions do not agree.')
        chromium = stage / 'chromium/chrome-headless-shell-linux64'
        shutil.copytree(selected, chromium)
        (chromium / 'headless_shell').rename(chromium / 'chrome-headless-shell')
        shutil.copy2(LOCK, stage / 'runtime-lock.json')
        for relative in lock['notices']['files']:
            target = stage / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(notices / relative, target)
        # npm is a build tool; only Node and its license are needed at runtime.
        shutil.rmtree(runtime / 'lib')
        shutil.rmtree(runtime / 'include')
        shutil.rmtree(runtime / 'share')
        for entry in (runtime / 'bin').iterdir():
            if entry.name != 'node':
                entry.unlink()
        (stage / 'runtime-versions.json').write_text(json.dumps({
            'node': NODE_VERSION, 'nodeArchiveSha256': NODE_SHA256,
            'playwrightCore': PLAYWRIGHT_VERSION,
            'chromium': CHROMIUM_VERSION, 'chromiumRevision': CHROMIUM_REVISION,
            'browserFlavor': 'qualified-original-response-headless-shell',
            'sandboxRequired': True,
            'browserRuntimeLockSha256': digest(LOCK),
            'chromiumExecutableSha256': lock['payload']['headless_shell']['sha256'],
        }, indent=2) + '\n')
        verify_bundle(stage)
        stage.chmod(0o755)
        stage.rename(output)
    print(f'Prepared sandbox-required browser runtime: {output}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--cache', type=Path, default=ROOT / 'build/linux-browser-cache')
    parser.add_argument('--chromium-runtime', type=Path,
                        help='Reviewed exported original-response Chromium payload; no stock fallback.')
    args = parser.parse_args()
    prepare(args.output.resolve(), args.cache.resolve(), args.chromium_runtime)
