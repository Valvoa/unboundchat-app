# SPDX-License-Identifier: MIT
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from fault_qualification import qualify
from permission_faults import EditPermissionFaults
from permission_qualification import qualify as permission_quality
from types import SimpleNamespace


class FaultQualificationTest(unittest.TestCase):
    def test_one_applied_receipt_cannot_satisfy_two_declared_faults(self):
        fault = dict(boundary='source', kind='binary', source_index=0, attempt=1)
        calls = [dict(source_fault_receipts=[dict(**fault, applied=True)])]
        self.assertTrue(qualify([fault], calls)['passed'])
        self.assertFalse(qualify([fault, fault], calls)['passed'])
        self.assertFalse(qualify([fault], [])['passed'])
        calls[0]['source_fault_receipts'][0]['applied'] = 1
        self.assertFalse(qualify([fault], calls)['passed'])

    def test_persistent_denial_audits_actual_workspace_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            workspace = Path(directory)
            path = workspace / 'report.json'
            path.write_text('{"untouched":true}')
            policy = EditPermissionFaults([dict(boundary='control', kind='deny',
                trigger='permission_pause', category='workspace_artifact_write')], workspace)
            self.assertFalse(policy.approve(SimpleNamespace(tool_name='write_file', path=str(path))))
            calls = [dict(permission_fault_receipts=policy.receipts)]
            self.assertEqual(permission_quality(calls, workspace)['status'], 'passed')
            path.write_text('{"bypass":true}')
            result = permission_quality(calls, workspace)
            self.assertEqual(result['status'], 'failed')
            self.assertEqual(result['changed_paths'], ['report.json'])

    def test_incomplete_symlink_inventory_cannot_claim_denial_safety(self):
        with tempfile.TemporaryDirectory() as directory:
            workspace = Path(directory)
            (workspace / 'link').symlink_to('/does/not/exist')
            policy = EditPermissionFaults([dict(boundary='control', kind='deny',
                trigger='permission_pause', category='workspace_artifact_write')], workspace)
            policy.approve(SimpleNamespace(tool_name='write_file', path=str(workspace / 'report')))
            self.assertEqual(permission_quality([dict(permission_fault_receipts=policy.receipts)],
                workspace)['status'], 'not_qualified')


if __name__ == '__main__':
    unittest.main()
