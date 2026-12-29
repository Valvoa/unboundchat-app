#!/usr/bin/env python3
"""Offline FOSS boundary checks. Each supplied layer must have usable evidence."""

import argparse
import json
from pathlib import Path
import re
import struct
import sys
import zipfile
import io


DENIED_NAMESPACES = (
    'com.google.firebase', 'com.google.android.gms', 'com.google.android.play',
    'com.google.android.libraries.identity.googleid', 'com.android.billingclient',
    'com.revenuecat', 'io.sentry', 'com.amazon.device.iap',
)
DENIED_PACKAGES = (
    'firebase', '_flutterfire', 'sentry', 'purchases', 'google_sign_in',
    'in_app_update', 'sign_in_with_apple',
)
DENIED_NATIVE = re.compile(
    r'(?:sentry|firebase|crashlytics|revenuecat|purchases|billingclient|playcore|amazon[_-]?(?:iap|appstore))',
    re.IGNORECASE,
)


def denied_package(name):
    """Match whole package families, not free Google clients/Guava/Tink."""
    return any(name == prefix or name.startswith(prefix + '_')
               for prefix in DENIED_PACKAGES)


def namespace_hits(data):
    """Dotted coordinates, Java paths, DEX descriptors and binary XML strings."""
    representations = (data, data.replace(b'\x00', b''))
    return [name for name in DENIED_NAMESPACES if any(
        spelling.encode() in value
        for value in representations
        for spelling in (name, name.replace('.', '/'))
    )]


def dex_evidence(name, data, warnings):
    """All class, method, field and signature types pass through type_ids.

    A string_id alone is not a type reference: connectors can probe for an
    optional package by name without linking or shipping that package's SDK.
    Reject unreadable evidence rather than falling back to a raw byte search.
    """
    def invalid(reason):
        raise ValueError(f'{name}: invalid DEX: {reason}')

    def uint(offset):
        if offset < 0 or offset + 4 > len(data):
            invalid('truncated integer')
        return struct.unpack_from('<I', data, offset)[0]

    if (len(data) < 112 or data[:8] not in
            (b'dex\n035\0', b'dex\n037\0', b'dex\n038\0',
             b'dex\n039\0', b'dex\n040\0')):
        invalid('unsupported or missing header')
    if uint(32) != len(data) or uint(36) != 112 or uint(40) != 0x12345678:
        invalid('file size, header size or endian tag')

    def table(header, width):
        count, offset = uint(header), uint(header + 4)
        if count and (offset < 112 or offset + count * width > len(data)):
            invalid('table outside file')
        return range(offset, offset + count * width, width)

    strings = []
    for entry in table(56, 4):
        offset = uint(entry)
        if offset < 112:
            invalid('string outside data')
        length = 0
        for shift in range(0, 35, 7):
            if offset >= len(data):
                invalid('truncated string length')
            byte = data[offset]
            offset += 1
            length |= (byte & 0x7f) << shift
            if byte < 0x80:
                break
        else:
            invalid('invalid string length')
        end = data.find(b'\0', offset)
        if end < 0:
            invalid('unterminated string')
        try:
            # DEX uses modified UTF-8: NUL is C0 80; supplementary code
            # points are encoded as two UTF-16 surrogate code units.
            value = data[offset:end].replace(b'\xc0\x80', b'\0').decode(
                'utf-8', errors='surrogatepass')
        except UnicodeDecodeError as error:
            raise ValueError(f'{name}: invalid DEX string encoding') from error
        if len(value.encode('utf-16le', errors='surrogatepass')) // 2 != length:
            invalid('string length mismatch')
        strings.append(value)

    types = set()
    for entry in table(64, 4):
        index = uint(entry)
        if index >= len(strings):
            invalid('type string index outside string_ids')
        if not re.fullmatch(r'\[*(?:[VZBSCIJFD]|L[^;\[.]+;)', strings[index]):
            invalid('invalid type descriptor')
        types.add(index)

    # Validate the fixed tables too, so missing/truncated reference evidence
    # cannot quietly qualify. Their types are all covered above, even when
    # the referenced class is external and has no class_def in this DEX.
    for header, width in ((72, 12), (80, 8), (88, 8), (96, 32)):
        table(header, width)

    findings = []
    for index, value in enumerate(strings):
        hits = namespace_hits(value.encode('utf-8', errors='surrogatepass'))
        if index in types:
            findings.extend(f'{name}: forbidden type {value} ({hit})' for hit in hits)
        elif hits and warnings is not None:
            warnings.append(f'{name}: forbidden-namespace string constant {json.dumps(value)}')
    return findings


def scan_payload(name, data, depth=0, *, warnings=None, manifests=True):
    """Inspect class/DEX data and nested JAR/AAR/APK members before and after R8."""
    if ('com/marko/unboundchat/update/PlayUpdate' in name or
            b'com.marko.unboundchat/play_update' in data):
        return [f'{name}: forbidden Play update adapter or channel']
    is_manifest = Path(name).name == 'AndroidManifest.xml'
    if is_manifest and not manifests:
        return []
    findings = []
    if name.lower().endswith(('.apk', '.zip', '.jar', '.aar')):
        if depth > 4:
            raise ValueError(f'{name}: nested archive limit exceeded')
        # Scan decompressed members, not the archive's raw bytes. Otherwise
        # an uncompressed library manifest is counted before the merge too.
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            for member in archive.infolist():
                if not member.is_dir():
                    findings.extend(scan_payload(
                        f'{name}!/{member.filename}', archive.read(member), depth + 1,
                        warnings=warnings, manifests=manifests or name.lower().endswith('.apk')))
    elif name.lower().endswith('.dex'):
        findings.extend(dex_evidence(name, data, warnings))
    else:
        findings.extend(f'{name}: forbidden namespace {hit}' for hit in namespace_hits(data))
    findings.extend(f'{name}: forbidden namespace {hit}' for hit in namespace_hits(name.encode()))
    if is_manifest:
        text = data.replace(b'\x00', b'')
        for marker in (b'firebase_messaging', b'com.google.android.c2dm',
                       b'com.android.vending.BILLING', b'com.android.vending.CHECK_LICENSE'):
            if marker in text:
                findings.append(f'{name}: forbidden manifest declaration {marker.decode()}')
    if DENIED_NATIVE.search(Path(name).name):
        findings.append(f'{name}: forbidden native library or asset name')
    return findings


def scan_artifact(path, *, warnings=None):
    """Inspect all DEX files, manifest strings, bundled libraries and assets."""
    path = Path(path)
    if not path.is_file():
        raise ValueError(f'Missing artifact: {path}')
    if path.suffix.lower() == '.apk':
        with zipfile.ZipFile(path) as archive:
            names = archive.namelist()
            if 'AndroidManifest.xml' not in names or not any(
                    re.fullmatch(r'classes\d*\.dex', name) for name in names):
                raise ValueError('APK requires a manifest and classes*.dex')
    return scan_payload(path.name, path.read_bytes(), warnings=warnings)


def check_project(root, resolved=True):
    """Check manifest, lockfile, actual pub graph and generated plugin entries."""
    root = Path(root)
    findings = []
    for filename in ('pubspec.yaml', 'pubspec.lock'):
        path = root / filename
        if not path.is_file():
            raise ValueError(f'Missing {filename}')
        names = re.findall(r'^  ([a-zA-Z0-9_]+):', path.read_text(), re.MULTILINE)
        findings.extend(f'{filename}: forbidden package {name}'
                        for name in names if denied_package(name))
    config = root / '.dart_tool/package_config.json'
    if resolved and not config.is_file():
        raise ValueError('Missing resolved pub graph (.dart_tool/package_config.json)')
    if config.is_file():
        for package in json.loads(config.read_text())['packages']:
            if denied_package(package['name']):
                findings.append(f'pub graph: forbidden package {package["name"]}')
    plugins = root / '.flutter-plugins-dependencies'
    if resolved and not plugins.is_file():
        raise ValueError('Missing generated plugin graph (.flutter-plugins-dependencies)')
    if plugins.is_file():
        for entries in json.loads(plugins.read_text())['plugins'].values():
            for entry in entries:
                if denied_package(entry['name']):
                    findings.append(f'plugin graph: forbidden plugin {entry["name"]}')
    generated = (
        'android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java',
        'ios/Runner/GeneratedPluginRegistrant.m',
        'macos/Flutter/GeneratedPluginRegistrant.swift',
        'linux/flutter/generated_plugin_registrant.cc',
        'linux/flutter/generated_plugins.cmake',
        'windows/flutter/generated_plugin_registrant.cc',
        'windows/flutter/generated_plugins.cmake',
    )
    for filename in generated:
        path = root / filename
        if path.is_file():
            data = path.read_bytes()
            findings.extend(scan_payload(filename, data))
            # Plugin identifiers do not always use the runtime namespace.
            identifiers = re.findall(r'[A-Za-z_][A-Za-z0-9_]*', data.decode(errors='replace'))
            for identifier in identifiers:
                if denied_package(identifier.lower()) or re.search(
                        r'(Sentry|Purchases|GoogleSignIn|InAppUpdate|Firebase|SignInWithApple)',
                        identifier):
                    findings.append(f'{filename}: forbidden plugin {identifier}')
    return findings


def check_build(root, gradle_graph=None, *, warnings=None):
    """Require resolved runtime, merged manifest and pre-R8 class evidence."""
    root = Path(root)
    graph = Path(gradle_graph) if gradle_graph else root / 'reports/foss-runtime-dependencies.txt'
    if not graph.is_file() or not graph.read_text().strip():
        raise ValueError('Missing resolved Gradle runtime graph; supply --gradle-graph')
    graph_text = graph.read_text()
    if 'RuntimeClasspath' not in graph_text or not re.search(
            r'[A-Za-z0-9_.-]+:[A-Za-z0-9_.-]+:[0-9]', graph_text):
        raise ValueError('Gradle evidence must be a resolved RuntimeClasspath report')
    if re.search(r'\bFAILED\b|\(n\)', graph_text):
        raise ValueError('Gradle report has unresolved dependencies')
    findings = scan_payload('Gradle runtime graph', graph.read_bytes())
    app = root if root.name == 'app' else root / 'app'
    manifests = [p for p in app.rglob('AndroidManifest.xml')
                 if any(part in ('merged_manifest', 'merged_manifests', 'packaged_manifests')
                        for part in p.relative_to(app).parts)]
    if not manifests:
        raise ValueError('Missing merged app Android manifest')
    for manifest in manifests:
        findings.extend(scan_payload(str(manifest.relative_to(root)), manifest.read_bytes()))
    inputs = [p for p in root.rglob('*') if p.suffix in ('.class', '.jar', '.aar')]
    if not inputs:
        raise ValueError('Missing pre-R8 class/JAR/AAR inputs')
    for path in inputs:
        findings.extend(scan_payload(str(path.relative_to(root)), path.read_bytes(),
                                     warnings=warnings, manifests=False))
    for path in root.rglob('*.so'):
        findings.extend(scan_payload(str(path.relative_to(root)), path.read_bytes()))
    return findings


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--project', type=Path)
    parser.add_argument('--source-only', action='store_true',
                        help='Check manifests only; NOT artifact qualification')
    parser.add_argument('--build-dir', type=Path)
    parser.add_argument('--gradle-graph', type=Path)
    parser.add_argument('--artifact', type=Path)
    args = parser.parse_args()
    if not any((args.project, args.build_dir, args.artifact)):
        parser.error('Supply --project, --build-dir or --artifact')
    try:
        findings = []
        warnings = []
        if args.project:
            findings.extend(check_project(args.project, not args.source_only))
        if args.build_dir:
            findings.extend(check_build(args.build_dir, args.gradle_graph, warnings=warnings))
        if args.artifact:
            findings.extend(scan_artifact(args.artifact, warnings=warnings))
        for warning in sorted(set(warnings)):
            print(f'WARN: {warning}')
        if findings:
            for finding in sorted(set(findings)):
                print(f'FAIL: {finding}')
            return 1
        print('PASS: supplied FOSS layers contain no denied SDK evidence' +
              (' (source only; no build qualified)' if args.source_only else ''))
        return 0
    except (ValueError, OSError, KeyError, zipfile.BadZipFile) as error:
        print(f'FAIL: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
