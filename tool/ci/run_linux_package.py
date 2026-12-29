#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Exact Linux package selectors; build retains the legacy preparation policy."""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import uuid
from urllib.parse import unquote, urljoin, urlparse

ROOT = Path(__file__).resolve().parents[2]
# This is the legacy suite, in order. Container-native/CMake checks remain
# inside build_linux.dart; moving them to portable discovery would weaken it.
TASKS = {
    'python': ['python3', '-m', 'unittest', 'discover', '-s', 'tool/linux',
               '-p', 'test_*.py'],
    'build': ['dart', 'run', 'tool/build_linux.dart', '--debug'],
}
LEGACY = [
    ['python3', '-m', 'unittest', 'discover', '-s', 'tool/linux', '-p', 'test_*.py'],
    ['dart', 'run', 'tool/build_linux.dart', '--debug'],
]


def validate_partition(selectors):
    """Reject omissions, duplicates and unknown selectors, not just set drift."""
    if Counter(selectors) != Counter(TASKS.keys()):
        raise ValueError('Linux package selectors must cover python and build exactly once')
    if list(TASKS.values()) != LEGACY:
        raise ValueError('Linux package selectors differ from the legacy commands')


def test_ids(suite):
    for child in suite:
        if isinstance(child, unittest.TestSuite):
            yield from test_ids(child)
        else:
            yield child.id()


def inventory(root=ROOT):
    validate_partition(list(TASKS))
    # Discover the very same suite as the old command, with the same loader.
    suite = unittest.TestLoader().discover(str(root / 'tool/linux'), pattern='test_*.py')
    ids = list(test_ids(suite))
    if not ids or len(ids) != len(set(ids)) or any('_FailedTest.' in i for i in ids):
        raise ValueError('Linux Python discovery is empty, duplicated or failed')
    return {'selectors': TASKS, 'python_test_ids': ids,
            'build_includes': ['native storage contracts', 'CMake bundle policy',
                               'Flutter debug build', 'deb', 'RPM', 'AppImage']}


def copy_workspace(source, target):
    # Never hardlink mutable source or carry cached compiler/plugin outputs.
    def ignored(directory, names):
        excluded = {'.git', 'node_modules', '.next', '__pycache__', '.venv'}
        if Path(directory) == source:
            excluded.update({'.dart_tool', 'build', 'releases'})
        if Path(directory) == source / 'linux/flutter':
            excluded.add('ephemeral')
        return excluded.intersection(names)

    shutil.copytree(source, target, symlinks=True, ignore=ignored)
    config = json.loads((source / '.dart_tool/package_config.json').read_text())
    for package in config['packages']:
        resolved = (source / '.dart_tool/package_config.json').as_uri()
        location = Path(unquote(urlparse(urljoin(resolved, package['rootUri'])).path))
        try:
            package['rootUri'] = (target / location.relative_to(source)).as_uri()
        except ValueError:
            package['rootUri'] = location.as_uri()
    (target / '.dart_tool').mkdir()
    (target / '.dart_tool/package_config.json').write_text(json.dumps(config))
    # Flutter's PackageGraph loads dependency names/edges from this sibling
    # file, then obtains paths from the relocated package_config above. The
    # graph itself has no package paths.
    shutil.copyfile(source / '.dart_tool/package_graph.json',
                    target / '.dart_tool/package_graph.json')
    plugins = target / '.flutter-plugins-dependencies'
    if plugins.exists():
        def relocate(value):
            if isinstance(value, str) and value.startswith(str(source) + '/'):
                return str(target) + value[len(str(source)):]
            if isinstance(value, list):
                return [relocate(item) for item in value]
            if isinstance(value, dict):
                return {key: relocate(item) for key, item in value.items()}
            return value
        metadata = relocate(json.loads(plugins.read_text()))
        plugins.write_text(json.dumps(metadata))
        # Native contracts run before Flutter build regenerates ephemeral files.
        # Recreate only the plugin source links needed for their headers (not
        # cached engine/compiler outputs), using the relocated plugin paths.
        linux_plugins = metadata.get('plugins', {}).get('linux', [])
        if linux_plugins:
            links = target / 'linux/flutter/ephemeral/.plugin_symlinks'
            links.mkdir(parents=True)
            for plugin in linux_plugins:
                (links / plugin['name']).symlink_to(
                    plugin['path'], target_is_directory=True)


def run_task(selector, root=ROOT, run=subprocess.run):
    if selector == 'python':
        return run(TASKS[selector], cwd=root, check=False).returncode
    scratch = root / 'build/gate-linux-package'
    scratch.mkdir(parents=True, exist_ok=True)
    # Retain workspace/archive/logs as run evidence, also on failure. mkdtemp
    # makes simultaneous attempts independent without caller-supplied names.
    lane = Path(tempfile.mkdtemp(prefix='build-', dir=scratch))
    workspace = lane / 'workspace'
    copy_workspace(root, workspace)
    image = 'localhost/unboundchat-linux-toolchain:gate-' + uuid.uuid4().hex
    temporary = lane / 'tmp'
    temporary.mkdir()
    env = {**os.environ, 'UNBOUND_LINUX_ARCHIVE_ROOT': str(lane / 'archive'),
           'UNBOUND_LINUX_TOOLCHAIN_IMAGE': image, 'TMPDIR': str(temporary)}
    print(json.dumps({'workspace': str(workspace), 'archive': env['UNBOUND_LINUX_ARCHIVE_ROOT'],
                      'image': image}), flush=True)
    try:
        return run(TASKS[selector], cwd=workspace, env=env, check=False).returncode
    finally:
        # A private tag is the only container-store publication owned here.
        # Podman run --rm already assigns unique container identities.
        try:
            result = run([env.get('PODMAN', 'podman'), 'image', 'rm', image],
                         cwd=workspace, check=False)
            if result.returncode:
                print('Private toolchain image cleanup failed: ' + image, file=sys.stderr)
        except OSError as error:
            print('Private toolchain image cleanup unavailable: ' + type(error).__name__,
                  file=sys.stderr)


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--task', required=True, choices=['all', *TASKS, 'inventory'])
    args = parser.parse_args(arguments)
    validate_partition(list(TASKS))
    if args.task == 'inventory':
        print(json.dumps(inventory(), indent=2))
        return 0
    for selector in TASKS if args.task == 'all' else [args.task]:
        code = run_task(selector)
        if code:
            return code
    return 0


if __name__ == '__main__':
    sys.exit(main())
