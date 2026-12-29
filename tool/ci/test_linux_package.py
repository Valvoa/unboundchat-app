# SPDX-License-Identifier: MIT
"""Portable selector completeness and overlapping build isolation regressions."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stderr
import io
import json
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest
from unittest import mock
from urllib.parse import unquote, urljoin, urlparse

import run_linux_package as runner


class LinuxPackageTest(unittest.TestCase):
    def test_copied_workspace_has_usable_package_graph(self):
        # Flutter's PackageGraph reads names/edges from the graph and resolves
        # their filesystem roots through the adjacent package_config.json.
        graph = {
            'configVersion': 1, 'roots': ['app'], 'packages': [
                {'name': 'app', 'dependencies': ['local'],
                 'devDependencies': ['cached']},
                {'name': 'local', 'dependencies': ['cached']},
                {'name': 'cached', 'dependencies': []}]}
        with tempfile.TemporaryDirectory(
                dir=runner.ROOT / 'build') as temporary:
            base = Path(temporary).resolve()
            source, target = base / 'source', base / 'workspace'
            (source / '.dart_tool').mkdir(parents=True)
            local, cached = source / 'vendor/local plugin', base / 'cache/pkg'
            for package in (source, local, cached):
                (package / 'lib').mkdir(parents=True)
                (package / 'lib/sentinel.dart').write_text(package.name)
            config = {'configVersion': 2, 'packages': [
                {'name': 'app', 'rootUri': '../'},
                {'name': 'local', 'rootUri': local.as_uri()},
                {'name': 'cached', 'rootUri': cached.as_uri()}]}
            (source / '.dart_tool/package_config.json').write_text(json.dumps(config))
            original = json.dumps(graph)
            (source / '.dart_tool/package_graph.json').write_text(original)
            runner.copy_workspace(source, target)

            copied = json.loads((target / '.dart_tool/package_graph.json').read_text())
            self.assertEqual(copied, graph)
            config_file = target / '.dart_tool/package_config.json'
            roots = {p['name']: Path(unquote(urlparse(urljoin(
                config_file.as_uri(), p['rootUri'])).path))
                for p in json.loads(config_file.read_text())['packages']}
            expected = {'app': target, 'local': target / 'vendor/local plugin',
                        'cached': cached}
            self.assertEqual(roots, expected)
            edges = {p['name']: p for p in copied['packages']}
            pending, visited = list(copied['roots']), set()
            while pending:
                name = pending.pop()
                if name in visited:
                    continue
                visited.add(name)
                self.assertTrue((roots[name] / 'lib/sentinel.dart').is_file())
                pending.extend(edges[name].get('dependencies', []))
                if name in copied['roots']:
                    pending.extend(edges[name].get('devDependencies', []))
            self.assertEqual(visited, set(roots))
            self.assertEqual((source / '.dart_tool/package_graph.json').read_text(), original)

    def test_copy_recreates_linux_header_links_without_cached_outputs(self):
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            source, target = base / 'source', base / 'workspace'
            (source / '.dart_tool').mkdir(parents=True)
            (source / '.dart_tool/package_graph.json').write_text(
                json.dumps({'configVersion': 1, 'roots': [], 'packages': []}))
            (source / '.dart_tool/package_config.json').write_text(json.dumps({
                'configVersion': 2, 'packages': []}))
            local = source / 'vendor/local_plugin'
            cached = base / 'pub-cache/flutter_secure_storage_linux'
            for plugin in (local, cached):
                (plugin / 'linux/include').mkdir(parents=True)
                (plugin / 'linux/include/json.hpp').write_text('header fixture')
            ephemeral = source / 'linux/flutter/ephemeral'
            links = ephemeral / '.plugin_symlinks'
            links.mkdir(parents=True)
            (links / 'local_plugin').symlink_to(local, target_is_directory=True)
            (links / 'stale_plugin').symlink_to(base / 'missing')
            (ephemeral / 'libflutter_linux_gtk.so').write_text('cached binary')
            (source / '.flutter-plugins-dependencies').write_text(json.dumps({
                'plugins': {'linux': [
                    {'name': 'local_plugin', 'path': str(local) + '/'},
                    {'name': 'flutter_secure_storage_linux', 'path': str(cached) + '/'}]}}))

            runner.copy_workspace(source, target)

            prepared = target / 'linux/flutter/ephemeral'
            for name, expected in [('local_plugin', target / 'vendor/local_plugin'),
                                   ('flutter_secure_storage_linux', cached)]:
                link = prepared / '.plugin_symlinks' / name
                self.assertTrue(link.is_symlink())
                self.assertEqual(link.resolve(), expected)
                self.assertEqual((link / 'linux/include/json.hpp').read_text(),
                                 'header fixture')
            self.assertFalse((prepared / 'libflutter_linux_gtk.so').exists())
            self.assertFalse((prepared / '.plugin_symlinks/stale_plugin').is_symlink())
            self.assertEqual((links / 'local_plugin').resolve(), local)

    def test_partition_rejects_missing_duplicate_unknown_and_command_drift(self):
        runner.validate_partition(['python', 'build'])
        for selectors in [['python'], ['build'], ['python', 'build', 'build'],
                          ['python', 'build', 'unknown']]:
            with self.assertRaises(ValueError):
                runner.validate_partition(selectors)
        with mock.patch.dict(runner.TASKS, {'python': ['true']}):
            with self.assertRaises(ValueError):
                runner.validate_partition(['python', 'build'])

    def test_inventory_contains_the_entire_legacy_discovery(self):
        expected = list(runner.test_ids(unittest.TestLoader().discover(
            str(runner.ROOT / 'tool/linux'), pattern='test_*.py')))
        inventory = runner.inventory()
        self.assertEqual(inventory['python_test_ids'], expected)
        self.assertTrue(expected)
        self.assertEqual(list(inventory['selectors'].values()), runner.LEGACY)

    def test_all_preserves_order_and_stops_on_failure(self):
        for failure in [0, 7]:
            with mock.patch.object(runner, 'run_task', side_effect=[failure, 0]) as run:
                self.assertEqual(runner.main(['--task=all']), failure)
                self.assertEqual(run.call_args_list, [mock.call('python')] +
                                 ([mock.call('build')] if not failure else []))

    def test_cleanup_unavailable_reports_without_masking_build_result(self):
        def execute(command, **kwargs):
            if command == runner.TASKS['build']:
                return subprocess.CompletedProcess(command, 27)
            raise FileNotFoundError('synthetic podman unavailable')

        with tempfile.TemporaryDirectory() as temporary, \
                mock.patch.object(runner, 'copy_workspace'), \
                redirect_stderr(io.StringIO()) as output:
            self.assertEqual(runner.run_task('build', Path(temporary), execute), 27)
            self.assertIn('Private toolchain image cleanup unavailable: FileNotFoundError',
                          output.getvalue())

    def test_overlapping_builds_have_private_writers_and_preserve_failure(self):
        barrier = threading.Barrier(2)
        lanes = []
        calls = []
        with tempfile.TemporaryDirectory() as temporary:
            source = Path(temporary)
            (source / '.dart_tool').mkdir()
            (source / '.dart_tool/package_graph.json').write_text(
                json.dumps({'configVersion': 1, 'roots': [], 'packages': []}))
            (source / 'lib').mkdir()
            (source / 'lib/original').write_text('unchanged')
            (source / 'vendor').mkdir()
            (source / '.dart_tool/package_config.json').write_text(json.dumps({
                'configVersion': 2, 'packages': [
                    {'name': 'app', 'rootUri': '../'},
                    {'name': 'vendor', 'rootUri': (source / 'vendor').as_uri()},
                    {'name': 'cached', 'rootUri': 'file:///readonly/cache/pkg'}]}))
            (source / '.flutter-plugins-dependencies').write_text(json.dumps({
                'plugins': {'linux': [
                    {'name': 'vendor', 'path': str(source / 'vendor') + '/'}]}}))
            (source / 'build').mkdir()
            (source / 'build/sentinel').write_text('preserve')

            def execute(command, *, cwd, check, env=None):
                calls.append(command)
                if command == runner.TASKS['build']:
                    lanes.append((cwd, env))
                    barrier.wait(timeout=10)
                    config = json.loads((cwd / '.dart_tool/package_config.json').read_text())
                    self.assertEqual(config['packages'][0]['rootUri'], cwd.as_uri())
                    self.assertEqual(config['packages'][1]['rootUri'], (cwd / 'vendor').as_uri())
                    self.assertEqual(config['packages'][2]['rootUri'], 'file:///readonly/cache/pkg')
                    plugins = json.loads((cwd / '.flutter-plugins-dependencies').read_text())
                    self.assertEqual(plugins['plugins']['linux'][0]['path'],
                                     str(cwd / 'vendor') + '/')
                    self.assertFalse((cwd / 'build/sentinel').exists())
                    (cwd / 'lib/original').write_text('private')
                    return subprocess.CompletedProcess(command, 19)
                self.assertEqual(command[1:3], ['image', 'rm'])
                self.assertNotIn('--force', command)
                return subprocess.CompletedProcess(command, 0)

            with ThreadPoolExecutor(max_workers=2) as pool:
                results = list(pool.map(lambda _: runner.run_task('build', source, execute), range(2)))
            self.assertEqual(results, [19, 19])
            self.assertEqual((source / 'lib/original').read_text(), 'unchanged')
            self.assertEqual((source / 'build/sentinel').read_text(), 'preserve')
            for key in ['UNBOUND_LINUX_ARCHIVE_ROOT', 'UNBOUND_LINUX_TOOLCHAIN_IMAGE', 'TMPDIR']:
                self.assertNotEqual(lanes[0][1][key], lanes[1][1][key])
            self.assertNotEqual(lanes[0][0], lanes[1][0])
            self.assertEqual(len(calls), 4)


if __name__ == '__main__':
    unittest.main()
