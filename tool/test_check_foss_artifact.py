# SPDX-License-Identifier: MIT
"""Synthetic fixtures prove that every supplied artifact layer can fail."""

import io
import contextlib
import hashlib
import json
from pathlib import Path
import tempfile
import struct
import sys
import unittest
from unittest.mock import patch
import zipfile
import zlib

import check_foss_artifact as check


ROOT = Path(__file__).resolve().parents[1]


def archive(entries, compression=zipfile.ZIP_DEFLATED):
    data = io.BytesIO()
    with zipfile.ZipFile(data, 'w', compression=compression) as output:
        for name, content in entries.items():
            output.writestr(name, content)
    return data.getvalue()


def dex(types=(), strings=(), reference=None):
    """Small DEX with real string/type tables, map, signature and checksum.

    Reference fixtures include an external field/method type or a class_def;
    a forbidden descriptor in strings alone must never count as a type.
    """
    descriptors = sorted(set(types) | {'Ljava/lang/Object;'})
    values = sorted(set(descriptors) | set(strings) | {'L', 'member'})
    data = bytearray(112)
    data[:8] = b'dex\n035\0'
    sections = [(0, 1, 0)]

    def add_table(kind, header, width, rows):
        if not rows:
            return
        offset = len(data)
        struct.pack_into('<II', data, header, len(rows), offset)
        sections.append((kind, len(rows), offset))
        for row in rows:
            assert len(row) == width
            data.extend(row)

    add_table(1, 56, 4, [b'\0' * 4 for _ in values])
    add_table(2, 64, 4, [struct.pack('<I', values.index(t)) for t in descriptors])
    owner = descriptors.index('Ljava/lang/Object;')
    target = descriptors.index(types[0]) if types else owner
    if reference == 'method':
        add_table(3, 72, 12, [struct.pack('<III', values.index('L'), target, 0)])
        add_table(5, 88, 8, [struct.pack('<HHI', owner, 0, values.index('member'))])
    elif reference == 'field':
        add_table(4, 80, 8, [struct.pack('<HHI', owner, target, values.index('member'))])
    elif reference == 'class':
        add_table(6, 96, 32, [struct.pack('<8I', target, 0x401, owner, 0,
                                       0xffffffff, 0, 0, 0)])
    start = len(data)
    sections.append((0x2002, len(values), start))
    for index, value in enumerate(values):
        struct.pack_into('<I', data, 112 + index * 4, len(data))
        size = len(value.encode('utf-16le')) // 2
        while size >= 0x80:
            data.append((size & 0x7f) | 0x80)
            size >>= 7
        data.append(size)
        # Encode via UTF-16 code units, like a DEX writer, not UTF-8's
        # four-byte form for supplementary characters.
        encoded = b''.join(chr(unit).encode('utf-8', errors='surrogatepass')
                           for unit in struct.unpack('<' + 'H' * (len(value.encode('utf-16le')) // 2),
                                                     value.encode('utf-16le')))
        data.extend(encoded.replace(b'\0', b'\xc0\x80') + b'\0')
    data.extend(b'\0' * (-len(data) % 4))
    map_offset = len(data)
    sections.append((0x1000, 1, map_offset))
    data.extend(struct.pack('<I', len(sections)))
    for kind, count, offset in sections:
        data.extend(struct.pack('<HHII', kind, 0, count, offset))
    struct.pack_into('<III', data, 32, len(data), 112, 0x12345678)
    struct.pack_into('<I', data, 52, map_offset)
    struct.pack_into('<II', data, 104, len(data) - start, start)
    data[12:32] = hashlib.sha1(data[32:]).digest()
    struct.pack_into('<I', data, 8, zlib.adler32(data[12:]))
    return bytes(data)


class ArtifactTest(unittest.TestCase):
    def setUp(self):
        (ROOT / 'build').mkdir(exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(dir=ROOT / 'build')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def test_dex_descriptor_and_binary_manifest_are_detected(self):
        path = self.root / 'bad.apk'
        path.write_bytes(archive({
            'classes.dex': dex(types=('Lcom/google/common/collect/ImmutableList;',)),
            'classes2.dex': dex(types=('Lcom/google/firebase/messaging/FirebaseMessaging;',)),
            'AndroidManifest.xml': 'com.google.android.gms.SomeService'.encode('utf-16le'),
        }))
        hits = check.scan_artifact(path)
        self.assertTrue(any('classes2.dex' in h and 'com.google.firebase' in h for h in hits))
        self.assertTrue(any('AndroidManifest.xml' in h and 'com.google.android.gms' in h for h in hits))

    def test_guava_tink_and_free_transport_are_allowed(self):
        path = self.root / 'free.apk'
        path.write_bytes(archive({
            'classes.dex': dex(types=('Lcom/google/common/collect/ImmutableList;',
                                      'Lcom/google/crypto/tink/Aead;')),
            'AndroidManifest.xml': '<manifest><application /></manifest>',
            'lib/arm64-v8a/libsqlite3.so': b'free native fixture',
            'assets/info.txt': 'com.google.android.datatransport',
        }))
        self.assertEqual(check.scan_artifact(path), [])

    def cli(self, *args):
        output = io.StringIO()
        with patch.object(sys, 'argv', ['check_foss_artifact.py', *map(str, args)]), \
                contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            result = check.main()
        return result, output.getvalue()

    def test_dex_type_references_fail_including_external_method_and_field_types(self):
        for namespace in check.DENIED_NAMESPACES:
            descriptor = 'L' + namespace.replace('.', '/') + '/Thing;'
            for reference in ('class', 'method', 'field', None):
                with self.subTest(namespace=namespace, reference=reference):
                    path = self.root / 'bad.dex'
                    path.write_bytes(dex(types=(descriptor,), reference=reference))
                    result, output = self.cli('--artifact', path)
                    self.assertEqual(result, 1)
                    self.assertIn(f'forbidden type {descriptor}', output)
                    self.assertNotIn('WARN:', output)
        self.assertTrue(check.scan_payload('array.dex', dex(
            types=('[Lcom/google/android/gms/Thing;',))))

    def test_string_constants_pass_with_exact_warning_in_all_dex_files(self):
        constants = ('com.google.android.gms', 'Lcom/google/firebase/Thing;',
                     'probe\0com.google.android.play\n😀')
        path = self.root / 'strings.apk'
        path.write_bytes(archive({
            'classes.dex': dex(strings=constants[:1]),
            'classes2.dex': dex(strings=constants[1:]),
            'AndroidManifest.xml': '<manifest><application /></manifest>',
        }))
        result, output = self.cli('--artifact', path)
        self.assertEqual(result, 0, output)
        self.assertNotIn('FAIL:', output)
        for value in constants:
            self.assertIn(f'forbidden-namespace string constant {json.dumps(value)}', output)
        self.assertEqual(output.count('WARN:'), 3)
        self.assertIn('PASS:', output)

    def test_malformed_dex_cannot_qualify(self):
        valid = dex(types=('Lcom/google/android/gms/Thing;',))
        bad_index = bytearray(valid)
        struct.pack_into('<I', bad_index, struct.unpack_from('<I', valid, 68)[0], 0xffffffff)
        for data in (b'dex\n035\0', valid[:-1], bytes(bad_index)):
            path = self.root / 'broken.dex'
            path.write_bytes(data)
            result, output = self.cli('--artifact', path)
            self.assertEqual(result, 1)
            self.assertIn('invalid DEX', output)

    def test_final_apk_manifest_declarations_fail(self):
        for declaration in (
            '<service android:name="com.google.android.gms.metadata.ModuleDependencies" />',
            '<uses-permission android:name="com.google.android.c2dm.permission.RECEIVE" />',
            '<meta-data android:name="com.google.firebase.messaging.default_notification_icon" />',
        ):
            path = self.root / 'bad-manifest.apk'
            path.write_bytes(archive({
                'classes.dex': dex(),
                'AndroidManifest.xml': ('<manifest xmlns:android="http://schemas.android.com/apk/res/android">'
                                        '<application>' + declaration + '</application></manifest>'),
            }))
            result, output = self.cli('--artifact', path)
            self.assertEqual(result, 1)
            self.assertIn('FAIL: bad-manifest.apk!/AndroidManifest.xml:', output)

    def test_all_deny_namespaces_in_dotted_and_descriptor_form(self):
        for name in check.DENIED_NAMESPACES:
            self.assertIn(name, check.namespace_hits(name.encode()))
            self.assertIn(name, check.namespace_hits(('L' + name.replace('.', '/') + '/Thing;').encode()))

    def test_manifest_permissions_without_sdk_class_name_are_detected(self):
        for marker in ('com.android.vending.BILLING', 'com.google.android.c2dm.permission.RECEIVE',
                       'firebase_messaging_installation_id_enabled'):
            self.assertTrue(check.scan_payload('AndroidManifest.xml', marker.encode('utf-16le')))

    def test_native_names_and_nested_pre_r8_classes_are_detected(self):
        self.assertTrue(check.scan_payload('lib/arm64-v8a/libsentry.so', b'\0'))
        aar = archive({'classes.jar': archive({'com/revenuecat/Purchases.class': b'\0'})})
        # A class path still identifies a forbidden SDK even if its fixture
        # bytes are empty; real class constants are scanned as well.
        self.assertTrue(check.scan_payload('library.aar', aar))

    def test_build_layers_require_evidence_and_detect_graph(self):
        with self.assertRaisesRegex(ValueError, 'Missing resolved Gradle'):
            check.check_build(self.root)
        graph = self.root / 'runtime.txt'
        graph.write_text('fossPublicReleaseRuntimeClasspath\n+--- com.google.guava:guava:33.3.1-android\n')
        with self.assertRaisesRegex(ValueError, 'Missing merged'):
            check.check_build(self.root, graph)
        manifest = self.root / 'app/intermediates/merged_manifests/foss/AndroidManifest.xml'
        manifest.parent.mkdir(parents=True)
        manifest.write_text('<manifest />')
        with self.assertRaisesRegex(ValueError, 'Missing pre-R8'):
            check.check_build(self.root, graph)
        (self.root / 'free.jar').write_bytes(archive({'free/Example.class': b'fixture'}))
        self.assertEqual(check.check_build(self.root, graph), [])
        graph.write_text(graph.read_text() + '+--- com.google.firebase:firebase-messaging:25.1.2\n')
        self.assertTrue(check.check_build(self.root, graph))

    def test_library_manifests_do_not_ship_but_library_classes_still_fail(self):
        graph = self.root / 'runtime.txt'
        graph.write_text('fossPublicReleaseRuntimeClasspath\n+--- com.google.guava:guava:33.3.1-android\n')
        bad_manifest = '<manifest><application><service name="com.google.android.gms.Service" /></application></manifest>'
        library = self.root / 'image_picker_android/intermediates/merged_manifest/release/AndroidManifest.xml'
        library.parent.mkdir(parents=True)
        library.write_text(bad_manifest)
        for compression in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
            (self.root / f'library-{compression}.aar').write_bytes(archive({
                'AndroidManifest.xml': bad_manifest,
                'classes.jar': archive({'free/Example.class': b'fixture'}),
            }, compression=compression))
        # A library manifest cannot stand in for missing final app evidence.
        with self.assertRaisesRegex(ValueError, 'Missing merged app'):
            check.check_build(self.root, graph)
        manifest = self.root / 'app/intermediates/merged_manifests/foss/AndroidManifest.xml'
        manifest.parent.mkdir(parents=True)
        manifest.write_text('<manifest><application /></manifest>')
        result, output = self.cli('--build-dir', self.root, '--gradle-graph', graph)
        self.assertEqual(result, 0, output)
        self.assertIn('PASS:', output)
        manifest.write_text(bad_manifest)
        result, output = self.cli('--build-dir', self.root, '--gradle-graph', graph)
        self.assertEqual(result, 1)
        self.assertIn('FAIL: app/intermediates/merged_manifests/', output)
        manifest.write_text('<manifest />')
        (self.root / 'bad.aar').write_bytes(archive({
            'AndroidManifest.xml': '<manifest />',
            'classes.jar': archive({'com/google/android/gms/Thing.class': b'fixture'}),
        }))
        result, output = self.cli('--build-dir', self.root, '--gradle-graph', graph)
        self.assertEqual(result, 1)
        self.assertIn('Thing.class: forbidden namespace com.google.android.gms', output)

    def test_pub_plugin_and_registrant_layers_can_fail(self):
        (self.root / 'pubspec.yaml').write_text('dependencies:\n  sentry_flutter: ^9.25.0\n')
        (self.root / 'pubspec.lock').write_text('packages:\n  purchases_flutter:\n    version: "10.4.2"\n')
        with self.assertRaisesRegex(ValueError, 'Missing resolved pub'):
            check.check_project(self.root)
        config = self.root / '.dart_tool/package_config.json'
        config.parent.mkdir()
        config.write_text(json.dumps({'packages': [{'name': 'firebase_core'}]}))
        (self.root / '.flutter-plugins-dependencies').write_text(json.dumps({
            'plugins': {'android': [{'name': 'google_sign_in_android'}]}}))
        registrant = self.root / 'linux/flutter/generated_plugin_registrant.cc'
        registrant.parent.mkdir(parents=True)
        registrant.write_text('sentry_flutter_plugin_register_with_registrar();')
        findings = check.check_project(self.root)
        for layer in ('pubspec.yaml', 'pubspec.lock', 'pub graph', 'plugin graph', 'registrant.cc'):
            self.assertTrue(any(layer in h for h in findings), layer)


if __name__ == '__main__':
    unittest.main()
