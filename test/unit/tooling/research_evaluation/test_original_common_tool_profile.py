# SPDX-License-Identifier: MIT
from pathlib import Path
import sys
ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'tool/research_evaluation'))
import unittest
from original_common_tool_profile import PROFILE,NAMES,validate_profile,checked_context,project_definitions,ScopedDispatcher
class Tests(unittest.TestCase):
 def test_profile(self):
  self.assertIsNone(validate_profile({}))
  self.assertEqual(validate_profile({'tool_availability_profile':PROFILE}),PROFILE)
  for v in (None,'',False,[], 'common_seven_tool_v2'):
   with self.assertRaises(ValueError):validate_profile({'tool_availability_profile':v})
 def test_deprecated_key_refused_without_rejecting_other_qualification(self):
  for value in (None, False, '', PROFILE, 'common_seven_tools_v1', {}):
   with self.assertRaisesRegex(ValueError, 'deprecated_original_common_tool_profile_key'):
    validate_profile({'common_tool_profile': value})
   with self.assertRaises(ValueError):
    validate_profile({'common_tool_profile': value, 'tool_availability_profile': PROFILE})
  self.assertIsNone(validate_profile({'source_status':'qualified','scope':'finite','required_tool_contract':'native_nested_required_tools_v1'}))
 def test_projection(self):
  defs=[{'type':'function','function':{'name':n,'parameters':{'type':'object'}}} for n in sorted(NAMES|{'terminal','tool_search'})]
  schema={'name':'execute_code','parameters':{'type':'object'}}
  out=project_definitions(defs,code_schema=schema)
  self.assertEqual([r['function']['name'] for r in out],sorted(NAMES))
  for n in NAMES-{'execute_code'}:self.assertIs(next(r for r in out if r['function']['name']==n),next(r for r in defs if r['function']['name']==n))
  with self.assertRaises(ValueError):project_definitions(defs[1:],code_schema=schema)
  with self.assertRaises(ValueError):project_definitions(defs+defs[:1],code_schema=schema)
 def test_wrongdoors(self):
  effects=[];guard=ScopedDispatcher(lambda *a,**kw:effects.append((a,kw)))
  for n in ('terminal','process_manage','delegate_task','tool_search','tool_describe','tool_call','mcp__read_file','read','v2_read_file','READ_FILE',None):
   with self.assertRaises(ValueError):guard(n,{})
  self.assertEqual(effects,[]);guard('read_file',{'path':'/chat/a'},task_id='actual');self.assertEqual(effects[0][1]['enabled_tools'],sorted(NAMES))
 def test_rpc_scope(self):
  for names in ([],['terminal'],list(NAMES)+['terminal'],['read_file']):
   with self.assertRaises(ValueError):checked_context({'enabled_tools':names})
  self.assertEqual(checked_context({'enabled_tools':sorted(NAMES)})['enabled_tools'],sorted(NAMES))
 def test_native_metadata_forwarding(self):
  class Native:
   receipts=['actual']
   def __call__(self,*a,**kw):return kw
  g=ScopedDispatcher(Native());self.assertIs(g.receipts,g.original.receipts)
 def test_install_stock_definition_and_actual_dispatch_fences(self):
  import sys, types
  from unittest.mock import patch
  from original_common_tool_profile import install
  calls=[];definitions=[{'type':'function','function':{'name':n}} for n in sorted(NAMES|{'terminal','tool_search'})]
  model=types.SimpleNamespace(get_tool_definitions=lambda *a,**kw: (calls.append(kw) or definitions),handle_function_call=lambda *a,**kw:kw)
  native=types.ModuleType('tools.code_execution_tool');native.build_execute_code_schema=lambda allowed:{'name':'execute_code','allowed':sorted(allowed)}
  with patch.dict(sys.modules,{'tools.code_execution_tool':native}):install(model)
  projected=model.get_tool_definitions(enabled_toolsets=['web','file'])
  self.assertTrue(calls[0]['skip_tool_search_assembly'])
  self.assertEqual(next(t for t in projected if t['function']['name']=='execute_code')['function']['allowed'],sorted(NAMES-{'execute_code'}))
  with self.assertRaises(ValueError):model.handle_function_call('terminal',{})
  self.assertEqual(model.handle_function_call('execute_code',{})['enabled_tools'],sorted(NAMES))
if __name__=='__main__':unittest.main()
