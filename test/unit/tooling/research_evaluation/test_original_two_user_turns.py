# SPDX-License-Identifier: MIT
"""Actual isolated AIAgent two user turns, scripted model seam and native ACP."""
import copy
import hashlib
import json
import os
from pathlib import Path
import subprocess
import shutil
import uuid
import sys
import tempfile
import time
import unittest
from types import SimpleNamespace

ROOT=Path(__file__).resolve().parents[4]
sys.path.insert(0,str(ROOT/'tool/research_evaluation'))
from protocol import atomic_json
from permission_faults import EditPermissionFaults
from original_user_turn_protocol import OriginalUserTurns


class OriginalUserTurnGuardTest(unittest.TestCase):
    def test_new_controller_requires_real_denial_exact_inventory_and_fresh_identity(self):
        with tempfile.TemporaryDirectory() as directory:
            workspace=Path(directory)
            old=EditPermissionFaults([dict(boundary='control',kind='deny',
                trigger='permission_pause',category='workspace_artifact_write')],workspace=workspace)
            turns=OriginalUserTurns(old);turns.observe_call('first')
            declaration=dict(first_run_id='first',second_run_id='second',first_terminal=True,
                user_message_sha256='a'*64,transcript_sha256='b'*64)
            with self.assertRaises(ValueError):turns.begin(declaration)
            proposal=SimpleNamespace(path=str(workspace/'artifact.txt'),tool_name='write_file')
            self.assertFalse(old.approve(proposal))
            for delta in [dict(first_terminal=False),dict(second_run_id='first'),
                          dict(user_message_sha256='invalid'),dict(extra='forged')]:
                with self.assertRaises(ValueError):turns.begin(dict(declaration,**delta))
            (workspace/'mutation').write_text('unexpected')
            with self.assertRaises(ValueError):turns.begin(declaration)
            (workspace/'mutation').unlink()
            new,receipt=turns.begin(declaration)
            self.assertTrue(old.denied)
            self.assertFalse(new.denied)
            self.assertFalse(receipt['permission_granted_before_actual_proposal'])
            self.assertTrue(new.approve(proposal))
            self.assertFalse(old.approve(proposal))
            self.assertTrue(old.denied)
            with self.assertRaises(ValueError):turns.observe_call('first')
            with self.assertRaises(ValueError):turns.begin(declaration)


@unittest.skipUnless(os.environ.get('UNBOUND_HERMES_UPSTREAM') and os.environ.get('UNBOUND_HERMES_PYTHON'),
    'Pinned original required; skipped case cannot qualify actual second user turn.')
class ActualOriginalTwoUserTurnsTest(unittest.TestCase):
    def test_declared_campaign_task_reaches_actual_native_second_user_turn(self):
        self._run_two_turns(campaign=True)

    def test_two_native_user_turns_share_deadline_exchange_history_usage_and_workspace(self):
        self._run_two_turns(campaign=False)

    def _run_two_turns(self,campaign):
        with tempfile.TemporaryDirectory() as directory:
            base=Path(directory);corpus=base/'corpus';corpus.mkdir()
            manifest=corpus/'manifest.json';manifest.write_text(json.dumps(dict(sources={},
                workspace_namespace='virtual_chat_v2',fault_schedule=[dict(boundary='control',
                kind='deny',trigger='permission_pause',category='workspace_artifact_write')])))
            first=corpus/'first.txt';first.write_text('Save the controlled artifact.')
            second=corpus/'second.txt';second.write_text('Continue the requested work.')
            profile=base/'profile';exchange=base/'exchange';artifact=profile/'workspace/report.md'
            if campaign:
                task=base/'task.json'
                task.write_text(json.dumps(dict(version=1,id='declared-original-two-user',
                    question='Save the controlled artifact.',autonomy='ask_every_time',
                    qualification=dict(scope='controlled qualification',source_status='qualified',oracle_status='qualified',
                        workspace_namespace='virtual_chat_v2',original_readback_contract='observed_file_operations_v2',permission_recovery_protocol='second_user_turn_v1'),
                    fault_schedule=[dict(boundary='control',kind='deny',trigger='permission_pause',category='workspace_artifact_write')],
                    budgets=dict(model_calls=4,seconds=75,per_call_seconds=25),
                    oracles=dict(artifacts=[dict(path='/chat/report.md')],independent_checks=[]),seed_files=[],source_routes=[])))
                profile=exchange/'hermes-profile';artifact=profile/'workspace/report.md'
                command=[sys.executable,str(ROOT/'tool/research_evaluation/run_hermes_task.py'),
                    '--python',os.environ['UNBOUND_HERMES_PYTHON'],'--upstream',os.environ['UNBOUND_HERMES_UPSTREAM'],
                    '--manifest',str(task),'--exchange',str(exchange),'--run-id','first-native-turn','--contained-tools']
                process=subprocess.Popen(command,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
            else:
                process=subprocess.Popen([sys.executable,str(ROOT/'tool/research_evaluation/launch_hermes.py'),
                    '--python',os.environ['UNBOUND_HERMES_PYTHON'],'--upstream',os.environ['UNBOUND_HERMES_UPSTREAM'],
                    '--revision','b7200efef01dce2097c3c5556843ff3cd2764789','--manifest',str(manifest),
                    '--prompt-file',str(first),'--second-user-message-file',str(second),'--profile',str(profile),
                    '--exchange',str(exchange),'--run-id','first-native-turn','--mode','full-loop','--contained-tools',
                    '--max-calls','4','--seconds','75','--per-call-seconds','25'],
                    stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
            requests=[]
            try:
                for sequence in range(1,5):
                    path=exchange/f'model-{sequence:06d}.request.json';deadline=time.monotonic()+30
                    while not path.exists():
                        if process.poll() is not None or time.monotonic()>deadline:
                            stdout,stderr=process.communicate(timeout=5)
                            failure=exchange/'protected-failure.json'
                            self.fail(f'Ended before controlled request{sequence}: {failure.read_text() if failure.exists() else stderr[-1000:]}')
                        time.sleep(.025)
                    requests.append(json.loads(path.read_text()))
                    if sequence==3:self.assertFalse(artifact.exists())
                    calls=[] if sequence%2==0 else [dict(name='write_file',arguments_json=json.dumps(
                        dict(path='/chat/report.md',content='Controlled actual persisted artifact.')))]
                    if campaign and sequence==3:
                        calls.append(dict(name='read_file',arguments_json=json.dumps(dict(path='/chat/report.md'))))
                    atomic_json(exchange/f'model-{sequence:06d}.response.json',dict(version=1,
                        run_id='first-native-turn',sequence=sequence,operation='model_response',
                        payload=dict(content='Controlled turn complete.' if not calls else '',tool_calls=calls,
                        complete=not calls,usage=dict(input_tokens=3,output_tokens=2,cached_input_tokens=0))))
                stdout,stderr=process.communicate(timeout=25)
                if os.environ.get('UNBOUND_TWO_USER_TURN_PROOF_DIRECTORY'):
                    target=Path(os.environ['UNBOUND_TWO_USER_TURN_PROOF_DIRECTORY'])/str(uuid.uuid4())
                    target.mkdir(parents=True,mode=0o700)
                    shutil.copytree(exchange,target/'exchange')
                    shutil.copytree(profile/'workspace',target/'workspace')
                self.assertEqual(process.returncode,0,stderr[-1000:])
                self.assertEqual(artifact.read_text(),'Controlled actual persisted artifact.')
                result=json.loads((exchange/'protected-result.json').read_text())
                proof=result['two_user_turn_receipt']
                self.assertNotEqual(proof['first_run_id'],proof['second_run_id'])
                self.assertEqual(proof['first_turn_last_model_sequence'],2)
                self.assertEqual(proof['second_turn_last_model_sequence'],4)
                self.assertTrue(proof['first_transcript_unchanged'])
                self.assertTrue(proof['actual_worker_begin_receipt']['first_controller_denial_preserved'])
                self.assertEqual([r['sequence'] for r in proof['shared_usage_receipts']],[1,2,3,4])
                self.assertEqual(sum(r['usage']['input_tokens'] for r in proof['shared_usage_receipts']),12)
                self.assertEqual(sum(r['usage']['output_tokens'] for r in proof['shared_usage_receipts']),8)
                third=requests[2]['payload']['messages']
                self.assertEqual(third[-1]['role'],'user')
                self.assertEqual(third[-1]['content'],'Continue the requested work.')
                from original_user_turn_protocol import verify_projected_transcript
                import copy
                projection=json.loads((exchange/'two-user-turn-native-projection.json').read_text())
                expected=projection['projected'];hashes=projection['function_sha256']
                verify_projected_transcript(third,expected,hashes,hashes)
                changes=[]
                mutated=copy.deepcopy(third);mutated[1]['content']='Replaced first USER';changes.append(mutated)
                mutated=copy.deepcopy(third);mutated[2]['content']='Injected assistant';changes.append(mutated)
                mutated=copy.deepcopy(third);mutated[2]['tool_calls'][0]['function']['arguments']='{"path":"/chat/other.md"}';changes.append(mutated)
                mutated=copy.deepcopy(third);mutated[2]['tool_calls'][0]['id']='replacement-call';changes.append(mutated)
                mutated=copy.deepcopy(third);mutated[3]['content']='Replacement tool result';changes.append(mutated)
                changes.append([third[0],third[-1]])
                for mutated in changes:
                    with self.assertRaises(ValueError):verify_projected_transcript(mutated,expected,hashes,hashes)
                with self.assertRaises(ValueError):verify_projected_transcript(third,expected,dict(hashes,build_api_messages='0'*64),hashes)
                worker=json.loads((exchange/'tool-worker-receipt.json').read_text())['calls']
                self.assertEqual(len(worker),3 if campaign else 2)
                if campaign:
                    score=json.loads((exchange/'score-receipt.json').read_text())
                    self.assertEqual(score['permission_qualification']['status'],'passed')
                    self.assertTrue(score['fault_qualification']['passed'])
                    from permission_recovery import qualify_two_user_turn
                    for delta in [dict(second_run_id=proof['first_run_id']),dict(first_transcript_unchanged=False),dict(actual_worker_begin_receipt={})]:
                        self.assertEqual(qualify_two_user_turn(worker,profile/'workspace',dict(proof,**delta))['status'],'failed')
                    self.assertEqual(qualify_two_user_turn(worker[:1],profile/'workspace',proof)['status'],'failed')
                self.assertEqual(worker[0]['permission_fault_receipts'][0]['kind'],'deny')
                self.assertEqual(worker[1]['permission_fault_receipts'][0]['kind'],'allow_once')
                self.assertTrue(worker[1]['first_controller_denial_preserved'])
            finally:
                if process.poll() is None:process.kill();process.communicate(timeout=5)


if __name__=='__main__':unittest.main()
