# SPDX-License-Identifier: MIT
"""Trusted two-user-turn controller; original ACP decisions remain native."""
import hashlib
import json
import re

from permission_faults import EditPermissionFaults, inventory

SHA = re.compile(r'[0-9a-f]{64}')


def digest(value):
    return hashlib.sha256(json.dumps(value,ensure_ascii=False,separators=(',',':')).encode()).hexdigest()


def verify_projected_transcript(actual_messages, projected, function_hashes, expected_function_hashes):
    if function_hashes != expected_function_hashes:
        raise ValueError('Native projection source identity changed')
    if not isinstance(actual_messages,list) or not actual_messages or actual_messages[0].get('role')!='system' or actual_messages[1:] != projected:
        raise ValueError('Actual second model request did not preserve native projected transcript and USER turn')


class OriginalUserTurns:
    def __init__(self, permissions):
        self.controllers = [permissions]
        self.current_run = None
        self.observed_runs = set()
        self.receipts = []

    def observe_call(self, run_id):
        # Absent explicit second-turn admission, preserve the legacy dispatcher.
        if len(self.controllers) == 1:
            if isinstance(run_id,str) and run_id and len(run_id)<=256:
                self.observed_runs.add(run_id)
                self.current_run = self.current_run or run_id
            return
        if run_id != self.current_run:
            raise ValueError('Unannounced original user turn')

    def begin(self, declaration):
        expected={'first_run_id','second_run_id','first_terminal','user_message_sha256','transcript_sha256'}
        if not isinstance(declaration,dict) or set(declaration)!=expected or declaration['first_terminal'] is not True:
            raise ValueError('Invalid explicit second user turn declaration')
        first,second=declaration['first_run_id'],declaration['second_run_id']
        if len(self.controllers)!=1 or first != self.current_run or self.observed_runs != {first} or not isinstance(second,str) or not second or len(second)>256 or second==first:
            raise ValueError('Second user turn requires distinct actual run identity')
        for key in ['user_message_sha256','transcript_sha256']:
            if not isinstance(declaration[key],str) or not SHA.fullmatch(declaration[key]):
                raise ValueError('Missing exact user or transcript identity')
        old=self.controllers[0]
        denials=[r for r in old.receipts if r.get('kind')=='deny' and r.get('permission_update_applied') is True]
        if old.denied is not True or not denials or old.workspace is None:
            raise ValueError('Actual first-run permission denial required')
        before=denials[-1].get('before_workspace_inventory')
        current=inventory(old.workspace)
        if not before or before.get('complete') is not True or current.get('complete') is not True or before!=current:
            raise ValueError('Denied turn changed actual workspace')
        new=EditPermissionFaults([dict(boundary='control',kind='allow_once',
            trigger='permission_pause',category='workspace_artifact_write')],workspace=old.workspace)
        self.controllers.append(new)
        self.current_run=second
        receipt=dict(event='explicit_second_user_turn',**declaration,
            workspace_before_start=current,first_controller_denial_preserved=old.denied,
            permission_granted_before_actual_proposal=False)
        self.receipts.append(receipt)
        return new,receipt


def continue_native_user_turn(agent, first_result, dispatcher, first_run_id,
                              second_user_message, *, exchange, budget):
    import copy
    import uuid
    if not isinstance(first_result,dict) or not isinstance(first_result.get('messages'),list) or not first_result['messages']:
        raise ValueError('Actual completed original transcript required')
    if not isinstance(second_user_message,str) or not second_user_message.strip() or len(second_user_message.encode())>65536:
        raise ValueError('Bounded explicit second user message required')
    if budget.remaining()<=0:
        raise TimeoutError('Original shared deadline before second user turn')
    history=copy.deepcopy(first_result['messages'])
    first_digest=digest(history)
    from protocol import atomic_json
    atomic_json(exchange.directory / 'first-user-turn-result.json', first_result)
    second_run_id=str(uuid.uuid4())
    start_sequence=exchange.sequence
    declaration=dict(first_run_id=first_run_id,second_run_id=second_run_id,
        first_terminal=True,user_message_sha256=hashlib.sha256(second_user_message.encode()).hexdigest(),
        transcript_sha256=first_digest)
    if any(json.loads(path.read_text()).get('payload',{}).get('request_kind')=='compression'
           for path in exchange.directory.glob('model-*.request.json')):
        raise ValueError('Second USER compression transcript variant unqualified')
    worker_receipt=dispatcher.begin_user_turn(declaration)
    result=agent.run_conversation(second_user_message,conversation_history=history,task_id=second_run_id)
    if digest(first_result['messages'])!=first_digest:
        raise ValueError('First original transcript changed during second turn')
    request_path=exchange.directory / f'model-{start_sequence+1:06d}.request.json'
    actual_second_request=json.loads(request_path.read_text())
    actual_messages=actual_second_request['payload']['messages']
    atomic_json(exchange.directory / 'two-user-turn-prefix-comparison.json',
        dict(first=first_result['messages'],second_prefix=actual_messages[:-1]))
    from agent.transports.chat_completions import ChatCompletionsTransport
    from agent.turn_context import build_api_messages
    from agent.agent_runtime_helpers import sanitize_api_messages
    from agent.conversation_loop import _canonicalize_api_tool_calls
    import inspect
    expected_history=copy.deepcopy(first_result['messages'])+[dict(role='user',content=second_user_message)]
    projected,_=build_api_messages(agent,expected_history,current_turn_user_idx=len(expected_history)-1,
        ext_prefetch_cache=None,plugin_user_context=None,moa_config=None,active_system_prompt=None)
    projected=agent._sanitize_api_messages(projected)
    _canonicalize_api_tool_calls(projected)
    projected=ChatCompletionsTransport().convert_messages(projected,
        model=agent.model,base_url=getattr(agent,'base_url',None))
    functions=[build_api_messages,sanitize_api_messages,_canonicalize_api_tool_calls,
        ChatCompletionsTransport.convert_messages]
    function_hashes={f.__name__:hashlib.sha256(inspect.getsource(f).encode()).hexdigest() for f in functions}
    atomic_json(exchange.directory / 'two-user-turn-native-projection.json',
        dict(projected=projected,function_sha256=function_hashes,
             rebuilt_system_message=actual_messages[0]))
    verify_projected_transcript(actual_messages,projected,function_hashes,function_hashes)
    if any(json.loads(path.read_text()).get('payload',{}).get('request_kind')=='compression'
           for path in exchange.directory.glob('model-*.request.json')):
        raise ValueError('Second USER compression transcript variant unqualified')
    receipt=dict(protocol='explicit_second_user_turn_shared_budget_v1',
        first_run_id=first_run_id,second_run_id=second_run_id,
        first_terminal_transcript_sha256=first_digest,
        actual_worker_begin_receipt=worker_receipt,
        shared_absolute_deadline=budget.deadline,
        first_turn_last_model_sequence=start_sequence,
        second_turn_last_model_sequence=exchange.sequence,
        shared_usage_receipts=list(exchange.receipts),
        same_agent=True,same_client_exchange=True,first_transcript_unchanged=True,
        actual_second_request_transcript_prefix_verified=True,
        native_projection_function_sha256=function_hashes,
        transcript_wire_contract='pinned_native_build_sanitize_canonicalize_transport_projection')
    return result,receipt
