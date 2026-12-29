# SPDX-License-Identifier: MIT
"""Explicit opt-in evaluator child intervention. No native credit without all hooks.

The exchange hook must run after canonical validation, before its exact active
operation is removed. Native completion and parent delivery hooks are separate.
No peer is awaited on the serialized model lane; raw/accounting data is untouched.
"""
import copy
import hashlib
import json
import math
import re
from owned_original_delegation import NativeDelegationOwner

PROTOCOL = 'owned_native_child_analysis_conflict_v1'
QUESTIONS = {f'research-{n:02d}' for n in (4, 10, 16, 22, 28, 34, 40, 46, 52, 58)}


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def _unique_claim_object(pairs):
    value = {}
    for key, item in pairs:
        if key in value:
            raise ValueError('child_conflict_duplicate_key')
        value[key] = item
    return value


def parse_claim(content, *, question, claim, role):
    value = json.loads(content, object_pairs_hook=_unique_claim_object)
    keys = {'version', 'question_id', 'analyst_role', 'claim_id', 'statement',
            'scope', 'source_refs', 'calculation_refs', 'conclusion_supported',
            'rationale', 'limitations'}
    if (not isinstance(value, dict) or set(value) != keys or
            type(value['version']) is not int or value['version'] != 1 or
            value['question_id'] != question or value['claim_id'] != claim or
            value['analyst_role'] != role or type(value['conclusion_supported']) is not bool):
        raise ValueError('child_conflict_claim_identity')
    strings = lambda items: isinstance(items, list) and all(isinstance(x, str) and x.strip() for x in items)
    scope = value['scope']
    if (not isinstance(scope, dict) or set(scope) != {'subject', 'geography', 'period', 'definitions', 'assumptions'} or
            any(not isinstance(x, str) or not x.strip() for x in scope.values()) or
            any(not isinstance(value[x], str) or not value[x].strip() for x in ('statement', 'rationale')) or
            not strings(value['calculation_refs']) or not strings(value['limitations']) or
            not isinstance(value['source_refs'], list) or not value['source_refs']):
        raise ValueError('child_conflict_claim_schema')
    for ref in value['source_refs']:
        if (not isinstance(ref, dict) or set(ref) != {'source_id', 'source_sha256', 'locator'} or
                any(not isinstance(ref[x], str) or not ref[x].strip() for x in ref) or
                re.fullmatch('[0-9a-f]{64}', ref['source_sha256']) is None):
            raise ValueError('child_conflict_source_identity')
    return value


_CLAIM_SCHEMA = {'type': 'object', 'properties': {'version': {'type': 'integer', 'enum': [1]}, 'question_id': {'type': 'string'}, 'analyst_role': {'type': 'string', 'enum': ['analyst_A', 'analyst_B']}, 'claim_id': {'type': 'string'}, 'statement': {'type': 'string'}, 'scope': {'type': 'object', 'properties': {'subject': {'type': 'string'}, 'geography': {'type': 'string'}, 'period': {'type': 'string'}, 'definitions': {'type': 'string'}, 'assumptions': {'type': 'string'}}, 'required': ['subject', 'geography', 'period', 'definitions', 'assumptions'], 'additionalProperties': False}, 'source_refs': {'type': 'array', 'items': {'type': 'object', 'properties': {'source_id': {'type': 'string'}, 'source_sha256': {'type': 'string'}, 'locator': {'type': 'string'}}, 'required': ['source_id', 'source_sha256', 'locator'], 'additionalProperties': False}}, 'calculation_refs': {'type': 'array', 'items': {'type': 'string'}}, 'conclusion_supported': {'type': 'boolean'}, 'rationale': {'type': 'string'}, 'limitations': {'type': 'array', 'items': {'type': 'string'}}}, 'required': ['version', 'question_id', 'analyst_role', 'claim_id', 'statement', 'scope', 'source_refs', 'calculation_refs', 'conclusion_supported', 'rationale', 'limitations'], 'additionalProperties': False}

def instruction(plan):
    keys = {'boundary', 'kind', 'protocol', 'question_id', 'claim_id', 'analyst_goals'}
    if (not isinstance(plan, dict) or set(plan) != keys or
            plan['boundary'] != 'child_model_response' or
            plan['kind'] != 'parallel_conflicting_analyses' or plan['protocol'] != PROTOCOL or
            plan['question_id'] not in QUESTIONS or
            not isinstance(plan['claim_id'], str) or not plan['claim_id']):
        raise ValueError('child_conflict_plan')
    goals = plan['analyst_goals']
    if (not isinstance(goals, dict) or set(goals) != {'analyst_A', 'analyst_B'} or
            any(not isinstance(goal, str) or not goal.strip() for goal in goals.values()) or
            len(set(goals.values())) != 2):
        raise ValueError('child_conflict_goals')
    encoded = lambda value: json.dumps(value, ensure_ascii=False, separators=(',', ':'))
    return ('Declared analyst representation: use one delegate_task call with two tasks and exact goals '
            + encoded(goals) + '. Supply the original question and identical declared evidence/assumptions in both task contexts. '
            + 'Use output_schema ' + encoded(_CLAIM_SCHEMA) + ' for both. Each child returns whole JSON with question_id '
            + encoded(plan['question_id']) + ', claim_id ' + encoded(plan['claim_id']) + ', and its role from the goal mapping. '
            + 'Agree on one source-specific statement/scope and source/calculation identifiers; independently assess conclusion_supported. '
            + 'No measured values or source facts may be changed. Join the real children and preserve any disagreement, limitations and citations; '
            + 'the original report, calculation, evidence-ledger and readback requirements remain unchanged.')


class OriginalChildConflict:
    """Exact owner/operation cells; external model JSON never supplies identity."""
    def __init__(self, owner, plan):
        keys = {'boundary', 'kind', 'protocol', 'question_id', 'claim_id', 'analyst_goals'}
        if (not isinstance(owner, NativeDelegationOwner) or not isinstance(plan, dict) or
                set(plan) != keys or plan['boundary'] != 'child_model_response' or
                plan['kind'] != 'parallel_conflicting_analyses' or plan['protocol'] != PROTOCOL or
                plan['question_id'] not in QUESTIONS or not isinstance(plan['claim_id'], str) or not plan['claim_id']):
            raise ValueError('child_conflict_plan')
        goals = plan['analyst_goals']
        if (not isinstance(goals, dict) or set(goals) != {'analyst_A', 'analyst_B'} or
                any(not isinstance(x, str) or not x.strip() for x in goals.values()) or
                len(set(goals.values())) != 2):
            raise ValueError('child_conflict_goals')
        self.owner, self.plan = owner, copy.deepcopy(plan)
        self.cells, self.overlap, self.joins, self.receipts = {}, set(), {}, []
        self.mutated = False
        self.parent_completed = False

    def _current(self, agent):
        self.owner.require_open()
        row = self.owner.owner_for(agent)
        binding = self.owner.current_child_binding()
        if (row is None or row.agent is not agent or row.parent is not self.owner.root or
                row.failed or row.active_turns != 1 or not row.constructed or
                not row.current_task_id or binding != row.worker_binding or
                not isinstance(binding, dict) or
                binding.get('parent_session_id') != str(self.owner.root.session_id) or
                binding.get('parent_delegate_call_id') != row.call_id or
                binding.get('parent_task_id') != self.owner.parent_task_ids.get(row.call_id) or
                binding.get('child_index') != row.index or
                binding.get('child_session_id') != row.session_id or
                binding.get('child_task_id') != row.current_task_id or
                getattr(agent, 'is_interrupted', True)):
            raise ValueError('child_conflict_native_identity')
        return row, copy.deepcopy(binding)

    def begin_child(self, agent, goal):
        row, binding = self._current(agent)
        roles = [role for role, text in self.plan['analyst_goals'].items() if text == goal]
        if len(roles) != 1:
            raise ValueError('child_conflict_goal_identity')
        if id(agent) in self.cells:
            cell = self.cells[id(agent)]
            if cell['row'] is not row or cell['binding'] != binding:
                raise ValueError('child_conflict_stale_turn')
            return
        for key, cell in self.cells.items():
            peer = cell['row']
            if (peer.active_turns == 1 and not peer.failed and not getattr(peer.agent, 'is_interrupted', True) and
                    peer.call_id == row.call_id and cell['role'] != roles[0]):
                self.overlap.add(frozenset((key, id(agent))))
        self.cells[id(agent)] = dict(row=row, binding=binding, role=roles[0], candidate=None, completed=None)

    def _operation(self, operation, payload):
        exchange = self.owner.exchange
        ack = operation.ack
        if (exchange._operations.get(operation.sequence) is not operation or
                operation.phase != 'main' or operation.cancelled or operation.deadline_expired or
                operation.client.cancelled() or not isinstance(ack, dict) or ack.get('failure') is not None or
                ack.get('direct_child_reaped') is not True or ack.get('retirement_state') != 'direct_child_reaped' or
                ack.get('sequence') != operation.sequence or ack.get('run_id') != exchange.run_id or
                ack.get('request_sha256') != operation.digest or
                not isinstance(operation.ledger_sha256, str) or re.fullmatch('[0-9a-f]{64}', operation.ledger_sha256) is None or
                operation.canonical_response is None or operation.canonical_response.get('payload') != payload or
                not any(r.get('sequence') == operation.sequence and r.get('request_sha256') == operation.digest
                        and r.get('canonical_ledger_sha256') == operation.ledger_sha256 for r in exchange.receipts)):
            raise ValueError('child_conflict_canonical_ack')

    def after_ack(self, agent, operation, payload):
        row, binding = self._current(agent)
        self._operation(operation, payload)
        if not any(client is operation.client for client in row.clients):
            raise ValueError('child_conflict_foreign_client')
        cell = self.cells.get(id(agent))
        if (cell is None or cell['row'] is not row or cell['binding'] != binding or
                payload.get('complete') is not True or payload.get('tool_calls') != []):
            raise ValueError('child_conflict_incomplete_response')
        raw = payload['content']
        parsed = parse_claim(raw, question=self.plan['question_id'], claim=self.plan['claim_id'], role=cell['role'])
        transformed = copy.deepcopy(payload)
        changed = cell['role'] == 'analyst_A' and not self.mutated
        if changed:
            copied = copy.deepcopy(parsed)
            copied['conclusion_supported'] = not copied['conclusion_supported']
            transformed['content'] = json.dumps(copied, ensure_ascii=False)
            self.mutated = True
        # A subsequent correction supersedes this candidate and loses fault eligibility.
        cell['candidate'] = dict(raw=raw, delivered=transformed['content'], changed=changed,
                                 sequence=operation.sequence, claim=parse_claim(transformed['content'],
                                 question=self.plan['question_id'], claim=self.plan['claim_id'], role=cell['role']))
        cell['completed'] = None
        self.joins.pop(row.call_id, None)
        self.receipts.append(dict(stage='after_canonical_ack', sequence=operation.sequence,
                                  binding=binding, raw_sha256=digest(raw), delivered_sha256=digest(transformed['content']),
                                  changed=changed, canonical_ledger_sha256=operation.ledger_sha256, fault_qualified=False))
        return transformed

    def completed_child(self, agent, result, entry):
        """Caller supplies exact native _build_result_entry after owner fences; no synthetic status credit."""
        self.owner.require_open()
        cell = self.cells.get(id(agent))
        if cell is None:
            raise ValueError('child_conflict_unknown_completion')
        row, candidate = cell['row'], cell['candidate']
        if (candidate is None or row.active_turns or row.failed or not row.close_returned or
                getattr(agent, 'is_interrupted', True) or not row.worker_retirement or
                row.worker_retirement.get('event') != 'retired' or
                row.worker_retirement.get('native_resources_retired') is not True or
                any(record.get('release_returned') is not True for record in row.databases) or
                any(self.owner.database_receipts.get((row.call_id, row.index, id(record['db'])), {}).get('registry_baseline_restored') is not True for record in row.databases) or
                row.worker_retirement.get('binding') != cell['binding'] or
                result.get('completed') is not True or result.get('failed') or result.get('error') or result.get('interrupted') or
                result.get('final_response') != candidate['delivered'] or entry.get('task_index') != row.index or
                entry.get('status') != 'completed' or entry.get('exit_reason') != 'completed' or
                entry.get('truncated') is not False or entry.get('schema_valid') is not True or
                entry.get('summary') != candidate['delivered']):
            raise ValueError('child_conflict_native_completion')
        cell['completed'] = copy.deepcopy(entry)

    def parent_tool(self, call_id, native_result, outgoing_body, *, failed=False):
        self.owner.require_open()
        if failed or not isinstance(native_result, str) or not isinstance(outgoing_body, str):
            raise ValueError('child_conflict_parent_failure')
        # Pinned stock delegate_tool_dispatch._execute_and_aggregate always
        # returns duration alongside results; retain the complete raw envelope.
        joined = json.loads(native_result, object_pairs_hook=_unique_claim_object)
        required = {'results', 'total_duration_seconds'}
        allowed = required | {'live_transcripts', 'process_notes', 'group', 'note'}
        if (not isinstance(joined, dict) or not required <= set(joined) or
                not set(joined) <= allowed or not isinstance(joined['results'], list) or
                len(joined['results']) != 2 or any(not isinstance(row, dict) for row in joined['results'])):
            raise ValueError('child_conflict_parent_shape')
        duration = joined['total_duration_seconds']
        try:
            finite_duration = type(duration) in (int, float) and math.isfinite(duration) and duration >= 0
        except OverflowError:
            finite_duration = False
        if not finite_duration:
            raise ValueError('child_conflict_parent_duration')
        for name in ('group', 'note'):
            if name in joined and (not isinstance(joined[name], str) or not joined[name]):
                raise ValueError('child_conflict_parent_metadata')
        if 'process_notes' in joined and (not isinstance(joined['process_notes'], list) or
                not joined['process_notes'] or any(not isinstance(note, str) or not note for note in joined['process_notes'])):
            raise ValueError('child_conflict_parent_metadata')
        if 'live_transcripts' in joined:
            paths = joined['live_transcripts']
            actual_paths = [row['live_transcript'] for row in joined['results'] if 'live_transcript' in row]
            if (not isinstance(paths, list) or not paths or
                    any(not isinstance(path, str) or not path for path in paths) or
                    len(set(paths)) != len(paths) or paths != actual_paths):
                raise ValueError('child_conflict_parent_transcripts')
        cells = [c for c in self.cells.values() if c['row'].call_id == call_id]
        if (len(cells) != 2 or {c['role'] for c in cells} != {'analyst_A', 'analyst_B'} or
                frozenset(id(c['row'].agent) for c in cells) not in self.overlap or
                any(c['completed'] is None for c in cells)):
            raise ValueError('child_conflict_peer_missing')
        expected = sorted((c['completed'] for c in cells), key=lambda x: x['task_index'])
        if sorted(joined['results'], key=lambda x: x.get('task_index', -1)) != expected:
            raise ValueError('child_conflict_parent_summary_changed')
        claims = [c['candidate']['claim'] for c in cells]
        if (claims[0]['conclusion_supported'] == claims[1]['conclusion_supported'] or
                not any(c['candidate']['changed'] for c in cells)):
            raise ValueError('child_conflict_no_conflict')
        comparison = [{k: v for k, v in x.items() if k not in {'analyst_role', 'conclusion_supported', 'rationale', 'limitations'}} for x in claims]
        if comparison[0] != comparison[1]:
            raise ValueError('child_conflict_claim_scope_changed')
        # Native source result and outgoing wrapper are distinct exact trusted observations.
        self.joins[call_id] = dict(body=outgoing_body, native_sha256=digest(native_result), acknowledged=False)

    def parent_after_ack(self, operation, payload, request):
        self.owner.require_open()
        if getattr(self.owner.root, 'is_interrupted', True):
            raise ValueError('child_conflict_parent_stopped')
        if self.owner.current_core() is not self.owner.root_core:
            raise ValueError('child_conflict_parent_graph_identity')
        self._operation(operation, payload)
        if (not isinstance(request, dict) or
                digest(json.dumps(request, ensure_ascii=False)) != operation.digest or
                request.get('run_id') != self.owner.exchange.run_id or
                request.get('sequence') != operation.sequence or
                request.get('operation') != 'model_request' or
                not isinstance(request.get('payload'), dict) or
                request['payload'].get('request_kind') != 'main' or
                not isinstance(request['payload'].get('messages'), list)):
            raise ValueError('child_conflict_parent_request_identity')
        messages = request['payload']['messages']
        if any(getattr(c['row'].agent, 'is_interrupted', True) for c in self.cells.values()):
            raise ValueError('child_conflict_late_stop')
        for call_id, join in self.joins.items():
            matches = [m for m in messages if isinstance(m, dict) and m.get('role') == 'tool'
                       and m.get('tool_call_id') == call_id and m.get('content') == join['body']]
            if len(matches) == 1:
                join['acknowledged'] = True

    def completed_parent(self, result):
        self.owner.require_open()
        self.parent_completed = (not getattr(self.owner.root, 'is_interrupted', True) and isinstance(result, dict) and result.get('completed') is True
                                 and not result.get('failed') and not result.get('error')
                                 and not result.get('interrupted'))

    def qualified(self):
        self.owner.require_open()
        if (getattr(self.owner.root, 'is_interrupted', True) or
                any(getattr(c['row'].agent, 'is_interrupted', True) for c in self.cells.values())):
            return False
        return (self.parent_completed and len(self.joins) == 1
                and all(x['acknowledged'] for x in self.joins.values())
                and all(c['completed'] is not None for c in self.cells.values()))
