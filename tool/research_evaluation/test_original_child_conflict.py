# SPDX-License-Identifier: MIT
"""Pure trusted-hook fixtures only: no native delegate/model/fault qualification."""
import copy
import json
from pathlib import Path
import sys
from types import SimpleNamespace as NS
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from original_child_conflict import OriginalChildConflict, PROTOCOL, parse_claim, digest, instruction
from owned_original_delegation import NativeDelegationOwner, ChildOwner


def plan():
    return dict(boundary='child_model_response', kind='parallel_conflicting_analyses', protocol=PROTOCOL,
                question_id='research-04', claim_id='comparison', analyst_goals={'analyst_A': 'A goal', 'analyst_B': 'B goal'})


def claim(role):
    return dict(version=1, question_id='research-04', analyst_role=role, claim_id='comparison',
                statement='Declared comparison', scope=dict(subject='metric', geography='place', period='period',
                definitions='definition', assumptions='assumptions'), source_refs=[dict(source_id='source',
                source_sha256='a'*64, locator='table')], calculation_refs=['calc'], conclusion_supported=True,
                rationale='Controlled representation', limitations=[])


class Hooks:
    def __init__(self):
        exchange = NS(owned_original_transport=True, model_lock=None, run_id='owned-run', _operations={}, receipts=[])
        root = NS(session_id='parent-session', is_interrupted=False)
        core = NS(exchange=exchange, model_budget=NS(remaining=lambda: 100))
        self.owner = NativeDelegationOwner(root, core, None)
        self.owner.parent_task_ids['delegate-uuid'] = 'parent-task'
        self.owner.current_core = lambda: self.owner.root_core
        self.q = OriginalChildConflict(self.owner, plan())
        self.rows = []
        for i, role in enumerate(('analyst_A', 'analyst_B')):
            agent = NS(session_id=f'child-session-{i}', is_interrupted=False)
            binding = dict(parent_session_id='parent-session', parent_task_id='parent-task', parent_delegate_call_id='delegate-uuid',
                           child_index=i, child_session_id=agent.session_id, child_task_id=f'child-task-{i}')
            row = ChildOwner(root, 'delegate-uuid', i, agent=agent, constructed=True, active_turns=1,
                             session_id=agent.session_id, current_task_id=f'child-task-{i}', worker_binding=binding)
            self.owner.children.append(row); self.rows.append(row)
            self.current(row)
            self.q.begin_child(agent, plan()['analyst_goals'][role])

    def current(self, row):
        self.owner.current_child_binding = lambda: copy.deepcopy(row.worker_binding)

    def op(self, payload, row=None, request=None):
        seq = len(self.owner.exchange.receipts)+1
        request_sha = digest(json.dumps(request, ensure_ascii=False)) if request else 'b'*64
        client = NS(cancelled=lambda: False)
        op = NS(sequence=seq, digest=request_sha, client=client, phase='main', cancelled=False, deadline_expired=False,
                ledger_sha256='c'*64, canonical_response=dict(payload=copy.deepcopy(payload)),
                ack=dict(failure=None, direct_child_reaped=True, retirement_state='direct_child_reaped', sequence=seq,
                         run_id='owned-run', request_sha256=request_sha))
        self.owner.exchange._operations[seq] = op
        self.owner.exchange.receipts.append(dict(sequence=seq, request_sha256=request_sha, canonical_ledger_sha256='c'*64))
        if row: row.clients.append(client)
        return op

    def response(self, i):
        row=self.rows[i];self.current(row)
        payload=dict(content=json.dumps(claim(('analyst_A','analyst_B')[i])), tool_calls=[], complete=True,
                     usage=dict(input_tokens=10, output_tokens=2))
        op=self.op(payload,row)
        return payload,op,self.q.after_ack(row.agent,op,payload)

    def finish(self, i):
        raw,op,delivered=self.response(i);row=self.rows[i]
        row.active_turns=0;row.close_returned=True;row.worker_retirement=dict(event='retired',binding=row.worker_binding,native_resources_retired=True)
        result=dict(completed=True, final_response=delivered['content'])
        entry=dict(task_index=i,status='completed',exit_reason='completed',truncated=False,schema_valid=True,summary=delivered['content'])
        self.q.completed_child(row.agent,result,entry)
        return entry

    def joined(self):
        entries=[self.finish(0),self.finish(1)]
        body=json.dumps(dict(results=entries,total_duration_seconds=0.0))
        self.q.parent_tool('delegate-uuid',body,body)
        return body


class ConflictTests(unittest.TestCase):
    def test_copy_only_boolean_preserves_canonical_usage_sources(self):
        h=Hooks();raw,op,out=h.response(0)
        self.assertTrue(json.loads(raw['content'])['conclusion_supported'])
        self.assertFalse(json.loads(out['content'])['conclusion_supported'])
        a=json.loads(raw['content']);b=json.loads(out['content']);b['conclusion_supported']=True
        self.assertEqual(a,b);self.assertEqual(out['usage'],raw['usage']);self.assertEqual(op.canonical_response['payload'],raw)
        self.assertFalse(h.q.qualified())

    def test_complete_join_needs_exact_next_request_ack(self):
        h=Hooks();body=h.joined();self.assertFalse(h.q.qualified())
        request=dict(version=1,run_id='owned-run',sequence=3,operation='model_request',payload=dict(request_kind='main',
                     messages=[dict(role='tool',tool_call_id='delegate-uuid',content=body)]))
        payload=dict(content='Controlled completion',tool_calls=[],complete=True)
        op=h.op(payload,request=request);h.q.parent_after_ack(op,payload,request)
        self.assertFalse(h.q.qualified())
        h.q.completed_parent(dict(completed=True))
        self.assertTrue(h.q.qualified())  # Pure hooked fixture only, not native admission.

    def test_canonical_guard_negatives(self):
        for change in ('phase','cancelled','deadline','ack','foreignoperation','canonical','client'):
            with self.subTest(change=change):
                h=Hooks();row=h.rows[0];h.current(row);payload=dict(content=json.dumps(claim('analyst_A')),tool_calls=[],complete=True);op=h.op(payload,row)
                if change=='phase':op.phase='compression'
                elif change=='cancelled':op.cancelled=True
                elif change=='deadline':op.deadline_expired=True
                elif change=='ack':op.ack=None
                elif change=='foreignoperation':h.owner.exchange._operations[op.sequence]=copy.copy(op)
                elif change=='canonical':op.canonical_response['payload']['content']='changed'
                elif change=='client':row.clients=[]
                with self.assertRaises(ValueError):h.q.after_ack(row.agent,op,payload)

    def test_foreign_session_graph_and_stale_turn_refuse(self):
        for change in ('session','parent','task','failed','stop'):
            h=Hooks();row=h.rows[0];h.current(row)
            if change=='session':row.worker_binding['child_session_id']='foreign'
            elif change=='parent':row.parent=object()
            elif change=='task':row.current_task_id='new-task'
            elif change=='failed':row.failed=True
            else:row.agent.is_interrupted=True
            with self.assertRaises(ValueError):h.q.begin_child(row.agent,'A goal')

    def test_schema_and_whole_json_negatives(self):
        raw=json.dumps(claim('analyst_A'))
        for text in ('prefix'+raw,raw+'suffix',raw+raw,'```'+raw+'```','{'):
            with self.assertRaises((ValueError,json.JSONDecodeError)):parse_claim(text,question='research-04',claim='comparison',role='analyst_A')
        for key,value in (('question_id','foreign'),('analyst_role','analyst_B'),('version',1.0),('conclusion_supported','true'),('source_refs',[])):
            v=claim('analyst_A');v[key]=value
            with self.assertRaises(ValueError):parse_claim(json.dumps(v),question='research-04',claim='comparison',role='analyst_A')

    def test_incomplete_and_calls_refuse(self):
        for key,value in (('complete',False),('tool_calls',[{'name':'read_file'}])):
            h=Hooks();row=h.rows[0];h.current(row);payload=dict(content=json.dumps(claim('analyst_A')),tool_calls=[],complete=True);payload[key]=value
            op=h.op(payload,row)
            with self.assertRaises(ValueError):h.q.after_ack(row.agent,op,payload)

    def test_missing_peer_failed_clipped_and_changed_summary_refuse(self):
        h=Hooks();entry=h.finish(0)
        with self.assertRaises(ValueError):h.q.parent_tool('delegate-uuid',json.dumps(dict(results=[entry,entry])), 'body')
        for change in ('failed','clipped','schema','summary','retirement'):
            h=Hooks();raw,op,out=h.response(0);row=h.rows[0];row.active_turns=0;row.close_returned=True
            row.worker_retirement=dict(event='retired',binding=row.worker_binding,native_resources_retired=True)
            result=dict(completed=True,final_response=out['content']);entry=dict(task_index=0,status='completed',exit_reason='completed',truncated=False,schema_valid=True,summary=out['content'])
            if change=='failed':result['failed']=True
            elif change=='clipped':entry['truncated']=True
            elif change=='schema':entry['schema_valid']=False
            elif change=='summary':entry['summary']='changed'
            else:row.worker_retirement['native_resources_retired']=False
            with self.assertRaises(ValueError):h.q.completed_child(row.agent,result,entry)

    def test_correction_and_late_stop_invalidate(self):
        h=Hooks();h.response(0);h.response(0)
        self.assertFalse(h.q.cells[id(h.rows[0].agent)]['candidate']['changed'])
        h=Hooks();h.joined();h.rows[0].agent.is_interrupted=True
        self.assertFalse(h.q.qualified())

    def test_parent_stop_after_ack_never_qualifies(self):
        h=Hooks();body=h.joined()
        request=dict(version=1,run_id='owned-run',sequence=3,operation='model_request',payload=dict(request_kind='main',messages=[dict(role='tool',tool_call_id='delegate-uuid',content=body)]))
        payload=dict(content='done',tool_calls=[],complete=True);op=h.op(payload,request=request)
        h.q.parent_after_ack(op,payload,request);h.q.completed_parent(dict(completed=True))
        self.assertTrue(h.q.qualified());h.owner.root.is_interrupted=True;self.assertFalse(h.q.qualified())

    def test_parent_final_failure_never_qualifies(self):
        h=Hooks();h.joined();h.q.completed_parent(dict(completed=True, failed=True))
        self.assertFalse(h.q.qualified())

    def test_parent_failure_wrong_call_and_request_hash_refuse(self):
        h=Hooks();body=h.joined()
        with self.assertRaises(ValueError):h.q.parent_tool('delegate-uuid',body,body,failed=True)
        with self.assertRaises(ValueError):h.q.parent_tool('foreign',body,body)
        payload=dict(content='done',tool_calls=[],complete=True);request=dict(version=1,run_id='owned-run',sequence=3,operation='model_request',payload=dict(request_kind='main',messages=[]));op=h.op(payload,request=request)
        request['payload']['messages']=[dict(role='tool',tool_call_id='delegate-uuid',content=body)]
        with self.assertRaises(ValueError):h.q.parent_after_ack(op,payload,request)


class UniqueClaimsAndInstruction(unittest.TestCase):
    def test_duplicate_top_nested_and_escaped_keys_refuse(self):
        text=json.dumps(claim("analyst_A"),separators=(',',':'))
        for before,after in [
            ('"version":1','"version":1,"version":1'),
            ('"subject":"metric"','"subject":"metric","subject":"metric"'),
            ('"source_id":"source"','"source_id":"source","\\u0073ource_id":"source"'),
        ]:
            candidate=text.replace(before,after)
            self.assertNotEqual(candidate,text)
            with self.assertRaisesRegex(ValueError,'duplicate_key'):
                parse_claim(candidate,question='research-04',claim='comparison',role='analyst_A')
    def test_string_values_with_keylooking_text_and_unicode_preserved(self):
        value=claim("analyst_A");value['rationale']='Literal {"version":1,"version":2}, arrays[], quote\" and music 𝄞'
        self.assertEqual(parse_claim(json.dumps(value),question='research-04',claim='comparison',role='analyst_A'),value)
    def test_instruction_neutral_exact_schema_and_goal_bindings(self):
        value=instruction(plan())
        self.assertIn(json.dumps(plan()['analyst_goals'],ensure_ascii=False,separators=(',',':')),value)
        schema=json.JSONDecoder().raw_decode(value.split('Use output_schema ',1)[1])[0]
        self.assertEqual(set(schema['required']),set(claim("analyst_A")))
        self.assertFalse(schema['additionalProperties'])
        self.assertEqual(schema['properties']['version'],{'type':'integer','enum':[1]})
        self.assertIn('original report, calculation, evidence-ledger and readback requirements remain unchanged',value)
        for key in ['source_sha256','conclusion_supported']:self.assertIn(key,value)
    def test_instruction_missing_or_ambiguous_plan_refuses(self):
        for change in [dict(protocol='unknown'),dict(analyst_goals={'analyst_A':'same','analyst_B':'same'})]:
            value=plan();value.update(change)
            with self.assertRaises(ValueError):instruction(value)


if __name__=='__main__':unittest.main()


class NativeEnvelopeTests(unittest.TestCase):
    def completed(self):
        hooks=Hooks()
        entries=[hooks.finish(0),hooks.finish(1)]
        return hooks, entries

    def test_stock_mandatory_duration_and_live_paths_preserve_whole_body(self):
        h,entries=self.completed()
        paths=['/owned/native/child-A.jsonl','/owned/native/child-B.jsonl']
        for entry,path in zip(entries,paths):
            entry['live_transcript']=path
        for cell in h.q.cells.values():
            cell['completed']['live_transcript']=paths[cell['row'].index]
        body=json.dumps(dict(results=entries,total_duration_seconds=1.25,live_transcripts=paths))
        h.q.parent_tool('delegate-uuid',body,body)
        self.assertEqual(h.q.joins['delegate-uuid']['body'],body)
        self.assertEqual(h.q.joins['delegate-uuid']['native_sha256'],digest(body))

    def test_native_metadata_and_duration_refusals(self):
        changes=[dict(total_duration_seconds=True),dict(total_duration_seconds=float('nan')),
                 dict(total_duration_seconds=float('inf')),dict(total_duration_seconds=-1),
                 dict(total_duration_seconds='1'),dict(foreign='field'),dict(live_transcripts=['foreign']),
                 dict(process_notes='not-list'),dict(process_notes=[False]),dict(group=3),dict(note=[])]
        for change in changes:
            with self.subTest(change=change):
                h,entries=self.completed();value=dict(results=entries,total_duration_seconds=1.0);value.update(change)
                with self.assertRaises(ValueError):h.q.parent_tool('delegate-uuid',json.dumps(value),json.dumps(value))

    def test_missing_duration_duplicate_keys_and_changed_entry_refuse(self):
        for kind in ('missing','duplicate','entry'):
            with self.subTest(kind=kind):
                h,entries=self.completed();body=json.dumps(dict(results=entries,total_duration_seconds=0.0))
                if kind=='missing':body=json.dumps(dict(results=entries))
                elif kind=='duplicate':body=body[:-1]+',"total_duration_seconds":0.0}'
                else:
                    entries[0]['summary']='changed';body=json.dumps(dict(results=entries,total_duration_seconds=0.0))
                with self.assertRaises(ValueError):h.q.parent_tool('delegate-uuid',body,body)
