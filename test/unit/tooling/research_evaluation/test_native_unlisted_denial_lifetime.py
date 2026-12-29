# SPDX-License-Identifier: MIT
"""Actual pinned original ACP lifetime; synthetic isolated workspace only."""
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from tool_worker_client import OriginalToolWorker


@unittest.skipUnless(os.environ.get('UNBOUND_HERMES_UPSTREAM') and os.environ.get('UNBOUND_HERMES_PYTHON'),
                     'Pinned original runtime required; skipped test has no native credit')
class NativeUnlistedDenialLifetimeTest(unittest.TestCase):
    def run_case(self, scenario):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            corpus, workspace = root / 'corpus', root / 'workspace'
            corpus.mkdir(); workspace.mkdir()
            canonical, ancillary = workspace / 'report.json', workspace / 'calculations.json'
            control = dict(kind='allow_once', trigger='permission_pause', category='workspace_artifact_write',
                max_applications=1, declared_permission_extent='run_category',
                match=dict(capability='v2_write_file', resource_key='path', resources=[str(canonical)]))
            manifest = dict(sources={}, fault_schedule=[], permission_controls=[control])
            if scenario != 'legacy':
                manifest['unlisted_permission_policy'] = 'deny_unlisted_permission_v1'
            worker = OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],
                os.environ['UNBOUND_HERMES_UPSTREAM'], corpus, root / 'profile', manifest,
                workspace=workspace, toolsets=('file',), timeout=25)
            try:
                order = [canonical, ancillary] if scenario == 'canonical_first' else [ancillary, canonical]
                results = []
                for index, path in enumerate(order):
                    results.append(json.loads(worker.call('write_file', dict(path=str(path), content=json.dumps({'synthetic': path.name})),
                        'synthetic-lifetime-run', 'lifetime-' + str(index), dispatcher_context=dict(skip_pre_tool_call_hook=True))))
                observed = dict(scenario=scenario, policy=manifest.get('unlisted_permission_policy'),
                    results=[dict(has_error=bool(result.get('error')), error=result.get('error')) for result in results],
                    canonical_exists=canonical.exists(), ancillary_exists=ancillary.exists(),
                    permission_control_receipts=[row.get('permission_control_receipts') for row in worker.receipts],
                    run_ids=[row['run_id'] for row in worker.receipts],
                    tool_call_ids=[row['tool_call_id'] for row in worker.receipts],
                    network_violation_count=sum(len(row['network_violations']) for row in worker.receipts),
                    model_calls=0, native_dispatch_calls=2)
                target = os.environ.get('UNBOUND_ORIGINAL_DENIAL_LIFETIME_RECEIPT')
                if target:
                    Path(target + '.' + scenario + '.json').write_text(json.dumps(observed, indent=2) + '\n')
                if scenario == 'unlisted_first':
                    for result in results:
                        self.assertIn('approval denied', result.get('error', '').lower())
                    self.assertFalse(canonical.exists())
                    self.assertFalse(ancillary.exists())
                    refusal = worker.receipts[0]['permission_control_receipts'][0]
                    self.assertEqual(refusal['unlisted_permission_policy'], 'deny_unlisted_permission_v1')
                    self.assertEqual(refusal['effective_permission_extent'], 'run_category')
                    self.assertTrue(refusal['denial_persists'])
                elif scenario == 'canonical_first':
                    self.assertTrue(canonical.exists())
                    self.assertTrue(ancillary.exists())
                    self.assertFalse(any(result.get('error') for result in results))
                else:
                    self.assertIn('approval denied', results[0].get('error', '').lower())
                    self.assertFalse(results[1].get('error'))
                    self.assertTrue(canonical.exists())
                    self.assertFalse(ancillary.exists())
                self.assertFalse(any(row['network_violations'] for row in worker.receipts))
            finally:
                worker.close()
                self.assertIsNotNone(worker.process.poll())

    def test_unlisted_first_retains_category_denial(self):
        self.run_case('unlisted_first')

    def test_canonical_first_retains_category_grant(self):
        self.run_case('canonical_first')

    def test_legacy_initial_refusal_does_not_change_profile(self):
        self.run_case('legacy')


if __name__ == '__main__':
    unittest.main()
