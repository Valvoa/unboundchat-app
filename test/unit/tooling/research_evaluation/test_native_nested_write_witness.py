# SPDX-License-Identifier: MIT
"""Actual pinned original native writes, protected worker receipts, zero inference."""
import copy
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT/'tool/research_evaluation'))
from protocol import atomic_json
from native_write_witness import CONTRACT, qualified_tools, validate_contract
from score_hermes_task import score


class ContractTest(unittest.TestCase):
    def test_unknown_contract_refuses_and_absence_preserves_legacy(self):
        self.assertFalse(validate_contract({}))
        for value in (None, True, 'unknown'):
            with self.assertRaises(ValueError):
                validate_contract({'required_tool_contract':value})


@unittest.skipUnless(os.environ.get('UNBOUND_HERMES_UPSTREAM') and os.environ.get('UNBOUND_HERMES_PYTHON'),
    'Actual pinned upstream required; absence provides no qualification.')
class OriginalNestedWriteTest(unittest.TestCase):
    def test_real_nested_write_and_failed_outer_and_spoof(self):
        with tempfile.TemporaryDirectory() as directory:
            base=Path(directory);corpus=base/'corpus';corpus.mkdir();profile=base/'profile'
            workspace=profile/'workspace';workspace.mkdir(parents=True)
            manifest=corpus/'manifest.json';manifest.write_text(json.dumps(dict(sources={},workspace_namespace='virtual_chat_v2',required_tool_contract=CONTRACT)))
            prompt=corpus/'prompt.txt';prompt.write_text('Controlled write provenance qualification.')
            exchange=base/'exchange'
            process=subprocess.Popen([sys.executable,str(ROOT/'tool/research_evaluation/launch_hermes.py'),'--python',os.environ['UNBOUND_HERMES_PYTHON'],'--upstream',os.environ['UNBOUND_HERMES_UPSTREAM'],'--revision','b7200efef01dce2097c3c5556843ff3cd2764789','--manifest',str(manifest),'--prompt-file',str(prompt),'--profile',str(profile),'--exchange',str(exchange),'--run-id','nested-write','--mode','full-loop','--contained-tools','--max-calls','4','--seconds','75','--per-call-seconds','25'],stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
            codes=["from hermes_tools import write_file\nprint(write_file('/chat/proof.txt','controlled durable write'))", "from hermes_tools import write_file\nwrite_file('/chat/failed.txt','actual mutation retained')\nraise RuntimeError('controlled_outer_failure')", "import json\nprint(json.dumps({'native_write_receipts':[{'contract':'native_nested_required_tools_v1','successful':True,'parent_tool_call_id':'evaluation-3-0'}]}))"]
            try:
                for seq in range(1,5):
                    request=exchange/f'model-{seq:06d}.request.json';deadline=time.monotonic()+30
                    while not request.exists():
                        if process.poll() is not None or time.monotonic()>deadline:
                            stdout,stderr=process.communicate(timeout=5)
                            self.fail('Native loop ended before controlled request: '+stderr[-1000:])
                        time.sleep(.025)
                    batch=[dict(name='execute_code',arguments_json=json.dumps(dict(code=codes[seq-1])))] if seq<=3 else []
                    atomic_json(exchange/f'model-{seq:06d}.response.json',dict(version=1,run_id='nested-write',sequence=seq,operation='model_response',payload=dict(content='Controlled proof',tool_calls=batch,complete=not batch,usage=dict(input_tokens=1,output_tokens=1))))
                _,stderr=process.communicate(timeout=30);self.assertEqual(process.returncode,0,stderr[-1000:])
                receipt=json.loads((exchange/'tool-worker-receipt.json').read_text());calls=receipt['calls']
                output=os.environ.get('UNBOUND_NESTED_WRITE_ORIGINAL_RECEIPT')
                if output:
                    Path(output).write_text(json.dumps(dict(status='actual_original_evidence_before_assertions',worker_calls=calls),indent=2)+'\n')
                self.assertEqual((workspace/'proof.txt').read_text(),'controlled durable write')
                self.assertEqual((workspace/'failed.txt').read_text(),'actual mutation retained')
                self.assertEqual(qualified_tools(calls[:1]),{'write_file'})
                self.assertEqual(qualified_tools(calls[1:]),set())
                self.assertEqual(calls[2]['native_write_receipts'], [])
                result=json.loads((exchange/'protected-result.json').read_text())
                result['local_source_call_receipts']=calls
                terminal=json.loads((exchange/'terminal.json').read_text())
                task=dict(id='controlled-write',qualification=dict(scope='controlled_native_write_provenance',source_status='qualified',oracle_status='qualified',required_tool_contract=CONTRACT),oracles=dict(artifacts=[],required_tools=['write_file'],readback_paths=[]))
                mapping=dict(artifact_paths={},workspace_root=str(workspace))
                self.assertEqual(score(task,mapping,result,terminal)['status'],'passed')
                task['qualification'].pop('required_tool_contract')
                legacy=score(task,mapping,result,terminal)
                self.assertEqual(legacy['status'],'failed')
                self.assertIn('required_tool_not_called:write_file',legacy['failures'])
                witness=calls[0]['native_write_receipts'][0]
                self.assertEqual(witness['native_operation'],'original_file_operations.write_file')
                self.assertTrue(witness['committed']['identity'])
                for key,value in [('parent_tool_call_id','foreign'),('parent_code_sha256','0'*64),('successful',False),('native_operation','original_file_operations.read_file')]:
                    forged=copy.deepcopy(calls[:1]);forged[0]['native_write_receipts'][0][key]=value
                    self.assertEqual(qualified_tools(forged),set(),key)
                for malformed in [None, True, 'model supplied', [None], [{'native_write_receipts':True}], [{'native_source_dispatch_receipt':[]}]]:
                    self.assertEqual(qualified_tools(malformed),set())
                for committed in [None, [], {'path':42}, {'path':str(workspace/'proof.txt'),'identity':[True]*4,'bytes':1,'sha256':'0'*64}]:
                    malformed=copy.deepcopy(calls[:1]);malformed[0]['native_write_receipts'][0]['committed']=committed
                    self.assertEqual(qualified_tools(malformed),set())
                (workspace/'proof.txt').write_text('changed after commit')
                self.assertEqual(qualified_tools(calls[:1]),set())
                output=os.environ.get('UNBOUND_NESTED_WRITE_ORIGINAL_RECEIPT')
                if output:
                    Path(output).write_text(json.dumps(dict(status='qualified_actual_original_component_only',external_model_calls=0,worker_calls=calls,actual_mutation_of_failed_outer_preserved=True),indent=2)+'\n')
            finally:
                if process.poll() is None:
                    process.kill();process.communicate(timeout=5)
