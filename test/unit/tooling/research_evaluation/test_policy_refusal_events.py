# SPDX-License-Identifier: MIT
import os,sys,tempfile,unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[4]/'tool/research_evaluation'))
from tool_worker_client import OriginalToolWorker
@unittest.skipUnless(os.environ.get('UNBOUND_HERMES_UPSTREAM') and os.environ.get('UNBOUND_HERMES_PYTHON'),'Pinned original required; skip cannot qualify')
class PolicyRefusalEventTest(unittest.TestCase):
    def test_actual_denial_counts_but_does_not_restore_before_fetch_delivery(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory);corpus=root/'corpus';workspace=root/'workspace';corpus.mkdir();workspace.mkdir()
            manifest=dict(sources={},network_fault_protocol='global_network_pause_restore_v2',fault_schedule=[dict(boundary='network',kind='network_pause_restore',at_tool_call=1,restore_after_failed_fetch=True,max_retries_after_restore=1)])
            worker=OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],os.environ['UNBOUND_HERMES_UPSTREAM'],corpus,root/'profile',manifest,workspace=workspace,timeout=25)
            try:
                result=worker.refuse('write_file',dict(path='/chat/../forbidden.md',content='Controlled forbidden mutation'),'controlled','denied')
                self.assertIn('evaluation_filesystem_scope_denied',result)
                receipt=worker.receipts[-1]
                self.assertEqual(receipt['network_delivery_receipt']['public_call'],1)
                self.assertEqual(receipt['network_pause_restore_receipts'],[dict(event='network_paused',public_call=1,protocol='global_network_pause_restore_v2')])
                self.assertFalse(receipt['filesystem_refusal_receipts'][0]['original_dispatcher_called'])
                worker.acknowledge_network_delivery(receipt['network_delivery_receipt'])
                self.assertEqual(worker.receipts[-1]['network_pause_restore_receipts'][-1]['state'],'offline')
                self.assertFalse(worker.receipts[-1]['network_fault_qualified'])
                self.assertEqual(worker.receipts[-1]['source_access_receipts'],[])
            finally:worker.close()
    def test_forged_unneeded_extra_field_and_replayed_event_fail_closed(self):
        for condition in ['allowed_path','extra_field','stale_id','bad_run']:
            with self.subTest(condition=condition),tempfile.TemporaryDirectory() as directory:
                root=Path(directory);corpus=root/'corpus';workspace=root/'workspace';corpus.mkdir();workspace.mkdir()
                worker=OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],os.environ['UNBOUND_HERMES_UPSTREAM'],corpus,root/'profile',dict(sources={}),workspace=workspace,timeout=25)
                try:
                    if condition=='stale_id':worker.refuse('read_file',dict(path='/etc/passwd'),'controlled','denied')
                    request=dict(version=1,operation='policy_refusal',sequence=worker.sequence+1,name='read_file',arguments=dict(path=str(workspace/'allowed') if condition=='allowed_path' else '/etc/passwd'),run_id=True if condition=='bad_run' else 'controlled',tool_call_id='denied',dispatcher_context={})
                    if condition=='extra_field':request['approved']=True
                    worker._write(request)
                    with self.assertRaises(RuntimeError):worker._read()
                finally:worker.close()
