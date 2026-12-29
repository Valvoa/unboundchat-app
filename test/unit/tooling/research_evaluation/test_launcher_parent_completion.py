# SPDX-License-Identifier: MIT
"""Actual launcher main callsite; all process/tool boundaries are fake."""
import importlib.util,json,signal,subprocess,sys,tempfile,types,unittest
from pathlib import Path
from unittest.mock import MagicMock,patch
ROOT=Path(__file__).resolve().parents[4]
REV='b7200efef01dce2097c3c5556843ff3cd2764789'
def module(name,**values):
 result=types.ModuleType(name);result.__dict__.update(values);return result
class Callsite(unittest.TestCase):
 def invoke(self,*,retirement_error=False,primary_error=False,owned=False,timeout_error=False,pid=45678):
  events=[];saved={};publications=[];self.killpg=MagicMock();fake_pid=pid
  class Process:
   pid=fake_pid
   def wait(self,timeout=None):
    events.append(('parent_wait',timeout))
    if timeout_error and len([e for e in events if e[0]=='parent_wait'])==1:raise subprocess.TimeoutExpired('launch',timeout)
    if primary_error and len([e for e in events if e[0]=='parent_wait'])==1:raise ValueError('actual_launch_wait_failure')
    return 0
   def poll(self):return 0
  class Worker:
   def __init__(self,*args,**kwargs):self.process=Process();self.receipts=[];self.sequence=0
  class Publication:
   def __init__(self,root,*args):self.root=root;self.retired=False;publications.append(self)
  class Broker:
   def __init__(self,worker,**kwargs):self.worker=worker;self.child=None;self.failure=None;self.filesystem_refusal_receipts=[];self.thread=types.SimpleNamespace(is_alive=lambda:False)
   def start(self):events.append(('broker_started',))
  def retire(process,identity,*,deadline):
   events.append(('native_retirement',deadline))
   if retirement_error:raise RuntimeError('native_parent_group_retirement_unproven')
   return dict(acquired=True,reaped=True,group_absent=True)
  def settle(worker,broker,publication,*,deadline,allow_publication_retirement=True,primary_failure=None):
   events.append(('settle',allow_publication_retirement,deadline))
   if allow_publication_retirement:publication.retired=True;events.append(('publication_retired',))
  def reasoner(*args,**kwargs):events.append(('reasoner_retirement',kwargs['cancel_only'] if 'cancel_only' in kwargs else False,kwargs['deadline']));return []
  mods={
   'protocol':module('protocol',atomic_json=lambda path,data:saved.__setitem__(Path(path).name,data)),
   'isolation':module('isolation',sandbox_command=lambda *a,**k:['bwrap','--chdir','profile','python'],write_isolated_config=lambda *a,**k:None,verify_sandbox_code=lambda c:events.append(('sandbox_code_verified',))),
   'owned_original_model_exchange':module('owned_original_model_exchange',TRANSPORT='owned-v6',validate_owned_declaration=lambda d:('main',) if owned else (),retire_launcher_requests=reasoner),
   'original_model_budget':module('original_model_budget',positive_seconds=lambda v,n:float(v)),
   'workspace_namespace':module('workspace_namespace',validate_namespace=lambda x:x),
   'original_vision_proof':module('original_vision_proof',supports_vision=lambda x:False,validate_seeded_images=lambda *a:None),
   'tool_worker_client':module('tool_worker_client',OriginalToolWorker=Worker),
   'tool_broker':module('tool_broker',ParentToolBroker=Broker),
   'owned_spill_publication':module('owned_spill_publication',OwnedSpillPublication=Publication),
   'filesystem_policy':module('filesystem_policy',EvaluationFilesystemPolicy=lambda *a,**k:None),
   'native_parent_owner':module('native_parent_owner',identity=lambda pid:dict(pid=pid),retire_native_parent=retire),
   'startup_tool_graph':module('startup_tool_graph',settle_tool_graph=settle),
  }
  with tempfile.TemporaryDirectory() as tmp,patch.dict(sys.modules,mods):
   root=Path(tmp);manifest=root/'manifest.json';manifest.write_text(json.dumps({'workspace_namespace':'virtual_chat_v2'}));exchange=root/'exchange';exchange.mkdir()
   spec=importlib.util.spec_from_file_location('launcher_under_test',ROOT/'tool/research_evaluation/launch_hermes.py');launcher=importlib.util.module_from_spec(spec);spec.loader.exec_module(launcher)
   argv=['launch','--python','python','--upstream',tmp,'--manifest',str(manifest),'--prompt-file',str(root/'prompt'),'--profile',str(root/'profile'),'--exchange',str(exchange),'--run-id','private-control','--mode','full-loop','--contained-tools']
   if owned:argv+=['--reasoner-transport','owned-v6','--reasoner-phases','main']
   error=None;result=None
   # The fake pid may be a foreign process group: no case may send a real signal.
   with patch.object(launcher.os,'killpg',self.killpg),patch.object(sys,'argv',argv),patch.object(launcher.subprocess,'Popen',return_value=Process()),patch.object(launcher.subprocess,'check_output',side_effect=lambda args,**k:REV if args[-1]=='HEAD' else ''),patch.object(launcher.subprocess,'call',return_value=0):
    try:result=launcher.main()
    except BaseException as caught:error=caught
  return events,saved,publications[0],result,error
 def test_completed_parent_proven_before_publication(self):
  events,saved,pub,result,error=self.invoke(owned=True);self.assertIsNone(error);self.assertEqual(result,0)
  self.assertFalse(any(e[0]=='reasoner_retirement' for e in events));self.assertIn('completed-native-parent-retirement.json',saved)
  names=[e[0] for e in events];self.assertIn('native_retirement',names);self.assertLess(names.index('native_retirement'),names.index('publication_retired'));self.assertTrue(pub.retired)
 def test_completed_but_unproven_retains_publication(self):
  events,saved,pub,result,error=self.invoke(retirement_error=True);self.assertIsInstance(error,RuntimeError);self.assertFalse(pub.retired);self.assertTrue(any(e[:2]==('settle',False) for e in events));self.assertFalse(saved['protected-retained-owner.json']['terminal_published']);self.assertNotIn('terminal.json',saved)
 def test_abnormal_owned_cancel_join_preserved(self):
  events,saved,pub,result,error=self.invoke(primary_error=True,owned=True);self.assertIsInstance(error,ValueError);self.assertTrue(pub.retired)
  names=[e[0] for e in events];self.assertLess(names.index('reasoner_retirement'),names.index('native_retirement'));self.assertLess(names.index('native_retirement'),names.index('publication_retired'))
  calls=[e for e in events if e[0]=='reasoner_retirement'];self.assertEqual([x[1] for x in calls],[True,False]);self.assertEqual(calls[0][2],calls[1][2])
 def test_primary_and_cleanup_failure_both_preserved(self):
  events,saved,pub,result,error=self.invoke(primary_error=True,retirement_error=True,owned=True);self.assertIsInstance(error,BaseExceptionGroup);self.assertFalse(pub.retired);self.assertTrue(any(isinstance(e,ValueError) for e in error.exceptions));self.assertTrue(any(isinstance(e,RuntimeError) for e in error.exceptions));self.assertEqual(saved['protected-retained-owner.json']['primary_failure_type'],'ValueError');self.assertNotIn('terminal.json',saved)
 def test_timeout_kill_signals_only_an_int_pid_above_one(self):
  for pid in (MagicMock(),0,1,-1,True):
   with self.subTest(pid=pid):
    events,saved,pub,result,error=self.invoke(timeout_error=True,pid=pid);self.killpg.assert_not_called();self.assertIsNone(error);self.assertEqual(result,1)
    self.assertEqual([e[0] for e in events].count('parent_wait'),2);self.assertEqual(saved['terminal.json']['payload']['failure'],'isolated_executor_wall_clock_budget_exceeded')
  events,saved,pub,result,error=self.invoke(timeout_error=True,pid=45678);self.assertIsNone(error);self.assertEqual(result,1)
  self.killpg.assert_called_once_with(45678,signal.SIGKILL);self.assertEqual(saved['terminal.json']['payload']['failure'],'isolated_executor_wall_clock_budget_exceeded')
if __name__=='__main__':unittest.main()
