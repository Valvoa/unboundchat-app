# SPDX-License-Identifier: MIT
"""Offline Flutter snapshot: generated output never shares the gate's app tree."""
import json
from pathlib import Path
import shutil
from urllib.parse import urljoin

# The suite config `flutter test` loads from test/, then the helpers it imports,
# directly or through each other. Without one of them the snapshot does not
# compile; WorkspaceIsolation follows the imports and names the missing file.
SUITE_CONFIG_FILES = [
    'test/flutter_test_config.dart',
    'test/helpers/deployment_fixtures.dart',
    'test/helpers/public_copy.dart',
]


def prepare(repo, destination):
    destination.mkdir(parents=True, exist_ok=True)
    # Refresh source bytes while retaining only this harness's warm compiler
    # cache. Never symlink lib/, .dart_tool/ or build/ back into the gate tree.
    for name in ['lib', 'assets', 'packages']:
        source = repo / name
        target = destination / name
        if target.exists():
            shutil.rmtree(target)
        if source.exists():
            shutil.copytree(source, target)
    for name in ['pubspec.yaml', 'pubspec.lock', '.flutter-plugins-dependencies', 'analysis_options.yaml']:
        if (repo / name).exists():
            shutil.copyfile(repo / name, destination / name)
    tests = destination / 'test/unit/services/e2e/cross_stack'
    tests.mkdir(parents=True, exist_ok=True)
    for name in ['hosted_test.dart', 'hosted_readd.dart', 'live_app.dart']:
        shutil.copyfile(repo / 'test/unit/services/e2e/cross_stack' / name, tests / name)
    for name in SUITE_CONFIG_FILES:
        (destination / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(repo / name, destination / name)
    config_path = repo / '.dart_tool/package_config.json'
    config = json.loads(config_path.read_text())
    for package in config['packages']:
        absolute = urljoin(config_path.as_uri(), package['rootUri'])
        if package['name'] == 'unboundchat':
            absolute = destination.as_uri() + '/'
        elif absolute.startswith((repo / 'packages').as_uri() + '/'):
            absolute = destination.as_uri() + absolute[len(repo.as_uri()):]
        package['rootUri'] = absolute
    dart_tool = destination / '.dart_tool'
    dart_tool.mkdir(exist_ok=True)
    (dart_tool / 'package_config.json').write_text(json.dumps(config) + '\n')
    # Native assets hooks need the resolved dependency graph, not pub get.
    for name in ['package_graph.json', 'version']:
        if (repo / '.dart_tool' / name).exists():
            shutil.copyfile(repo / '.dart_tool' / name, dart_tool / name)
    return destination
