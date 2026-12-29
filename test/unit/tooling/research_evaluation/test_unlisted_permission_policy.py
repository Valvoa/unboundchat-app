# SPDX-License-Identifier: MIT
from pathlib import Path
import sys
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from permission_controls import unlisted_permission_policy, validate

class PolicyTest(unittest.TestCase):
    def task(self):
        return dict(qualification={'unlisted_permission_policy':'deny_unlisted_permission_v1'},
            source_boundary='finite_frozen_routes',autonomy='ask_every_time',
            permission_controls=[],source_routes=[])
    def test_strict_opt_in_and_legacy(self):
        self.assertIsNone(unlisted_permission_policy({}))
        self.assertEqual(unlisted_permission_policy(self.task()), 'deny_unlisted_permission_v1')
        for bad in (None, True, 'unknown', {}):
            task=self.task();task['qualification']['unlisted_permission_policy']=bad
            with self.assertRaises(ValueError): unlisted_permission_policy(task)
        for key in ('source_boundary','autonomy','permission_controls','source_routes'):
            task=self.task();del task[key]
            with self.assertRaises(ValueError): unlisted_permission_policy(task)

    def test_mapping_is_admission_only_not_universal_denial_proof(self):
        control=dict(kind='allow_once',trigger='permission_pause',category='workspace_artifact_write',
            max_applications=1,declared_permission_extent='run_category',
            match=dict(capability='v2_write_file',resource_key='path',resources=['/chat/report.json']))
        task=self.task();task['permission_controls']=[control]
        receipt=validate([control],[],['/chat/report.json'],task=task)[0]
        self.assertFalse(receipt['original_universal_permission_pause_equivalent'])
        self.assertFalse(receipt['unlisted_refusal_applied'])
        legacy=validate([control],[],['/chat/report.json'])[0]
        self.assertNotIn('unlisted_permission_policy',legacy)
