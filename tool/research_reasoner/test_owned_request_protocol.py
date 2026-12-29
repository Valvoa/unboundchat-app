# SPDX-License-Identifier: MIT
"""Controlled v6 ownership checks; no account inference or external network."""
import hashlib
import json
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

from bridge_driver import serve
from codex_reasoner import ReasonerFailure, private_json, TRANSPORT_VERSION
from owned_request_protocol import OwnedRequestProfile, OwnedRequest


class OwnedProtocolTest(unittest.TestCase):
    def test_empty_v5_ledger_cannot_resume_v6(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            private_json(root/'reasoner-ledger.json', {'transport':TRANSPORT_VERSION,
                'calls':[], 'limits':{'seconds':1,'model_calls':2,'tokens':100,
                  'per_call_seconds':1,'request_bytes':180000,'response_bytes':80000},
                'deadline_unix':time.time()-1})
            with self.assertRaisesRegex(ReasonerFailure, 'resume_transport_mismatch'):
                serve(root,seconds=1,calls=2,tokens=100,per_call_seconds=1,
                      owned_profile=OwnedRequestProfile())

    def test_no_child_failure_ack_is_truthful(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d); trace=root/'trace'
            private_json(trace/'execution.json', {'child_started':False,'direct_child_reaped':False,
                                                  'owned_pid':None,'returncode':None})
            owner=OwnedRequest(root,{'run_id':'run','sequence':1},'a'*64)
            ack=owner.retirement(trace,failure='context_byte_budget_exceeded')
            self.assertEqual(ack['retirement_state'],'no_child_started')
            self.assertFalse(ack['direct_child_reaped'])
            self.assertIsNone(ack['owned_pid'])

    def test_bool_cancel_identity_does_not_equal_int(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d);owner=OwnedRequest(root,{'run_id':'run','sequence':1},'a'*64)
            private_json(root/'model-000001.cancel.json',{'version':True,'run_id':'run',
                 'sequence':True,'operation':'model_cancel','request_sha256':'a'*64})
            with self.assertRaisesRegex(ReasonerFailure,'owned_cancel_identity_mismatch'):
                owner.cancelled()

    def test_pending_reservation_resume_never_calls_model(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d);profile=OwnedRequestProfile()
            private_json(root/'reasoner-ledger.json',{'transport':profile.transport_version,
              'owned_phases':['compression','main'],
              'calls':[{'sequence':1,'owned_state':'executing','request_sha256':'a'*64}],
              'limits':{'seconds':1,'model_calls':2,'tokens':100,'per_call_seconds':1,
                         'request_bytes':180000,'response_bytes':80000},
              'deadline_unix':time.time()+1,'run_id':'run'})
            with patch('bridge_driver.reason') as model:
                with self.assertRaisesRegex(ReasonerFailure,'owned_interrupted_request_unreconciled'):
                    serve(root,seconds=1,calls=2,tokens=100,per_call_seconds=1,owned_profile=profile)
                model.assert_not_called()
            self.assertEqual(len(json.loads((root/'reasoner-ledger.json').read_text())['calls']),1)



class ActualOwnedBridgeTest(unittest.TestCase):
    def setUp(self):
        import functools
        from codex_reasoner import reason
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.root=Path(self.temp.name)
        self.cli=self.root/'synthetic-cli'
        self.printed=self.root/'synthetic-cli.printed'
        import sys
        self.cli.write_text('#!'+sys.executable+'\n'+'PRINTED='+repr(str(self.printed))+'\n'+'''import json,sys,time,signal,subprocess,hashlib,pathlib
payload=json.loads(sys.stdin.read().split('APP_MODEL_REQUEST:\\n',1)[1])
if payload.get('hold'):
 child=subprocess.Popen([sys.executable,'-c','import time;time.sleep(60)'])
 def stop(*args):
  child.wait(timeout=2);sys.exit(0)
 signal.signal(signal.SIGTERM,stop)
 print(json.dumps({'child_pid':child.pid}),flush=True)
 if not payload.get('unknown_usage'):print(json.dumps({'type':'turn.completed','usage':{'input_tokens':7,'cached_input_tokens':0,'output_tokens':2}}),flush=True)
 pathlib.Path(PRINTED).touch()
 time.sleep(60)
else:
 print(json.dumps({'type':'item.completed','item':{'type':'agent_message','text':json.dumps({'content':json.dumps([hashlib.sha256(pathlib.Path(sys.argv[i+1]).read_bytes()).hexdigest() for i,a in enumerate(sys.argv[:-1]) if a=='--image']),'complete':True,'tool_calls':[]})}}))
 print(json.dumps({'type':'turn.completed','usage':{'input_tokens':11,'cached_input_tokens':0,'output_tokens':3}}))
''');self.cli.chmod(0o700)
        catalog=patch('codex_reasoner.isolated_model_catalog',side_effect=lambda work,env:(work/'synthetic.json',{'synthetic':True}));catalog.start();self.addCleanup(catalog.stop)
        real=patch('bridge_driver.reason',functools.partial(reason,executable=str(self.cli)));real.start();self.addCleanup(real.stop)
        self.profile=OwnedRequestProfile(phases=('main','compression','aux_ocr','aux_ui'))

    def request(self,sequence=1,phase='main',**extra):
        payload={'messages':[],'tools':[],'run_id':'run','model_request_seq':sequence,
                 'reasoner_transport':self.profile.transport_version,'request_kind':phase,**extra}
        path=self.root/f'model-{sequence:06d}.request.json'
        private_json(path,{'version':1,'run_id':'run','sequence':sequence,'operation':'model_request','payload':payload})
        return path

    def serve(self):
        return serve(self.root,seconds=60,calls=4,tokens=1000,per_call_seconds=30,
                     request_bytes=1048576,owned_profile=self.profile)

    def terminal(self):
        private_json(self.root/'terminal.json',{'version':1,'run_id':'run','operation':'terminal','payload':{'status':'cancelled'}})

    def writer(self,action):
        import threading
        errors=[]
        def run():
            try:action()
            except BaseException as e:errors.append(e)
        thread=threading.Thread(target=run);thread.start()
        self.addCleanup(lambda:thread.join(timeout=5))
        return thread,errors

    def until(self,predicate):
        deadline=time.monotonic()+30
        while not predicate():
            if time.monotonic()>deadline:raise AssertionError('controlled boundary not observed')
            time.sleep(.01)

    def test_actual_cancel_before_terminal_reaps_cli_descendant_and_preserves_shared_usage(self):
        import os,subprocess,sys
        first=self.request(hold=True)
        foreign=subprocess.Popen([sys.executable,'-c','import time;time.sleep(30)'],start_new_session=True)
        self.addCleanup(lambda:(foreign.terminate(),foreign.wait(timeout=3)))
        def control():
            trace=self.root/'model-000001.request-trace/execution.json'
            self.until(lambda:trace.exists() and json.loads(trace.read_text()).get('child_started') is True)
            self.until(self.printed.exists)
            private_json(self.root/'model-000001.cancel.json',{'version':1,'run_id':'run','sequence':1,'operation':'model_cancel','request_sha256':hashlib.sha256(first.read_bytes()).hexdigest()})
            self.until(lambda:(self.root/'model-000001.retired.json').exists())
            self.assertFalse((self.root/'terminal.json').exists())
            self.request(2,'compression');self.until(lambda:(self.root/'model-000002.response.json').exists())
            self.request(3,'aux_ui');self.until(lambda:(self.root/'model-000003.response.json').exists())
            self.terminal()
        thread,errors=self.writer(control);result=self.serve();thread.join();self.assertEqual(errors,[])
        self.assertEqual(result['calls'],3)
        ledger=json.loads((self.root/'reasoner-ledger.json').read_text());self.assertEqual([x['sequence'] for x in ledger['calls']],[1,2,3])
        self.assertEqual(ledger['calls'][0]['usage'],{'input_tokens':7,'cached_input_tokens':0,'output_tokens':2})
        ack=json.loads((self.root/'model-000001.retired.json').read_text());self.assertTrue(ack['direct_child_reaped']);self.assertFalse(Path('/proc/'+str(ack['owned_pid'])).exists())
        events=json.loads((self.root/'model-000001.request-trace/events.json').read_text())['jsonl']
        child=json.loads(events.splitlines()[0])['child_pid'];self.assertFalse(Path('/proc/'+str(child)).exists())
        self.assertIsNone(foreign.poll());self.assertFalse((self.root/'model-000001.response.json').exists())
        self.assertEqual(ack['descendant_retirement'],'not_credited_by_this_ack')

    def test_actual_before_popen_failure_has_no_child_ack_preserves_original_failure(self):
        self.request(messages=None)
        result=self.serve();self.assertEqual(result['failure'],'invalid_model_request')
        ack=json.loads((self.root/'model-000001.retired.json').read_text());self.assertEqual(ack['retirement_state'],'no_child_started');self.assertFalse(ack['direct_child_reaped']);self.assertIsNone(ack['owned_pid'])
        self.assertEqual(json.loads((self.root/'reasoner-ledger.json').read_text())['calls'][0]['failure'],'invalid_model_request')

    def test_actual_torn_projection_recovers_without_reexecution(self):
        self.request()
        from owned_request_protocol import OwnedRequest
        with patch.object(OwnedRequest,'publish_ack',side_effect=OSError('controlled projection write failure')):
            with self.assertRaisesRegex(ReasonerFailure,'invalid_bridge_state'):self.serve()
        ledger=json.loads((self.root/'reasoner-ledger.json').read_text());self.assertEqual(len(ledger['calls']),1);self.assertEqual(ledger['calls'][0]['usage']['input_tokens'],11)
        self.assertFalse((self.root/'model-000001.retired.json').exists());self.assertFalse((self.root/'model-000001.response.json').exists())
        self.terminal()
        with patch('bridge_driver.reason') as model:
            result=self.serve();model.assert_not_called()
        self.assertEqual(result['calls'],1);self.assertTrue((self.root/'model-000001.retired.json').exists());self.assertTrue((self.root/'model-000001.response.json').exists())

    def test_actual_foreign_cancel_reaps_child_and_records_typed_refusal(self):
        request=self.request(hold=True)
        def control():
            trace=self.root/'model-000001.request-trace/execution.json'
            self.until(lambda:trace.exists() and json.loads(trace.read_text()).get('child_started') is True)
            private_json(self.root/'model-000001.cancel.json',{'version':1,'run_id':'foreign','sequence':1,'operation':'model_cancel','request_sha256':hashlib.sha256(request.read_bytes()).hexdigest()})
        thread,errors=self.writer(control);result=self.serve();thread.join();self.assertEqual(errors,[])
        self.assertEqual(result['failure'],'owned_cancel_identity_mismatch');ack=json.loads((self.root/'model-000001.retired.json').read_text());self.assertTrue(ack['direct_child_reaped']);self.assertFalse(Path('/proc/'+str(ack['owned_pid'])).exists())


    def test_auxiliary_tool_grants_and_unknown_phase_rejected_before_child(self):
        for phase,extra,error in [('aux_ocr',{'tools':[{'name':'write_file'}]},'owned_auxiliary_tools_not_empty'),('browser',{},'owned_request_phase_not_declared')]:
            with self.subTest(phase=phase):
                self.request(phase=phase,**extra)
                with self.assertRaisesRegex(ReasonerFailure,error):self.serve()
                self.assertFalse((self.root/'model-000001.request-trace').exists())

    def test_actual_png_jpeg_webp_auxiliary_bytes_unchanged(self):
        import base64
        data=[('image/png',b'\x89PNG\r\n\x1a\nactual-source'),('image/jpeg',b'\xff\xd8\xffactual-source'),('image/webp',b'RIFFxxxxWEBPactual-source')]
        messages=[{'role':'user','content':[{'type':'image_url','image_url':{'url':'data:'+mime+';base64,'+base64.b64encode(raw).decode()}} for mime,raw in data]}]
        self.request(phase='aux_ocr',messages=messages)
        def control():
            self.until(lambda:(self.root/'model-000001.response.json').exists());self.terminal()
        thread,errors=self.writer(control);self.serve();thread.join();self.assertEqual(errors,[])
        response=json.loads((self.root/'model-000001.response.json').read_text())
        self.assertEqual(json.loads(response['payload']['content']),[hashlib.sha256(raw).hexdigest() for _,raw in data])
        trace=json.loads((self.root/'model-000001.request-trace/execution.json').read_text());self.assertEqual([x['sha256'] for x in trace['input_images']],[hashlib.sha256(raw).hexdigest() for _,raw in data])

    def test_actual_pdf_gif_auxiliary_refused_without_child(self):
        import base64
        for mime,raw in [('application/pdf',b'%PDF-1.7'),('image/gif',b'GIF89a')]:
            with self.subTest(mime=mime):
                # Independent fresh scope, unchanged admission and oracle.
                root=self.root/mime.replace('/','_');root.mkdir()
                old=self.root;self.root=root
                try:
                    self.request(phase='aux_ui',messages=[{'role':'user','content':[{'type':'image_url','image_url':{'url':'data:'+mime+';base64,'+base64.b64encode(raw).decode()}}]}])
                    self.assertEqual(self.serve()['failure'],'unsupported_model_image_encoding')
                    ack=json.loads((root/'model-000001.retired.json').read_text());self.assertEqual(ack['retirement_state'],'no_child_started');self.assertFalse(ack['direct_child_reaped'])
                finally:self.root=old

    def test_actual_malformed_cancel_failclosed_and_reaped(self):
        self.request(hold=True)
        def control():
            trace=self.root/'model-000001.request-trace/execution.json'
            self.until(lambda:trace.exists() and json.loads(trace.read_text()).get('child_started') is True)
            (self.root/'model-000001.cancel.json').write_bytes(b'{broken')
        thread,errors=self.writer(control);result=self.serve();thread.join();self.assertEqual(errors,[])
        self.assertEqual(result['failure'],'owned_cancel_invalid_json');ack=json.loads((self.root/'model-000001.retired.json').read_text());self.assertTrue(ack['direct_child_reaped']);self.assertFalse(Path('/proc/'+str(ack['owned_pid'])).exists())

    def test_stale_foreign_changed_ack_refused_without_model(self):
        self.request()
        def control():
            self.until(lambda:(self.root/'model-000001.response.json').exists());self.terminal()
        thread,errors=self.writer(control);self.serve();thread.join();self.assertEqual(errors,[])
        ack=self.root/'model-000001.retired.json';original=ack.read_bytes()
        for raw in [b'{broken',original.replace(b'"run"',b'"foreign"'),original+b' ']:
            ack.write_bytes(raw)
            with patch('bridge_driver.reason') as model:
                with self.assertRaisesRegex(ReasonerFailure,'owned_retirement_ack_changed'):self.serve()
                model.assert_not_called()
        ack.write_bytes(original)
        private_json(self.root/'model-000099.retired.json',{'version':1})
        with patch('bridge_driver.reason') as model:
            with self.assertRaisesRegex(ReasonerFailure,'owned_stale_retirement_ack'):self.serve()
            model.assert_not_called()

    def test_retirement_error_preserves_primary_failure_and_reservation(self):
        self.request(messages=None)
        with patch.object(OwnedRequest,'retirement',side_effect=ReasonerFailure('owned_retirement_evidence_missing')):
            self.assertEqual(self.serve()['failure'],'invalid_model_request')
        entry=json.loads((self.root/'reasoner-ledger.json').read_text())['calls'][0]
        self.assertEqual(entry['failure'],'invalid_model_request');self.assertEqual(entry['retirement_failure'],'owned_retirement_evidence_missing');self.assertEqual(entry['owned_state'],'retirement_failed')
        self.assertFalse((self.root/'model-000001.retired.json').exists())
        with patch('bridge_driver.reason') as model:
            with self.assertRaisesRegex(ReasonerFailure,'owned_interrupted_request_unreconciled'):self.serve()
            model.assert_not_called()


    def test_preexisting_cancel_has_truthful_no_child_ack(self):
        request=self.request()
        private_json(self.root/'model-000001.cancel.json',{'version':1,'run_id':'run','sequence':1,'operation':'model_cancel','request_sha256':hashlib.sha256(request.read_bytes()).hexdigest()})
        def control():
            self.until(lambda:(self.root/'model-000001.retired.json').exists());self.terminal()
        thread,errors=self.writer(control)
        with patch('codex_reasoner.subprocess.Popen') as process:
            self.serve();process.assert_not_called()
        thread.join();self.assertEqual(errors,[])
        ack=json.loads((self.root/'model-000001.retired.json').read_text());self.assertEqual(ack['retirement_state'],'no_child_started');self.assertFalse(ack['direct_child_reaped']);self.assertEqual(ack['failure'],'own_model_cancelled')

    def test_budget_refusal_records_no_child_and_keeps_prior_measured_usage(self):
        self.request()
        def control():
            self.until(lambda:(self.root/'model-000001.response.json').exists());self.request(2,'compression')
        thread,errors=self.writer(control)
        result=serve(self.root,seconds=60,calls=1,tokens=1000,per_call_seconds=30,request_bytes=1048576,owned_profile=self.profile)
        thread.join();self.assertEqual(errors,[]);self.assertEqual(result['failure'],'model_call_budget_exceeded')
        calls=json.loads((self.root/'reasoner-ledger.json').read_text())['calls'];self.assertEqual(len(calls),2);self.assertEqual(calls[0]['usage']['input_tokens'],11);self.assertEqual(calls[1]['retirement_ack']['retirement_state'],'no_child_started')


    def test_actual_unknown_cancelled_usage_blocks_new_admission_without_reset(self):
        import subprocess
        request=self.request(hold=True,unknown_usage=True)
        def control():
            trace=self.root/'model-000001.request-trace/execution.json'
            self.until(lambda:trace.exists() and json.loads(trace.read_text()).get('child_started') is True)
            time.sleep(.1)
            private_json(self.root/'model-000001.cancel.json',{'version':1,'run_id':'run','sequence':1,'operation':'model_cancel','request_sha256':hashlib.sha256(request.read_bytes()).hexdigest()})
            self.until(lambda:(self.root/'model-000001.retired.json').exists());self.request(2)
        thread,errors=self.writer(control)
        with patch('codex_reasoner.subprocess.Popen',wraps=subprocess.Popen) as process:
            result=self.serve();self.assertEqual(process.call_count,1)
        thread.join();self.assertEqual(errors,[]);self.assertEqual(result['failure'],'owned_usage_unknown_after_retirement')
        entries=json.loads((self.root/'reasoner-ledger.json').read_text())['calls']
        self.assertEqual([e['sequence'] for e in entries],[1,2]);self.assertEqual(entries[0]['usage_status'],'unknown_after_retirement');self.assertNotIn('usage',entries[0]);self.assertEqual(entries[1]['retirement_ack']['retirement_state'],'no_child_started')


    def test_actual_popen_constructor_refusal_preserves_no_child_failure(self):
        self.request()
        with patch('codex_reasoner.isolated_cli_command',return_value=([str(self.root/'nonexistent-owned-cli')],{'synthetic_constructor_refusal':True})):
            result=self.serve()
        self.assertEqual(result['failure'],'reasoner_process_start_failed')
        entry=json.loads((self.root/'reasoner-ledger.json').read_text())['calls'][0]
        self.assertEqual(entry['primary_error_type'],'FileNotFoundError');self.assertEqual(entry['retirement_ack']['retirement_state'],'no_child_started');self.assertIsNone(entry['retirement_ack']['owned_pid'])

if __name__=='__main__':unittest.main()
