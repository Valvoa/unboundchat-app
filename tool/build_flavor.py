#!/usr/bin/env python3
"""Generate reviewed pub profiles, then select one in a clean isolated copy.

No resolver, build, download or network command runs here. Profile paths are
relative to the app root, NOT to build_profiles/<profile>. Install them only
through staging. Native/Dart call-site migration is still required for FOSS.
"""

import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import sys
from urllib.parse import unquote, urlparse

from check_foss_artifact import denied_package, check_project


PROFILES = ('play', 'foss')
MARKER = '.unbound-build-profile.json'
GENERATED = ('.dart_tool', 'build', '.flutter-plugins', '.flutter-plugins-dependencies')
REGISTRANTS = (
    'GeneratedPluginRegistrant.java', 'GeneratedPluginRegistrant.h',
    'GeneratedPluginRegistrant.m', 'GeneratedPluginRegistrant.swift',
    'generated_plugin_registrant.cc', 'generated_plugin_registrant.h',
    'generated_plugins.cmake', 'dart_plugin_registrant.dart',
)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def dependency_names(source, section='dependencies'):
    """Read only our constrained, block-style pubspec dependency sections."""
    block = re.search(rf'^{section}:\s*\n(.*?)(?=^\S|\Z)', source, re.M | re.S)
    return set(re.findall(r'^  ([a-zA-Z0-9_]+):', block[1], re.M)) if block else set()


def manifest_for(source, profile):
    """Preserve all common assets/settings and only remove denied entries."""
    if profile not in PROFILES:
        raise ValueError('Unknown distribution')
    if 'path: packages/platform_play' not in source:
        raise ValueError('Root pubspec must remain the Play development graph')
    if profile == 'play':
        return source
    lines = source.replace('path: packages/platform_play', 'path: packages/platform_foss').splitlines(True)
    output = []
    section = None
    skipping_entry = False
    for line in lines:
        top = re.match(r'^(\w+):', line)
        if top:
            section = top[1]
            skipping_entry = False
        if section == 'sentry':
            continue
        entry = re.match(r'^  (\w+):', line)
        if entry:
            skipping_entry = section in (
                'dependencies', 'dev_dependencies', 'dependency_overrides') and denied_package(entry[1])
        if skipping_entry:
            continue
        output.append(line)
    return ''.join(output)


def lock_blocks(source):
    match = re.fullmatch(r'(.*?^packages:\n)(.*?)(^sdks:\n.*)', source, re.M | re.S)
    if not match:
        raise ValueError('Unsupported pub lockfile layout')
    blocks = dict(re.findall(r'^  (\w+):\n(.*?)(?=^  \w+:\n|\Z)', match[2], re.M | re.S))
    if not blocks:
        raise ValueError('Empty pub lockfile')
    return match[1], blocks, match[3]


def profile_lock(source, manifest, graph, profile, extra=None):
    header, blocks, tail = lock_blocks(source)
    direct = dependency_names(manifest)
    dev = dependency_names(manifest, 'dev_dependencies')
    nodes = {node['name']: node for node in graph['packages']}
    root = nodes.get('unboundchat', {})
    if profile == 'play' and (set(root.get('dependencies', [])) != direct or
                              set(root.get('devDependencies', [])) != dev):
        raise ValueError('Stale package graph; resolve the root Play manifest first')
    # FOSS-only resolution is reviewed separately; never walk Play edges.
    if profile == 'foss':
        nodes['unbound_platform'] = {'dependencies': ['platform_api']}
        if extra:
            nodes.update(extra['nodes'])
            blocks.update(extra['blocks'])
    pending = list(direct | dev)
    reachable = set()
    while pending:
        name = pending.pop()
        if name in reachable:
            continue
        if name not in nodes or name not in blocks:
            raise ValueError(f'Incomplete resolved graph: {name}')
        if profile == 'foss' and denied_package(name):
            raise ValueError(f'Forbidden transitive FOSS dependency: {name}')
        reachable.add(name)
        pending.extend(nodes[name].get('dependencies', []))
    if profile == 'play':
        # Preserve pub's override classifications and exact development lock.
        return source
    result = header
    for name in sorted(reachable):
        block = blocks[name]
        classification = '"direct main"' if name in direct else '"direct dev"' if name in dev else 'transitive'
        if 'dependency: "direct overridden"' not in block:
            block = re.sub(r'^    dependency: .*$', f'    dependency: {classification}', block, flags=re.M)
        if profile == 'foss' and name == 'unbound_platform':
            block = block.replace('packages/platform_play', 'packages/platform_foss')
        result += f'  {name}:\n{block}'
    return result + tail


def inputs(root):
    names = ['pubspec.yaml', 'pubspec.lock', 'tool/build_flavor.py', 'tool/check_foss_artifact.py']
    names += [f'packages/platform_{package}/pubspec.yaml' for package in ('api', 'play', 'foss')]
    receipt = root / 'build_profiles/foss/resolution.json'
    if receipt.exists():
        names.append('build_profiles/foss/resolution.json')
    return {name: digest((root / name).read_bytes()) for name in names}


def reviewed_foss_resolution(root):
    root = Path(root)
    manifest = (root / 'packages/platform_foss/pubspec.yaml').read_text()
    receipt = root / 'build_profiles/foss/resolution.json'
    if not receipt.exists():
        if dependency_names(manifest) != {'platform_api'}:
            raise ValueError('Missing reviewed FOSS-only resolution')
        return None
    extra = json.loads(receipt.read_text())
    if set(extra['nodes']['unbound_platform']['dependencies']) != dependency_names(manifest):
        raise ValueError('Stale FOSS-only resolution: adapter dependencies changed')
    if not re.search(r'^  unifiedpush: 6\.2\.0$', manifest, re.M):
        raise ValueError('Approved UnifiedPush manifest pin mismatch')
    return extra


def generate(root):
    root = Path(root)
    source = (root / 'pubspec.yaml').read_text()
    lock = (root / 'pubspec.lock').read_text()
    graph = json.loads((root / '.dart_tool/package_graph.json').read_text())
    # Validate the original graph even when generating only FOSS differences.
    profile_lock(lock, source, graph, 'play')
    foss_extra = reviewed_foss_resolution(root)
    for profile in PROFILES:
        manifest = manifest_for(source, profile)
        extra = foss_extra if profile == 'foss' else None
        selected_lock = profile_lock(lock, manifest, graph, profile, extra)
        directory = root / 'build_profiles' / profile
        directory.mkdir(parents=True, exist_ok=True)
        (directory / 'pubspec.yaml').write_bytes(manifest.encode())
        (directory / 'pubspec.lock').write_bytes(selected_lock.encode())
        metadata = {'profile': profile, 'inputs': inputs(root),
                    'manifest_sha256': digest(manifest.encode()),
                    'lock_sha256': digest(selected_lock.encode())}
        (directory / 'profile.json').write_text(json.dumps(metadata, indent=2) + '\n')


def adopt_foss_stage(root, stage_root):
    """Import only the approved FOSS closure; shared pins cannot drift."""
    root, stage_root = Path(root), Path(stage_root)
    if (stage_root / 'pubspec.yaml').read_text() != manifest_for((root / 'pubspec.yaml').read_text(), 'foss'):
        raise ValueError('Resolved FOSS manifest mismatch')
    graph = json.loads((stage_root / '.dart_tool/package_graph.json').read_text())
    nodes = {n['name']: n for n in graph['packages']}
    if set(nodes['unbound_platform']['dependencies']) != dependency_names((root / 'packages/platform_foss/pubspec.yaml').read_text()):
        raise ValueError('Resolved FOSS adapter dependencies mismatch')
    _, original, _ = lock_blocks((root / 'pubspec.lock').read_text())
    _, resolved, _ = lock_blocks((stage_root / 'pubspec.lock').read_text())
    allowed = set()
    pending = ['unifiedpush']
    while pending:
        name = pending.pop()
        if name in allowed:
            continue
        allowed.add(name)
        pending.extend(nodes[name].get('dependencies', []))
    extras = set(resolved) - set(original)
    if not extras <= allowed or any(denied_package(n) for n in resolved):
        raise ValueError('Unapproved FOSS dependencies')
    if nodes['unifiedpush']['version'] != '6.2.0':
        raise ValueError('UnifiedPush pin mismatch')
    for name in set(resolved) & set(original) - {'unbound_platform'}:
        normalize = lambda b: re.sub(r'^    dependency: .*$', '', b, flags=re.M)
        if normalize(resolved[name]) != normalize(original[name]):
            raise ValueError('Shared package pin changed: ' + name)
    receipt = {'nodes': {n: nodes[n] for n in sorted(extras | {'unbound_platform'})},
               'blocks': {n: resolved[n] for n in sorted(extras)}}
    root_manifest = (root / 'pubspec.yaml').read_text()
    candidate = profile_lock((root / 'pubspec.lock').read_text(), manifest_for(root_manifest, 'foss'),
                             json.loads((root / '.dart_tool/package_graph.json').read_text()), 'foss', receipt)
    if candidate.encode() != (stage_root / 'pubspec.lock').read_bytes():
        raise ValueError('Imported lock does not match resolved FOSS lock')
    (root / 'build_profiles/foss/resolution.json').write_text(json.dumps(receipt, indent=2) + '\n')
    generate(root)


def validate_profile(root, profile):
    if profile not in PROFILES:
        raise ValueError('Unknown distribution')
    directory = root / 'build_profiles' / profile
    metadata = json.loads((directory / 'profile.json').read_text())
    manifest = (directory / 'pubspec.yaml').read_bytes()
    lock = (directory / 'pubspec.lock').read_bytes()
    if metadata['profile'] != profile or metadata['inputs'] != inputs(root) or \
            metadata['manifest_sha256'] != digest(manifest) or metadata['lock_sha256'] != digest(lock):
        raise ValueError('Profile/lockfile mismatch or stale generated profile')
    if manifest.decode() != manifest_for((root / 'pubspec.yaml').read_text(), profile):
        raise ValueError('Generated pubspec differs from root profile')
    if profile == 'foss':
        findings = check_project(directory, resolved=False)
        if findings:
            raise ValueError('; '.join(findings))
    return metadata


def generated_paths(root):
    for name in GENERATED:
        if (root / name).exists():
            yield root / name
    for name in REGISTRANTS:
        yield from root.rglob(name)


def validate_stage(root, profile):
    marker = root / MARKER
    if not marker.is_file():
        if any(generated_paths(root)):
            raise ValueError('Stale generated output has no distribution marker')
        raise ValueError('Not an isolated flavor stage')
    metadata = json.loads(marker.read_text())
    if metadata['profile'] != profile:
        raise ValueError('Stale generated output belongs to another flavor')
    if digest((root / 'pubspec.yaml').read_bytes()) != metadata['manifest_sha256'] or \
            digest((root / 'pubspec.lock').read_bytes()) != metadata['lock_sha256']:
        raise ValueError('Staged profile/lockfile mismatch')
    config = root / '.dart_tool/package_config.json'
    if config.is_file():
        packages = json.loads(config.read_text())['packages']
        selected = next((p for p in packages if p['name'] == 'unbound_platform'), None)
        expected = (root / f'packages/platform_{profile}').resolve()
        uri = urlparse(selected['rootUri']) if selected else None
        selected_path = Path(unquote(uri.path)) if uri and uri.scheme == 'file' else \
            config.parent / unquote(selected['rootUri']) if selected else None
        if selected_path is None or selected_path.resolve() != expected:
            raise ValueError('Stale package resolution from another flavor or checkout')
    plugins = root / '.flutter-plugins-dependencies'
    if profile == 'play' and plugins.is_file():
        names = {entry['name'] for entry in json.loads(plugins.read_text())['plugins'].get('android', [])}
        if ('in_app_update' in names or
                not {'sentry_flutter', 'purchases_flutter', 'google_sign_in_android'} <= names):
            raise ValueError('Stale Play plugin graph from another flavor')
    registrant = root / 'android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java'
    if profile == 'play' and registrant.is_file():
        source = registrant.read_text()
        if 'InAppUpdatePlugin' in source or not all(plugin in source for plugin in (
                'GoogleSignInPlugin', 'PurchasesFlutterPlugin', 'SentryFlutterPlugin')):
            raise ValueError('Stale Play plugin registrant from another flavor')
    if profile == 'foss':
        findings = check_project(root, resolved=False)
        if findings:
            raise ValueError('Stale FOSS generated output: ' + '; '.join(findings))
    return metadata


def stage(root, destination, profile):
    root, destination = Path(root).resolve(), Path(destination).resolve()
    metadata = validate_profile(root, profile)
    if destination == root or root in destination.parents:
        # A copy inside the source would recursively copy itself. A build/
        # destination is safe because build is always excluded below.
        if root / 'build' not in destination.parents:
            raise ValueError('Stage must be outside source, or beneath its excluded build/ tree')
    if destination.exists():
        if any(generated_paths(destination)):
            raise ValueError('Stale generated output in destination; use a new directory')
        raise ValueError('Stage destination must not exist')

    def ignore(directory, names):
        excluded = set()
        for name in names:
            path = Path(directory) / name
            if (name in {'.git', '.beads', '.gradle', '.idea', '.venv', 'node_modules',
                         'ephemeral', 'Pods', '.symlinks', '__pycache__', '.secrets',
                         MARKER, *GENERATED, *REGISTRANTS}
                    or name.startswith('.env') or name in {'key.properties', 'local.properties',
                        'google-services.json', 'GoogleService-Info.plist', '.sentryclirc', '.sentryconfig'}
                    or path.suffix in {'.jks', '.keystore', '.p12', '.p8', '.pem', '.key'}):
                excluded.add(name)
            elif path.is_symlink():
                # Never follow a link into another checkout or private file.
                raise ValueError('Source symlink requires an explicit staging rule')
        return excluded

    try:
        shutil.copytree(root, destination, ignore=ignore)
        selected = root / 'build_profiles' / profile
        for filename in ('pubspec.yaml', 'pubspec.lock'):
            shutil.copyfile(selected / filename, destination / filename)
        (destination / MARKER).write_text(json.dumps(metadata, indent=2) + '\n')
        validate_stage(destination, profile)
    except BaseException:
        if destination.exists():
            shutil.rmtree(destination)
        raise
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument('--generate', action='store_true')
    parser.add_argument('--adopt-foss-stage', type=Path)
    parser.add_argument('--profile', choices=PROFILES, default='play')
    parser.add_argument('--destination', type=Path)
    parser.add_argument('--check-stage', type=Path)
    args = parser.parse_args()
    try:
        if args.adopt_foss_stage:
            adopt_foss_stage(args.root, args.adopt_foss_stage)
            print('PASS: imported approved FOSS-only resolution; shared pins unchanged')
        elif args.generate:
            generate(args.root)
            print('PASS: generated Play/FOSS manifests and lockfiles from the resolved Play graph')
        elif args.check_stage:
            validate_stage(args.check_stage, args.profile)
            print('PASS: stage profile, lockfile and generated output match')
        elif args.destination:
            stage(args.root, args.destination, args.profile)
            print(f'PASS: clean {args.profile} stage at {args.destination}')
        else:
            for profile in PROFILES:
                validate_profile(args.root, profile)
            print('PASS: both reviewed profiles match their manifest, lockfile and inputs')
        return 0
    except (ValueError, OSError, KeyError) as error:
        print(f'FAIL: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
