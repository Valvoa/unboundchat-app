# SPDX-License-Identifier: MIT
"""Explicit run-category opt-in; actual policy and preparation code, no inference."""
import copy
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from permission_faults import EditPermissionFaults
from prepare_hermes_task import prepare
from tool_worker_client import OriginalToolWorker

POLICY = 'deny_unlisted_permission_v1'


def control(path='/chat/report.json'):
    return dict(kind='allow_once', trigger='permission_pause', category='workspace_artifact_write',
        max_applications=1, declared_permission_extent='run_category',
        match=dict(capability='v2_write_file', resource_key='path', resources=[path]))


class UnlistedDenialLifetimeTest(unittest.TestCase):
    def test_explicit_initial_unlisted_denial_persists(self):
        gate = EditPermissionFaults([], controls=[control()], unlisted_permission_policy=POLICY)
        self.assertFalse(gate.approve(SimpleNamespace(path='/chat/ancillary.json')))
        self.assertTrue(gate.denied)
        self.assertFalse(gate.authorized_write_category)
        self.assertFalse(gate.approve(SimpleNamespace(path='/chat/report.json')))
        self.assertFalse(gate.approve(SimpleNamespace(path='/chat/another.json')))
        receipt = gate.control_receipts[0]
        self.assertEqual(receipt['kind'], 'unlisted_permission_refusal')
        self.assertEqual(receipt['decision'], 'deny')
        self.assertEqual(receipt['unlisted_permission_policy'], POLICY)
        self.assertEqual(receipt['effective_permission_extent'], 'run_category')
        self.assertEqual(receipt['selector_resources'], ['/chat/report.json'])
        self.assertTrue(receipt['permission_update_applied'])
        self.assertTrue(receipt['denial_persists'])
        self.assertEqual(len(gate.control_receipts), 1)

    def test_first_matching_grant_retains_declared_category_extent(self):
        gate = EditPermissionFaults([], controls=[control()], unlisted_permission_policy=POLICY)
        self.assertTrue(gate.approve(SimpleNamespace(path='/chat/report.json')))
        self.assertTrue(gate.approve(SimpleNamespace(path='/chat/ancillary.json')))
        self.assertFalse(gate.denied)
        self.assertTrue(gate.authorized_write_category)

    def test_legacy_selector_only_refusal_is_unchanged(self):
        gate = EditPermissionFaults([], controls=[control()])
        self.assertFalse(gate.approve(SimpleNamespace(path='/chat/ancillary.json')))
        self.assertFalse(gate.denied)
        self.assertTrue(gate.approve(SimpleNamespace(path='/chat/report.json')))
        self.assertTrue(gate.approve(SimpleNamespace(path='/chat/ancillary.json')))
        self.assertNotIn('unlisted_permission_policy', gate.control_receipts[0])

    def test_unknown_policy_missing_control_and_unsupported_extent_fail_closed(self):
        for policy in (True, False, 'unknown', ''):
            with self.subTest(policy=policy), self.assertRaises(ValueError):
                EditPermissionFaults([], controls=[control()], unlisted_permission_policy=policy)
        for controls in ([], [dict(control(), declared_permission_extent='exact_path_forever')]):
            with self.subTest(controls=controls), self.assertRaises(ValueError):
                EditPermissionFaults([], controls=controls, unlisted_permission_policy=POLICY)

    def test_transport_rejects_explicit_null_or_unknown_before_launch(self):
        for policy in (None, True, 'unknown'):
            with self.subTest(policy=policy), self.assertRaisesRegex(ValueError, 'Unsupported original unlisted'):
                OriginalToolWorker('unused-interpreter', '/nonexistent-upstream', '/unused-corpus',
                    '/unused-profile', {'unlisted_permission_policy': policy}, workspace='/unused-workspace')

    def test_actual_prepared_manifest_forwards_only_explicit_policy(self):
        task = dict(version=1, id='synthetic-policy-prepare', question='Synthetic policy preparation.',
            source_boundary='finite_frozen_routes', autonomy='ask_every_time', source_routes=[],
            seed_files=[], permission_controls=[control()], fault_schedule=[],
            qualification=dict(source_status='qualified', oracle_status='qualified', scope='synthetic',
                               unlisted_permission_policy=POLICY),
            oracles=dict(artifacts=[dict(path='/chat/report.json')]))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, policy in [('explicit', POLICY), ('legacy', None)]:
                case = copy.deepcopy(task)
                if policy is None:
                    case['qualification'].pop('unlisted_permission_policy')
                path = root / (name + '.json')
                path.write_text(json.dumps(case))
                prepare(path, root / (name + '-corpus'), root / (name + '-profile'))
                manifest = json.loads((root / (name + '-corpus') / 'manifest.json').read_bytes())
                if policy is None:
                    self.assertNotIn('unlisted_permission_policy', manifest)
                else:
                    self.assertEqual(manifest['unlisted_permission_policy'], POLICY)
                self.assertNotIn('qualification', manifest)
                self.assertNotIn('question', manifest)

    def test_actual_preparation_rejects_unknown_policy_before_allocation(self):
        task = dict(version=1, id='synthetic', question='Synthetic.', source_boundary='finite_frozen_routes',
            autonomy='ask_every_time', source_routes=[], seed_files=[], permission_controls=[control()],
            qualification=dict(source_status='qualified', oracle_status='qualified', scope='synthetic',
                               unlisted_permission_policy='unknown'), oracles=dict(artifacts=[dict(path='/chat/report.json')]))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / 'source.json'; source.write_text(json.dumps(task))
            with self.assertRaises(ValueError):
                prepare(source, root / 'corpus', root / 'profile')
            self.assertFalse((root / 'corpus').exists())
            self.assertFalse((root / 'profile').exists())


if __name__ == '__main__':
    unittest.main()
