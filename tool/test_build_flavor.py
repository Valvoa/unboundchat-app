# SPDX-License-Identifier: MIT
"""Offline profile/staging failure tests; all temporary files stay in build/."""

import json
from pathlib import Path
import shutil
import tempfile
import unittest

import build_flavor as flavor
from check_foss_artifact import denied_package


ROOT = Path(__file__).resolve().parents[1]


class FlavorTest(unittest.TestCase):
    def setUp(self):
        (ROOT / 'build').mkdir(exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(dir=ROOT / 'build')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / 'source'
        paths = ['build_profiles/foss/resolution.json', 'pubspec.yaml', 'pubspec.lock', '.dart_tool/package_graph.json',
                 'tool/build_flavor.py', 'tool/check_foss_artifact.py']
        paths += [f'packages/platform_{p}/pubspec.yaml' for p in ('api', 'play', 'foss')]
        for name in paths:
            target = self.root / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / name, target)
        flavor.generate(self.root)

    def test_profiles_keep_play_and_remove_entire_foss_closure(self):
        play = self.root / 'build_profiles/play'
        foss = self.root / 'build_profiles/foss'
        self.assertEqual((play / 'pubspec.yaml').read_bytes(), (self.root / 'pubspec.yaml').read_bytes())
        self.assertEqual((play / 'pubspec.lock').read_bytes(), (self.root / 'pubspec.lock').read_bytes())
        _, blocks, _ = flavor.lock_blocks((foss / 'pubspec.lock').read_text())
        self.assertFalse([name for name in blocks if denied_package(name)])
        manifest = (foss / 'pubspec.yaml').read_text()
        for section in ('dependencies', 'dev_dependencies', 'dependency_overrides'):
            self.assertFalse([n for n in flavor.dependency_names(manifest, section) if denied_package(n)])
        self.assertNotIn('\nsentry:', manifest)
        self.assertIn('googleapis', blocks)
        self.assertIn('googleapis_auth', blocks)
        self.assertIn('source: sqlcipher', manifest)
        self.assertIn('path: packages/platform_foss', manifest)
        for profile in flavor.PROFILES:
            flavor.validate_profile(self.root, profile)

    def test_approved_foss_closure_never_leaks_to_play(self):
        _, play, _ = flavor.lock_blocks((self.root / 'build_profiles/play/pubspec.lock').read_text())
        _, foss, _ = flavor.lock_blocks((self.root / 'build_profiles/foss/pubspec.lock').read_text())
        self.assertNotIn('unifiedpush', play)
        self.assertIn('unifiedpush', foss)
        self.assertIn('version: "6.2.0"', foss['unifiedpush'])

    def test_import_preserves_shared_pins_and_exact_foss_lock(self):
        destination = Path(self.temp.name) / 'resolved'
        flavor.stage(self.root, destination, 'foss')
        graph = json.loads((self.root / '.dart_tool/package_graph.json').read_text())
        receipt = json.loads((self.root / 'build_profiles/foss/resolution.json').read_text())
        nodes = {n['name']: n for n in graph['packages']}
        nodes.update(receipt['nodes'])
        graph['packages'] = list(nodes.values())
        (destination / '.dart_tool').mkdir()
        (destination / '.dart_tool/package_graph.json').write_text(json.dumps(graph))
        flavor.adopt_foss_stage(self.root, destination)
        self.assertEqual((self.root / 'build_profiles/foss/pubspec.lock').read_bytes(),
                         (destination / 'pubspec.lock').read_bytes())
        lock = destination / 'pubspec.lock'
        source = lock.read_text()
        _, blocks, _ = flavor.lock_blocks(source)
        changed = blocks['http'].replace('version:', 'version: "wrong" #')
        lock.write_text(source.replace(blocks['http'], changed))
        before = (self.root / 'build_profiles/foss/resolution.json').read_bytes()
        with self.assertRaisesRegex(ValueError, 'Shared package pin changed'):
            flavor.adopt_foss_stage(self.root, destination)
        self.assertEqual(before, (self.root / 'build_profiles/foss/resolution.json').read_bytes())

    def test_changed_foss_edges_require_a_new_reviewed_resolution(self):
        path = self.root / 'packages/platform_foss/pubspec.yaml'
        path.write_text(path.read_text() + '  future_adapter:\n    path: ../future_adapter\n')
        with self.assertRaisesRegex(ValueError, 'Stale FOSS-only resolution'):
            flavor.generate(self.root)

    def test_missing_foss_resolution_cannot_silently_drop_connector(self):
        (self.root / 'build_profiles/foss/resolution.json').unlink()
        with self.assertRaisesRegex(ValueError, 'Missing reviewed FOSS-only resolution'):
            flavor.generate(self.root)

    def test_swapped_lock_rejected(self):
        shutil.copyfile(self.root / 'build_profiles/play/pubspec.lock',
                        self.root / 'build_profiles/foss/pubspec.lock')
        with self.assertRaisesRegex(ValueError, 'mismatch'):
            flavor.validate_profile(self.root, 'foss')

    def test_changed_root_or_adapter_manifest_rejected(self):
        path = self.root / 'packages/platform_play/pubspec.yaml'
        path.write_text(path.read_text() + '\n# changed\n')
        with self.assertRaisesRegex(ValueError, 'stale'):
            flavor.validate_profile(self.root, 'play')

    def test_stale_package_graph_cannot_generate(self):
        graph = self.root / '.dart_tool/package_graph.json'
        value = json.loads(graph.read_text())
        root = next(n for n in value['packages'] if n['name'] == 'unboundchat')
        root['dependencies'].remove('unbound_platform')
        graph.write_text(json.dumps(value))
        with self.assertRaisesRegex(ValueError, 'Stale package graph'):
            flavor.generate(self.root)

    def test_missing_transitive_graph_edge_rejected(self):
        graph = json.loads((self.root / '.dart_tool/package_graph.json').read_text())
        root = next(n for n in graph['packages'] if n['name'] == 'unbound_platform')
        root['dependencies'].append('not_resolved')
        with self.assertRaisesRegex(ValueError, 'Incomplete resolved graph'):
            flavor.profile_lock((self.root / 'pubspec.lock').read_text(),
                                (self.root / 'pubspec.yaml').read_text(), graph, 'play')

    def test_clean_stage_excludes_generated_and_secrets(self):
        generated = self.root / 'android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java'
        generated.parent.mkdir(parents=True)
        generated.write_text('io.sentry.SentryFlutterPlugin')
        (self.root / 'android/key.properties').write_text('private fixture')
        (self.root / 'scripts').mkdir()
        (self.root / 'scripts/.sentryconfig').write_text('private fixture')
        destination = Path(self.temp.name) / 'foss'
        flavor.stage(self.root, destination, 'foss')
        self.assertFalse((destination / '.dart_tool').exists())
        self.assertFalse((destination / generated.relative_to(self.root)).exists())
        self.assertFalse((destination / 'android/key.properties').exists())
        self.assertFalse((destination / 'scripts/.sentryconfig').exists())
        flavor.validate_stage(destination, 'foss')
        with self.assertRaisesRegex(ValueError, 'another flavor'):
            flavor.validate_stage(destination, 'play')

    def test_stale_destination_rejected_without_deleting_it(self):
        destination = Path(self.temp.name) / 'stale'
        (destination / '.dart_tool').mkdir(parents=True)
        with self.assertRaisesRegex(ValueError, 'Stale generated output'):
            flavor.stage(self.root, destination, 'foss')
        self.assertTrue(destination.is_dir())
        with self.assertRaisesRegex(ValueError, 'no distribution marker'):
            flavor.validate_stage(destination, 'foss')

    def test_wrong_package_config_and_registrant_rejected(self):
        destination = Path(self.temp.name) / 'foss'
        flavor.stage(self.root, destination, 'foss')
        config = destination / '.dart_tool/package_config.json'
        config.parent.mkdir()
        config.write_text(json.dumps({'packages': [
            {'name': 'unbound_platform', 'rootUri': '../packages/platform_play'}]}))
        with self.assertRaisesRegex(ValueError, 'another flavor'):
            flavor.validate_stage(destination, 'foss')
        config.unlink()
        registrant = destination / 'android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java'
        registrant.parent.mkdir(parents=True)
        registrant.write_text('new io.sentry.flutter.SentryFlutterPlugin();')
        with self.assertRaisesRegex(ValueError, 'Stale FOSS generated output'):
            flavor.validate_stage(destination, 'foss')

    def test_play_rejects_foss_plugin_metadata(self):
        destination = Path(self.temp.name) / 'play'
        flavor.stage(self.root, destination, 'play')
        (destination / '.flutter-plugins-dependencies').write_text(
            json.dumps({'plugins': {'android': []}}))
        with self.assertRaisesRegex(ValueError, 'Stale Play plugin graph'):
            flavor.validate_stage(destination, 'play')

    def test_play_rejects_foss_registrant(self):
        destination = Path(self.temp.name) / 'play'
        flavor.stage(self.root, destination, 'play')
        registrant = destination / 'android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java'
        registrant.parent.mkdir(parents=True)
        registrant.write_text('class GeneratedPluginRegistrant {}')
        with self.assertRaisesRegex(ValueError, 'Stale Play plugin registrant'):
            flavor.validate_stage(destination, 'play')


if __name__ == '__main__':
    unittest.main()
