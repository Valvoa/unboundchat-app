# SPDX-License-Identifier: MIT
import json
import copy
import os
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'tool/research_evaluation'))
from score_hermes_task import score
from tool_worker_client import OriginalToolWorker


@unittest.skipUnless(os.environ.get('UNBOUND_HERMES_UPSTREAM') and os.environ.get('UNBOUND_HERMES_PYTHON'),
    'Pinned original isolated interpreter required; skips do not qualify nested readback.')
class NestedArtifactReadbackTest(unittest.TestCase):
    def test_actual_nested_readback_is_credited_only_in_declared_future_contract(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            corpus = base / 'corpus'
            corpus.mkdir()
            workspace = base / 'workspace'
            workspace.mkdir()
            path = workspace / 'report.txt'
            path.write_text('Verified final artifact.\n')
            worker = OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],
                os.environ['UNBOUND_HERMES_UPSTREAM'], corpus, base / 'profile',
                dict(sources={}), workspace=workspace, timeout=25)
            try:
                actual = worker.call('execute_code', dict(code='import json\nfrom hermes_tools import read_file\n'
                    f'print(json.dumps(read_file({str(path)!r})))'), 'nested-proof', 'actual-read')
                self.assertEqual(json.loads(actual)['tool_calls_made'], 1)
                messages = [dict(role='assistant', tool_calls=[dict(id='actual-read',
                    function=dict(name='execute_code', arguments=json.dumps(dict(code='withheld'))))]),
                    dict(role='tool', tool_call_id='actual-read', content=actual)]
                result = dict(result=dict(completed=True, failed=False, messages=messages),
                              local_source_call_receipts=worker.receipts)
                task = dict(id='nested-artifact', qualification=dict(source_status='qualified',
                    oracle_status='qualified', scope='bounded_subquestion_not_whole_original',
                    original_readback_contract='observed_file_operations_v2'),
                    oracles=dict(artifacts=[dict(path='/chat/report.txt', equals='Verified final artifact.\n')],
                                 readback_paths=['/chat/report.txt']))
                mapping = dict(artifact_paths={'/chat/report.txt':str(path)}, workspace_root=str(workspace))
                terminal = dict(payload=dict(status='completed'))
                self.assertEqual(score(task, mapping, result, terminal)['status'], 'passed')
                spoof = worker.call('execute_code', dict(code=f'print({json.loads(actual)["output"]!r})'),
                                    'nested-proof', 'stdout-only')
                self.assertEqual(json.loads(spoof)['tool_calls_made'], 0)
                spoof_messages = [dict(role='assistant', tool_calls=[dict(id='stdout-only',
                    function=dict(name='execute_code', arguments=json.dumps(dict(code='withheld'))))]),
                    dict(role='tool', tool_call_id='stdout-only', content=spoof)]
                spoof_result = dict(result=dict(completed=True, failed=False, messages=spoof_messages),
                                    local_source_call_receipts=worker.receipts)
                self.assertIn('artifact_not_reopened:/chat/report.txt',
                              score(task,mapping,spoof_result,terminal)['failures'])
                del task['qualification']['original_readback_contract']
                self.assertIn('artifact_not_reopened:/chat/report.txt', score(task,mapping,result,terminal)['failures'])
                task['qualification']['original_readback_contract'] = 'observed_file_operations_v2'
                result['local_source_call_receipts'] = []
                self.assertIn('artifact_not_reopened:/chat/report.txt', score(task,mapping,result,terminal)['failures'])
                result['local_source_call_receipts'] = worker.receipts
                original = copy.deepcopy(worker.receipts)
                for field, invalid in [('observer_contract', 'legacy'), ('offset', True),
                                       ('limit', 0), ('stable', False), ('successful', False)]:
                    mutated = copy.deepcopy(original)
                    mutated[0]['local_source_read_receipts'][0][field] = invalid
                    result['local_source_call_receipts'] = mutated
                    self.assertIn('artifact_not_reopened:/chat/report.txt', score(task,mapping,result,terminal)['failures'])
                result['local_source_call_receipts'] = original
                messages[1]['content'] = json.dumps(dict(status='error', exit_code=1))
                self.assertIn('artifact_not_reopened:/chat/report.txt', score(task,mapping,result,terminal)['failures'])
                messages[1]['content'] = actual
                path.write_text('Changed after read.\n')
                self.assertIn('artifact_not_reopened:/chat/report.txt', score(task,mapping,result,terminal)['failures'])
            finally:
                worker.close()
