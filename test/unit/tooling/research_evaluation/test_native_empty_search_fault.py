# SPDX-License-Identifier: MIT
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[4]/'tool/research_evaluation'))
from tool_worker_client import OriginalToolWorker
from source_faults import SEARCH_PROTOCOL

@unittest.skipUnless(os.environ.get('UNBOUND_HERMES_UPSTREAM') and os.environ.get('UNBOUND_HERMES_PYTHON'),'Pinned original required; skip cannot qualify')
class NativeEmptySearchFaultTest(unittest.TestCase):
    def test_actual_selected_provider_empty_result_then_native_recovery(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory);corpus=root/'corpus';workspace=root/'workspace';corpus.mkdir();workspace.mkdir()
            manifest=dict(sources={},search={query:[dict(url='https://example.org/source',title='Controlled source',description='Controlled evidence')] for query in ['controlled query','recovery query']},search_fault_protocol=SEARCH_PROTOCOL,search_fault_scope='direct_public_search_only',fault_schedule=[dict(boundary='search',kind='empty_search',at_tool_call=1,empty_result_count=1)])
            worker=OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],os.environ['UNBOUND_HERMES_UPSTREAM'],corpus,root/'profile',manifest,workspace=workspace,toolsets=('web',),timeout=25)
            try:
                first=json.loads(worker.call('web_search',dict(query='controlled query'),'controlled','empty'))
                self.assertEqual(first['data']['web'],[])
                self.assertEqual(len(worker.receipts[-1]['search_fault_receipts']),1)
                second=json.loads(worker.call('web_search',dict(query='recovery query'),'controlled','recovery'))
                self.assertTrue(second['data']['web']);self.assertEqual(worker.receipts[-1]['search_fault_receipts'],[])
                self.assertFalse(any(row['network_violations'] for row in worker.receipts))
            finally:worker.close()

    def test_actual_nested_native_search_is_unchanged_and_does_not_qualify(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory);corpus=root/'corpus';workspace=root/'workspace';corpus.mkdir();workspace.mkdir()
            manifest=dict(sources={},search={query:[dict(url='https://example.org/source',title='Controlled source',description='Controlled evidence')] for query in ['controlled query','recovery query']},search_fault_protocol=SEARCH_PROTOCOL,search_fault_scope='direct_public_search_only',fault_schedule=[dict(boundary='search',kind='empty_search',at_tool_call=1,empty_result_count=1)])
            worker=OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],os.environ['UNBOUND_HERMES_UPSTREAM'],corpus,root/'profile',manifest,workspace=workspace,toolsets=('web','code_execution'),timeout=25)
            try:
                nested=json.loads(worker.call('execute_code',dict(code="from hermes_tools import web_search\nprint(web_search(query='controlled query'))"),'controlled','nested'))
                self.assertEqual(nested['exit_code'],0);self.assertIn('Controlled source',nested['output'])
                self.assertEqual(worker.receipts[-1]['search_fault_receipts'],[])
                self.assertEqual(worker.receipts[-1]['search_fault_observations'][0]['status'],'not_qualified')
                direct=json.loads(worker.call('web_search',dict(query='recovery query'),'controlled','direct'))
                self.assertEqual(direct['data']['web'],[])
                self.assertEqual(worker.receipts[-1]['search_fault_receipts'][0]['public_call'],2)
                self.assertFalse(any(row['network_violations'] for row in worker.receipts))
            finally:worker.close()
