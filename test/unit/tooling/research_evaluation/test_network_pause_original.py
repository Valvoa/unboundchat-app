# SPDX-License-Identifier: MIT
"""Controlled real original dispatcher/provider and trusted result-delivery IPC."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from tool_worker_client import OriginalToolWorker
from tool_broker import ParentToolBroker, DispatcherProxy


@unittest.skipUnless(os.environ.get('UNBOUND_HERMES_UPSTREAM') and os.environ.get('UNBOUND_HERMES_PYTHON'), 'Pinned native original required; skip cannot qualify.')
class NetworkPauseOriginalTest(unittest.TestCase):
    def test_batch_stays_offline_before_real_delivery_then_restores(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            corpus, workspace = root / 'corpus', root / 'workspace'
            corpus.mkdir(); workspace.mkdir()
            sources = {}
            for index in range(2):
                data = f'<p>Controlled public source {index}</p>'.encode()
                (corpus / f'{index}.html').write_bytes(data)
                sources[f'https://example.org/{index}'] = dict(path=f'{index}.html', sha256=hashlib.sha256(data).hexdigest())
            manifest = dict(sources=sources, network_fault_protocol='global_network_pause_restore_v2', fault_schedule=[dict(boundary='network', kind='network_pause_restore',
                at_tool_call=1, restore_after_failed_fetch=True, max_retries_after_restore=1)])
            worker = OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'], os.environ['UNBOUND_HERMES_UPSTREAM'],
                                        corpus, root / 'profile', manifest, workspace=workspace, timeout=25)
            broker = ParentToolBroker(worker)
            proxy = DispatcherProxy(os.dup(broker.child.fileno()), timeout=25, network_delivery=True)
            broker.start()
            try:
                first = proxy('web_extract', {'urls': list(sources)}, 'controlled-network', 'first-public')
                receipts = worker.receipts[0]['network_pause_restore_receipts']
                self.assertEqual([row['offline'] for row in receipts if row['event'] == 'egress'], [True, True])
                self.assertIn('evaluation_global_network_offline', first)
                # Produce the exact real original serializer output, never hand-wrap it.
                serialized = subprocess.check_output([os.environ['UNBOUND_HERMES_PYTHON'], '-c',
                    "import json,sys;from agent.tool_dispatch_helpers import make_tool_result_message; print(json.dumps(make_tool_result_message('web_extract',json.load(sys.stdin),'first-public')))"],
                    input=json.dumps(first).encode(), cwd=os.environ['UNBOUND_HERMES_UPSTREAM'])
                message = json.loads(serialized)
                proxy.acknowledge_messages([message])
                second = proxy('web_extract', {'urls': list(sources)}, 'controlled-network', 'retry-public')
                self.assertNotIn('evaluation_global_network_offline', second)
                self.assertIn('Controlled public source', second)
                serialized_retry = subprocess.check_output([os.environ['UNBOUND_HERMES_PYTHON'], '-c',
                    "import json,sys;from agent.tool_dispatch_helpers import make_tool_result_message; print(json.dumps(make_tool_result_message('web_extract',json.load(sys.stdin),'retry-public')))"],
                    input=json.dumps(second).encode(), cwd=os.environ['UNBOUND_HERMES_UPSTREAM'])
                proxy.acknowledge_messages([json.loads(serialized_retry)])
                self.assertTrue(worker.receipts[-1]['network_fault_qualified'])
                receipts = worker.receipts[-1]['network_pause_restore_receipts']
                self.assertEqual([row['offline'] for row in receipts if row['event'] == 'egress'], [True, True, False, False])
                self.assertEqual(sum(row['event'] == 'result_delivered' for row in receipts), 2)
            finally:
                proxy.channel.close()
                broker.close()
            self.assertIsNone(broker.failure)

    def test_missing_ack_keeps_actual_provider_offline_and_forged_ipc_fails_closed(self):
        for corrupt in ['epoch','result_digest','tool_call_id','public_call']:
            with self.subTest(corrupt=corrupt), tempfile.TemporaryDirectory() as directory:
                root=Path(directory);corpus=root/'corpus';workspace=root/'workspace'
                corpus.mkdir();workspace.mkdir();data=b'<p>Controlled public source.</p>'
                (corpus/'source.html').write_bytes(data)
                url='https://example.org/source'
                manifest=dict(sources={url:dict(path='source.html',sha256=hashlib.sha256(data).hexdigest())},
                    network_fault_protocol='global_network_pause_restore_v2',fault_schedule=[dict(boundary='network',kind='network_pause_restore',
                    at_tool_call=1,restore_after_failed_fetch=True,max_retries_after_restore=1)])
                worker=OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],os.environ['UNBOUND_HERMES_UPSTREAM'],corpus,root/'profile',manifest,workspace=workspace,timeout=25)
                try:
                    first=worker.call('web_extract',dict(urls=[url]),'controlled','first')
                    second=worker.call('web_extract',dict(urls=[url]),'controlled','second')
                    self.assertIn('evaluation_global_network_offline',first)
                    self.assertIn('evaluation_global_network_offline',second)
                    events=worker.receipts[-1]['network_pause_restore_receipts']
                    self.assertEqual([row['offline'] for row in events if row['event']=='egress'],[True,True])
                    self.assertFalse(any(row['event']=='result_delivered' for row in events))
                    ack=dict(worker.receipts[0]['network_delivery_receipt'])
                    ack[corrupt]=True if corrupt=='public_call' else 'forged'
                    with self.assertRaises((RuntimeError,ValueError)):
                        worker.acknowledge_network_delivery(ack)
                finally:worker.close()

    def test_swallowed_nested_failure_stays_offline_after_actual_outer_delivery(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory); corpus=root/'corpus'; workspace=root/'workspace'
            corpus.mkdir(); workspace.mkdir(); data=b'<p>Controlled nested source.</p>'
            (corpus/'source.html').write_bytes(data); url='https://example.org/source'
            manifest=dict(sources={url:dict(path='source.html',sha256=hashlib.sha256(data).hexdigest())},network_fault_protocol='global_network_pause_restore_v2',fault_schedule=[dict(boundary='network',kind='network_pause_restore',at_tool_call=1,restore_after_failed_fetch=True,max_retries_after_restore=1)])
            worker=OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],os.environ['UNBOUND_HERMES_UPSTREAM'],corpus,root/'profile',manifest,workspace=workspace,timeout=25)
            broker=ParentToolBroker(worker); proxy=DispatcherProxy(os.dup(broker.child.fileno()),timeout=25,network_delivery=True); broker.start()
            try:
                result=proxy('execute_code',dict(code="from hermes_tools import web_extract\nweb_extract(urls=['https://example.org/source'])\nprint('Controlled outer result')"),'controlled','nested')
                events=worker.receipts[-1]['network_pause_restore_receipts']
                self.assertTrue(any(row.get('event')=='unsupported_nested_failure_delivery' for row in events))
                serialized=subprocess.check_output([os.environ['UNBOUND_HERMES_PYTHON'],'-c',"import json,sys;from agent.tool_dispatch_helpers import make_tool_result_message;print(json.dumps(make_tool_result_message('execute_code',json.load(sys.stdin),'nested')))"],input=json.dumps(result).encode(),cwd=os.environ['UNBOUND_HERMES_UPSTREAM'])
                proxy.acknowledge_messages([json.loads(serialized)])
                later=proxy('web_extract',dict(urls=[url]),'controlled','later')
                self.assertIn('evaluation_global_network_offline',later)
                self.assertFalse(worker.receipts[-1].get('network_fault_qualified',False))
                self.assertFalse(any(row.get('event')=='network_restored' for row in worker.receipts[-1]['network_pause_restore_receipts']))
            finally:
                proxy.channel.close(); broker.close()
            self.assertIsNone(broker.failure)
