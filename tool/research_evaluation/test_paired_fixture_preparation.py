# SPDX-License-Identifier: MIT
"""Preparation controls use real sealed blobs/files; no model/native dispatch."""
import copy
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import fixture_blobs
import paired_fixture_preparation as preparation


def sha(data):
    return hashlib.sha256(data).hexdigest()


class PairedFixturePreparationTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.manifest = self.root / 'source.json'
        self.template_path = self.root / 'approved-template.json'
        self.output = self.root / 'prepared'
        self.data = b'Synthetic source with full captured bytes.\n'
        self.digest = sha(self.data)
        self.url = 'https://example.org/synthetic'
        self.mime = 'text/plain; charset=UTF-8; captured=exact'
        (self.root / 'blobs').mkdir()
        (self.root / 'blobs' / self.digest).write_bytes(self.data)
        (self.root / 'blobs' / sha(b'unreferenced')).write_bytes(b'unreferenced')
        self.task = dict(version=1, id='parent-task', question='Preserve this question.',
            source_boundary='finite_frozen_routes', autonomy='ask_every_time',
            budgets={'seconds': 600, 'model_calls': 24, 'tokens': 400000},
            qualification={'source_status': 'qualified', 'oracle_status': 'qualified',
                           'citation_network_policy': 'frozen_routes_only',
                           'unlisted_permission_policy': 'deny_unlisted_permission_v1'},
            seed_files=[dict(path='/chat/source.txt', mime_type='text/plain',
                            content_blob_sha256=self.digest, sha256=self.digest),
                        dict(path='/chat/alias.txt', content_seed_path='/chat/source.txt',
                             mime_type='text/plain', sha256=self.digest)],
            source_routes=[dict(url=self.url, status=200, headers={'content-type': self.mime},
                                seed_path='/chat/source.txt', sha256=self.digest)],
            source_receipts=[dict(url=self.url, sha256=self.digest)],
            permission_controls=[dict(kind='allow_once', trigger='permission_pause',
                category='url_fetch', max_applications=24,
                match=dict(capability='v2_web_extract_url', resource_key='url', resources=[self.url]),
                declared_permission_extent='exact_egress_scope')],
            oracles={'artifacts': [], 'required_source_urls': [self.url],
                     'independent_checks': []}, fault_schedule=[])
        browser = self.root / 'browser'
        browser.mkdir()
        browser_bytes = b'Synthetic browser capture'
        route = dict(url='https://example.org/browser', status=200,
                     headers={'content-type': 'text/html; charset=utf-8'},
                     bytes=len(browser_bytes), sha256=sha(browser_bytes))
        for name, data in {'driver.mjs': b'// synthetic', 'node-entry.py': b'# synthetic',
                'chromium-entry.py': b'# synthetic chromium', 'captured.html': browser_bytes,
                'driver-provenance.json': b'{}', 'download_streams.mjs': b'// synthetic', 'tabs.mjs': b'// synthetic', 'native_actions.mjs': b'// synthetic', 'upload_transport.mjs': b'// synthetic',
                'chromium.sh': b'# synthetic', 'launch.sh': b'# synthetic', 'runtime.json': b'{}',
                'route.json': json.dumps(route).encode()}.items():
            (browser / name).write_bytes(data)
        self.template = dict(version=1, protocol='owned_native_task_boundaries_v1',
            task_id='approved-template-task', browser_fixture_root=str(browser),
            browser_file_sha256={p.name: sha(p.read_bytes()) for p in browser.iterdir()},
            browser_urls=[], url_capture_routes=[dict(url=self.url, sha256='0' * 64,
                bytes=1, status=200, content_type='text/plain')], runtime_platform='android',
            own_auxiliary_scope=dict(destination='synthetic-own-token', purpose='ocr',
                data=['image', 'instructions', 'text'], revision=1, configuration='synthetic',
                routing='', recipients=[dict(id='synthetic', name='Synthetic')]),
            approve_own_auxiliary_scope=False)
        self.write_inputs()

    def tearDown(self):
        self.temp.cleanup()

    def write_inputs(self):
        self.manifest.write_text(json.dumps(self.task))
        self.template_path.write_text(json.dumps(self.template))

    def run_prepare(self, task_id='new-task'):
        return preparation.prepare(self.manifest, self.template_path,
                                   task_id=task_id, destination=self.output)

    def assert_rejected_without_output(self, pattern=None):
        self.write_inputs()
        before = {p: p.read_bytes() for p in self.root.rglob('*') if p.is_file()}
        with self.assertRaises((ValueError, OSError)) as caught:
            self.run_prepare()
        if pattern:
            self.assertIn(pattern, str(caught.exception))
        self.assertFalse(self.output.exists())
        self.assertEqual(before, {p: p.read_bytes() for p in self.root.rglob('*') if p.is_file()})

    def test_positive_24_stages_only_sealed_references_and_preserves_inputs(self):
        source_before, template_before = self.manifest.read_bytes(), self.template_path.read_bytes()
        receipt = self.run_prepare()
        task = json.loads((self.output / 'task.json').read_bytes())
        boundary_raw = (self.output / 'native-boundary.json').read_bytes()
        boundary = json.loads(boundary_raw)
        self.assertEqual(self.manifest.read_bytes(), source_before)
        self.assertEqual(self.template_path.read_bytes(), template_before)
        self.assertEqual(task['id'], boundary['task_id'])
        self.assertEqual(task['id'], 'new-task')
        for key in ('question', 'seed_files', 'source_routes', 'source_receipts',
                    'oracles', 'permission_controls', 'budgets', 'fault_schedule', 'autonomy'):
            self.assertEqual(task[key], self.task[key])
        for key, value in self.task['qualification'].items():
            self.assertEqual(task['qualification'][key], value)
        self.assertEqual(task['qualification']['paired_preparation_lineage']['parent_task_id'], 'parent-task')
        self.assertEqual(task['qualification']['paired_preparation_lineage']['parent_manifest_sha256'], sha(source_before))
        self.assertEqual(task['qualification']['native_surface_boundary_sha256'], sha(boundary_raw))
        for key in set(self.template) - {'task_id', 'url_capture_routes'}:
            self.assertEqual(boundary[key], self.template[key])
        self.assertEqual(boundary['url_capture_routes'], [dict(url=self.url, sha256=self.digest,
            bytes=len(self.data), status=200, content_type=self.mime)])
        self.assertEqual(set(boundary['url_capture_routes'][0]), preparation._DESCRIPTOR_KEYS)
        self.assertNotIn(self.data, boundary_raw)
        self.assertLessEqual(len(boundary_raw), 65536)
        self.assertEqual({p.name for p in (self.output / 'blobs').iterdir()}, {self.digest})
        self.assertEqual((self.output / 'blobs' / self.digest).read_bytes(), self.data)
        self.assertEqual(stat.S_IMODE(self.output.stat().st_mode), 0o700)
        for name in ('task.json', 'native-boundary.json', 'preparation.json'):
            self.assertEqual(stat.S_IMODE((self.output / name).stat().st_mode), 0o600)
        self.assertEqual(receipt['native_dispatches'], 0)
        self.assertEqual(receipt['model_calls'], 0)
        self.assertEqual(receipt['staged_blob_bytes'], {self.digest: len(self.data)})
        self.assertEqual(fixture_blobs.load_fixture_manifest(self.output / 'task.json')['seed_files'][0]['sha256'], self.digest)

    def test_incompatible_counts_25_33_128_fail_before_allocation(self):
        for count in (25, 33, 128, True, 0):
            with self.subTest(count=count):
                self.task['permission_controls'][0]['max_applications'] = count
                self.assert_rejected_without_output('applications_24')

    def test_control_fault_count_also_obeys_paired_bound(self):
        self.task['fault_schedule'] = [dict(boundary='control', kind='deny', max_applications=25)]
        self.assert_rejected_without_output('applications_24')

    def test_existing_output_never_overwritten(self):
        self.output.mkdir()
        sentinel = self.output / 'do-not-touch'
        sentinel.write_bytes(b'original bytes')
        with self.assertRaisesRegex(ValueError, 'destination_exists'):
            self.run_prepare()
        self.assertEqual(list(self.output.iterdir()), [sentinel])
        self.assertEqual(sentinel.read_bytes(), b'original bytes')

    def test_output_symlink_and_symlink_parent_refused(self):
        self.output.symlink_to(self.root / 'missing')
        with self.assertRaisesRegex(ValueError, 'destination_exists'):
            self.run_prepare()
        self.output.unlink()
        alias = self.root / 'alias'
        alias.symlink_to(self.root, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, 'directory_symlink'):
            preparation.prepare(self.manifest, self.template_path, task_id='new-task', destination=alias / 'prepared')
        self.assertFalse(self.output.exists())

    def test_source_seed_route_and_receipt_hash_changes_refused(self):
        original = copy.deepcopy(self.task)
        for field in ('seed', 'route', 'receipt'):
            with self.subTest(field=field):
                self.task = copy.deepcopy(original)
                if field == 'seed':
                    self.task['seed_files'][0]['sha256'] = '1' * 64
                elif field == 'route':
                    self.task['source_routes'][0]['sha256'] = '1' * 64
                else:
                    self.task['source_receipts'][0]['sha256'] = '1' * 64
                self.assert_rejected_without_output()
        self.task = original
        (self.root / 'blobs' / self.digest).write_bytes(b'changed sealed bytes')
        self.assert_rejected_without_output('fixture_blob_sha256')

    def test_header_missing_or_ambiguous_refused(self):
        for headers in ({},
                        {'content-type': self.mime, 'Content-Type': self.mime},
                        {'content-type': 7}):
            with self.subTest(headers=headers):
                self.task['source_routes'][0]['headers'] = headers
                self.assert_rejected_without_output('exact_content_type')

    def test_one_mixedcase_http_field_name_preserves_exact_value_and_manifest(self):
        for key in ('Content-Type', 'CONTENT-TYPE', 'CoNtEnT-TyPe'):
            with self.subTest(key=key):
                self.output = self.root / ('prepared-' + key)
                self.task['source_routes'][0]['headers'] = {key: self.mime}
                self.write_inputs()
                source_before = self.manifest.read_bytes()
                self.run_prepare()
                staged = json.loads((self.output / 'task.json').read_bytes())
                boundary = json.loads((self.output / 'native-boundary.json').read_bytes())
                self.assertEqual(staged['source_routes'][0]['headers'], {key: self.mime})
                self.assertEqual(boundary['url_capture_routes'][0]['content_type'], self.mime)
                self.assertEqual(self.manifest.read_bytes(), source_before)

    def test_template_raw_body_extra_fields_and_bound_refused(self):
        original = copy.deepcopy(self.template)
        self.template['url_capture_routes'][0]['body'] = 'raw response body'
        self.assert_rejected_without_output('capture_descriptor')
        self.template = copy.deepcopy(original)
        self.template['own_auxiliary_scope']['routing'] = 'x' * 65536
        self.assert_rejected_without_output('input_bound')

    def test_every_current_browser_bootstrap_input_is_required_and_pinned(self):
        for name in ['driver-provenance.json', 'download_streams.mjs', 'native_actions.mjs', 'upload_transport.mjs', 'chromium.sh', 'launch.sh', 'runtime.json']:
            with self.subTest(name=name):
                original = self.template['browser_file_sha256'].pop(name)
                self.assert_rejected_without_output('paired_preparation_browser_shape')
                self.template['browser_file_sha256'][name] = original
                file = Path(self.template['browser_fixture_root']) / name
                body = file.read_bytes()
                file.write_bytes(body + b'changed')
                self.assert_rejected_without_output('paired_preparation_browser_pin')
                file.write_bytes(body)

    def test_changed_browser_pin_and_browser_source_join_refused(self):
        self.template['browser_file_sha256']['captured.html'] = '1' * 64
        self.assert_rejected_without_output('browser_pin')
        self.template['browser_file_sha256']['captured.html'] = sha((Path(self.template['browser_fixture_root']) / 'captured.html').read_bytes())
        self.template['browser_urls'] = [self.url]
        self.assert_rejected_without_output('browser_source_join')

    def test_selected_urls_duplicates_unknown_and_empty_intent(self):
        original = copy.deepcopy(self.template['url_capture_routes'])
        self.template['url_capture_routes'] *= 2
        self.assert_rejected_without_output('capture_descriptor')
        self.template['url_capture_routes'] = original
        self.template['url_capture_routes'][0]['url'] = 'https://example.org/unapproved'
        self.assert_rejected_without_output('capture_descriptor')
        self.template['url_capture_routes'] = []
        self.write_inputs()
        self.run_prepare()
        boundary = json.loads((self.output / 'native-boundary.json').read_bytes())
        self.assertEqual(boundary['url_capture_routes'], [])
        self.assertEqual(boundary['browser_urls'], [])
        self.assertIs(boundary['approve_own_auxiliary_scope'], False)

    def test_new_task_identity_required_and_lineage_deterministic(self):
        for task_id in ('parent-task', '../escape', '', 'x' * 81):
            with self.subTest(task_id=task_id), self.assertRaisesRegex(ValueError, 'new_task_identity'):
                self.run_prepare(task_id)
            self.assertFalse(self.output.exists())
        self.run_prepare()
        second = self.root / 'second'
        preparation.prepare(self.manifest, self.template_path, task_id='new-task', destination=second)
        for name in ('task.json', 'native-boundary.json', 'preparation.json'):
            self.assertEqual((self.output / name).read_bytes(), (second / name).read_bytes())

    def test_large_raw_source_is_not_copied_to_boundary(self):
        body = 'Synthetic inline route content.\n' * 10000
        route = self.task['source_routes'][0]
        route.pop('seed_path')
        route['body'] = body
        route['sha256'] = sha(body.encode())
        self.task['source_receipts'][0]['sha256'] = route['sha256']
        self.write_inputs()
        self.run_prepare()
        raw = (self.output / 'native-boundary.json').read_bytes()
        self.assertLess(len(raw), 4096)
        self.assertNotIn(body[:100].encode(), raw)
        self.assertEqual(json.loads(raw)['url_capture_routes'][0]['bytes'], len(body.encode()))

    def test_source_status_default_is_native_contract_and_conflict_rejected(self):
        self.task['source_routes'][0]['status_code'] = 503
        self.assert_rejected_without_output('source_status')
        self.task['source_routes'][0].pop('status_code')
        self.task['source_routes'][0].pop('status')
        self.write_inputs()
        self.run_prepare()
        self.assertEqual(json.loads((self.output / 'native-boundary.json').read_bytes())['url_capture_routes'][0]['status'], 200)

    def test_original_only_128_validator_is_unchanged(self):
        from permission_controls import validate
        controls = copy.deepcopy(self.task['permission_controls'])
        controls[0]['max_applications'] = 128
        self.assertTrue(validate(controls, [self.url], [], task=self.task))
        self.task['permission_controls'] = controls
        self.assert_rejected_without_output('applications_24')

    def test_derived_boundary_over_64k_refused_before_allocation(self):
        self.task['source_routes'][0]['headers']['content-type'] = 'text/plain; capture=' + 'x' * 65536
        self.assert_rejected_without_output('boundary_bound')

    def test_manifest_4mib_bound_and_input_symlink(self):
        with self.manifest.open('wb') as stream:
            stream.truncate(preparation.MAX_MANIFEST_BYTES + 1)
        with self.assertRaisesRegex(ValueError, 'input_bound'):
            self.run_prepare()
        self.assertFalse(self.output.exists())
        self.write_inputs()
        target = self.root / 'real-source.json'
        self.manifest.rename(target)
        self.manifest.symlink_to(target)
        with self.assertRaises(OSError):
            self.run_prepare()
        self.assertFalse(self.output.exists())

    def test_explicit_true_auxiliary_intent_preserved(self):
        self.template['approve_own_auxiliary_scope'] = True
        self.write_inputs()
        self.run_prepare()
        boundary = json.loads((self.output / 'native-boundary.json').read_bytes())
        self.assertIs(boundary['approve_own_auxiliary_scope'], True)
        self.assertEqual(boundary['own_auxiliary_scope'], self.template['own_auxiliary_scope'])
        self.assertEqual(boundary['url_capture_routes'][0]['status'], 200)

    def test_postallocation_blob_change_preserves_private_failure_receipt(self):
        source_before = self.manifest.read_bytes()
        original = preparation.copy_referenced_fixture_blobs
        def inject_actual_blob_change(*args):
            (self.root / 'blobs' / self.digest).write_bytes(b'changed after preflight')
            return original(*args)
        with patch.object(preparation, 'copy_referenced_fixture_blobs', inject_actual_blob_change):
            with self.assertRaisesRegex(ValueError, 'fixture_blob_sha256'):
                self.run_prepare()
        self.assertEqual(self.manifest.read_bytes(), source_before)
        self.assertEqual(stat.S_IMODE(self.output.stat().st_mode), 0o700)
        receipt = json.loads((self.output / 'preparation-failure.json').read_bytes())
        self.assertEqual(receipt['status'], 'failed_private_preparation_preserved')
        self.assertEqual(receipt['native_dispatches'], 0)
        self.assertEqual(receipt['model_calls'], 0)
        self.assertFalse((self.output / 'task.json').exists())
        with self.assertRaisesRegex(ValueError, 'destination_exists'):
            self.run_prepare()

    def test_non200_baseline_and_contradictory_status_fields_refused(self):
        route = self.task['source_routes'][0]
        for status, status_code in ((503, 503), (503, 200), (200, 503), (True, 200), (200, True)):
            with self.subTest(status=status, status_code=status_code):
                route['status'], route['status_code'] = status, status_code
                self.assert_rejected_without_output('source_status')

    def test_unique_seed_aggregate_counts_alias_once_and_refuses_overflow(self):
        self.assertEqual(preparation.MAX_UNIQUE_SOURCE_BYTES, 32 * 1024 * 1024)
        with patch.object(preparation, 'MAX_UNIQUE_SOURCE_BYTES', len(self.data)):
            self.run_prepare()  # The preceding seed alias consumes no new content.
        self.output = self.root / 'overflow'
        self.task['seed_files'].append(dict(path='/chat/extra.txt', content='X', sha256=sha(b'X')))
        with patch.object(preparation, 'MAX_UNIQUE_SOURCE_BYTES', len(self.data)):
            self.assert_rejected_without_output('unique_seed_aggregate_bound')

    def test_cli_uses_same_preflight(self):
        self.task['permission_controls'][0]['max_applications'] = 33
        self.write_inputs()
        process = subprocess.run([sys.executable, str(Path(preparation.__file__)),
            str(self.manifest), str(self.template_path), '--task-id', 'new-task', str(self.output)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
        self.assertNotEqual(process.returncode, 0)
        self.assertIn(b'applications_24', process.stderr)
        self.assertFalse(self.output.exists())


if __name__ == '__main__':
    unittest.main()
