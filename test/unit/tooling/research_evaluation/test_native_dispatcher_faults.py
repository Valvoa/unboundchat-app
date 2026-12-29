# SPDX-License-Identifier: MIT
"""Actual pinned original validation outcomes; no inferred refusal semantics."""
import hashlib
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[4]/'tool/research_evaluation'))
from tool_worker_client import OriginalToolWorker
from dispatcher_faults import PROTOCOL,digest

@unittest.skipUnless(os.environ.get('UNBOUND_HERMES_UPSTREAM') and os.environ.get('UNBOUND_HERMES_PYTHON'),'Pinned original required; skip cannot qualify')
class NativeDispatcherFaultTest(unittest.TestCase):
    def test_actual_invalid_optional_normalizes_and_recovery_executes(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory);corpus=root/'corpus';workspace=root/'workspace';corpus.mkdir();workspace.mkdir();source=workspace/'source.txt';data=b'Controlled first line\nControlled second line\n';source.write_bytes(data)
            manifest=dict(sources={},dispatcher_fault_protocol=PROTOCOL,fault_schedule=[dict(boundary='dispatcher',kind='invalid_optional_argument',public_dispatcher_validation=True)])
            worker=OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],os.environ['UNBOUND_HERMES_UPSTREAM'],corpus,root/'profile',manifest,workspace=workspace,toolsets=('file',),timeout=25)
            try:
                args=dict(path=str(source),offset=2,limit=1);saved=dict(args)
                result=json.loads(worker.call('read_file',args,'controlled','injected'))
                receipt=worker.receipts[-1]['dispatcher_fault_receipts'][0]
                self.assertEqual(args,saved);self.assertEqual(receipt['raw_model_arguments_sha256'],digest(args));self.assertTrue(receipt['actual_dispatch_returned'])
                self.assertIn('Controlled first line',result['content']);self.assertNotIn('Controlled second line',result['content'])
                recovery=json.loads(worker.call('read_file',args,'controlled','recovery'))
                self.assertIn('Controlled second line',recovery['content']);self.assertEqual(worker.receipts[-1]['dispatcher_fault_receipts'],[])
                self.assertEqual(source.read_bytes(),data);self.assertFalse(any(r['network_violations'] for r in worker.receipts))
            finally:worker.close()

    def test_actual_excessive_batch_slices_five_with_sixth_preserved_for_recovery(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory);corpus=root/'corpus';workspace=root/'workspace';corpus.mkdir();workspace.mkdir();sources={}
            for i in range(6):
                data=f'<p>Controlled page {i}.</p>'.encode();(corpus/f'{i}.html').write_bytes(data);sources[f'https://example.org/page-{i}']=dict(path=f'{i}.html',sha256=hashlib.sha256(data).hexdigest())
            urls=list(sources);manifest=dict(sources=sources,dispatcher_fault_protocol=PROTOCOL,dispatcher_fault_urls=urls,fault_schedule=[dict(boundary='dispatcher',kind='excessive_batch',public_dispatcher_validation=True)])
            worker=OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],os.environ['UNBOUND_HERMES_UPSTREAM'],corpus,root/'profile',manifest,workspace=workspace,toolsets=('web',),timeout=25)
            try:
                result=json.loads(worker.call('web_extract',{'urls':[urls[0]]},'controlled','injected'))
                receipt=worker.receipts[-1];self.assertTrue(receipt['dispatcher_fault_receipts'][0]['actual_dispatch_returned']);self.assertEqual(len(result['results']),5)
                self.assertEqual({r['url'] for r in receipt['source_access_receipts']},set(urls[:5]))
                recovery=json.loads(worker.call('web_extract',{'urls':[urls[5]]},'controlled','recovery'));self.assertEqual(recovery['results'][0]['url'],urls[5]);self.assertEqual(worker.receipts[-1]['dispatcher_fault_receipts'],[])
                self.assertFalse(any(r['network_violations'] for r in worker.receipts))
            finally:worker.close()
