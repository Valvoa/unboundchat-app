# SPDX-License-Identifier: MIT
"""Original Hermes implementation adapter; only provider/model boundaries replaced.

Launch through isolation.sandbox_command. Tool-only mode is explicitly labelled
conformance, never original-loop parity. Full-loop mode uses original AIAgent.
"""
import argparse
from contextlib import contextmanager
import hashlib
import importlib
import json
import copy
import os
from pathlib import Path
import subprocess
import time
import threading
from types import SimpleNamespace
from urllib.parse import urlsplit

from isolation import assert_network_namespace, install_socket_guard
from protocol import ModelExchange, atomic_json
from filesystem_policy import EvaluationFilesystemPolicy


class EvaluationSeamAbort(BaseException):
    """Budget/protocol failure must escape upstream's provider retry machinery."""


def frozen_provider(manifest, corpus, *, network=None):
    from agent.web_search_provider import WebSearchProvider
    from source_faults import SourceFaults, search_fault_from_schedule
    faults = SourceFaults(manifest['sources'], [item for item in
        manifest.get('fault_schedule', []) if item.get('boundary') == 'source'])
    search_fault = search_fault_from_schedule(manifest.get('fault_schedule', []), manifest.get('search_fault_protocol'), manifest.get('search_fault_scope'))
    accesses = []
    class Frozen(WebSearchProvider):
        name = 'evaluation_frozen'
        display_name = 'Frozen public corpus (not live search quality)'
        def is_available(self):
            return True
        def supports_extract(self):
            return True
        def search(self, query, limit=5):
            rows = manifest.get('search', {}).get(query)
            if rows is None:
                return dict(success=False, error='Query not present in frozen search corpus')
            logical_source = 'search:' + query
            if network and network.egress(self.network_public_call, logical_source):
                return dict(success=False, error='evaluation_global_network_offline')
            if network:
                network.recovered(self.network_public_call, logical_source)
            native = dict(success=True, data=dict(web=rows[:limit]))
            return search_fault.apply(query, native) if search_fault else native
        def extract(self, urls, **kwargs):
            rows = []
            for url in urls:
                source = manifest['sources'].get(url)
                if source is None:
                    rows.append(dict(url=url, title='', content='', error='URL absent from frozen corpus'))
                    continue
                if network and network.egress(self.network_public_call, url):
                    rows.append(dict(url=url, title='', content='', error='evaluation_global_network_offline'))
                    continue
                path = (corpus / source['path']).resolve()
                if not path.is_relative_to(corpus.resolve()):
                    raise ValueError('Fixture path escapes corpus')
                data = path.read_bytes()
                if hashlib.sha256(data).hexdigest() != source['sha256']:
                    raise ValueError('Frozen public source hash mismatch')
                data = faults.apply(url, data)
                accesses.append(dict(url=url, provider_data_sha256=hashlib.sha256(data).hexdigest(),
                    baseline_provider_bytes=hashlib.sha256(data).hexdigest() == source['sha256'],
                    decoded=False))
                content = data.decode(source.get('encoding', 'utf-8'))
                accesses[-1]['decoded'] = True
                if network and accesses[-1]['baseline_provider_bytes']:
                    network.recovered(self.network_public_call, url)
                rows.append(dict(url=url, title=source.get('title', ''), content=content,
                                 raw_content=content, metadata=dict(frozen_source_sha256=source['sha256'])))
            return rows
    provider = Frozen()
    provider.search_fault = search_fault
    provider.search_fault_receipts = search_fault.receipts if search_fault else []
    provider.fault_receipts = faults.receipts
    provider.source_access_receipts = accesses
    return provider


class SeamClient:
    """OpenAI wire-shaped client for original chat-completions transport only."""
    def __init__(self, exchange, filesystem_policy, *, model_budget=None):
        self.exchange = exchange
        self.base_url = 'https://evaluation.invalid/v1'
        self.chat = SimpleNamespace(completions=self)
        self.filesystem_policy = filesystem_policy
        self.agent = None
        self.failure = None
        self.main_model_image_receipts = []
        self.model_phase_receipts = []
        self._model_lock = threading.RLock()
        from original_model_budget import ModelBudget
        self.model_budget = model_budget or ModelBudget()
        self._model_deadline = self.model_budget.deadline
    def abort(self, reason):
        self.failure = reason
        if self.agent is not None:
            self.agent.interrupt(hard_cancel=True, tool_reason='evaluation_model_seam_failure')
        raise EvaluationSeamAbort(reason)
    def close(self):
        pass
    def with_options(self, **kwargs):
        return self
    def create(self, **kwargs):
        with self._model_lock:
            if time.monotonic() >= self._model_deadline:
                self.abort('Original shared model deadline exhausted')
            return self._create(**kwargs)

    def _create(self, **kwargs):
        from original_compression_seam import MODEL_PHASE, METADATA_PROBE
        if METADATA_PROBE.get():
            self.abort('Model request forbidden during original metadata feasibility probe')
        phase = MODEL_PHASE.get()
        if kwargs.get('model') != 'gpt-6.1-sol':
            self.abort('Original model identity mismatch')
        import model_tools
        dispatcher = model_tools.handle_function_call
        request_sequence = self.exchange.sequence + 1
        if hasattr(dispatcher, 'acknowledge_messages'):
            dispatcher.acknowledge_messages(kwargs.get('messages', []),
                model_request_sequence=request_sequence, request_kind=phase,
                pdf_request_published=False)
        from openai.types.chat import ChatCompletion
        from original_vision_proof import main_image_receipts
        self.main_model_image_receipts.extend(main_image_receipts(kwargs.get('messages', []),
            getattr(self.filesystem_policy, 'vision_enabled', False),
            getattr(self.filesystem_policy, 'seeded_images', []), self.exchange.sequence + 1,
            trusted_calls=dispatcher.trusted_model_image_calls() if hasattr(dispatcher, 'trusted_model_image_calls') else []))
        self.model_phase_receipts.append(dict(sequence=self.exchange.sequence + 1, phase=phase,
            native_wire_max_tokens=kwargs.get('max_tokens')))
        try:
            self.exchange.timeout = self.model_budget.call_timeout()
            payload = self.exchange.request(kwargs.get('messages', []), kwargs.get('tools', []),
                request_kind=phase, max_tokens=kwargs.get('max_tokens'))
            if hasattr(dispatcher, 'acknowledge_messages'):
                dispatcher.acknowledge_messages(kwargs.get('messages', []),
                    model_request_sequence=request_sequence, request_kind=phase,
                    pdf_request_published=True)
        except Exception as error:
            if getattr(self.exchange, 'owned_original_transport', False):
                from owned_original_model_exchange import OriginalOwnedCancellation
                if isinstance(error, OriginalOwnedCancellation):
                    # Keep native interrupt attribution and its real loop exit.
                    raise
            self.abort(type(error).__name__)
        calls = [dict(id=call.get('id') or f'evaluation-{self.exchange.sequence}-{index}',
                      type='function', function=dict(name=call['name'], arguments=call['arguments_json']))
                 for index, call in enumerate(payload.get('tool_calls', []))]
        usage = payload.get('usage') or {}
        if any(not isinstance(usage.get(key), int) or isinstance(usage.get(key), bool)
               or usage[key] < 0 for key in ('input_tokens', 'output_tokens')):
            self.abort('Measured token usage missing')
        wire_usage = dict(prompt_tokens=usage['input_tokens'],
                          completion_tokens=usage['output_tokens'],
                          total_tokens=usage['input_tokens'] + usage['output_tokens'])
        if 'cached_input_tokens' in usage:
            wire_usage['prompt_tokens_details'] = dict(cached_tokens=usage['cached_input_tokens'])
        if 'reasoning_output_tokens' in usage:
            wire_usage['completion_tokens_details'] = dict(reasoning_tokens=usage['reasoning_output_tokens'])
        if kwargs.get('stream'):
            from openai.types.chat import ChatCompletionChunk
            chunks = []
            base = dict(id=f'evaluation-{self.exchange.sequence}',
                        object='chat.completion.chunk', created=int(time.time()), model='gpt-6.1-sol')
            delta = dict(role='assistant', content=payload['content'],
                         tool_calls=[dict(index=index, **call) for index, call in enumerate(calls)] or None)
            chunks.append(ChatCompletionChunk.model_validate(dict(**base, choices=[dict(
                index=0, delta=delta, finish_reason=None)])))
            chunks.append(ChatCompletionChunk.model_validate(dict(**base, choices=[dict(
                index=0, delta={}, finish_reason='tool_calls' if calls else 'stop')],
                usage=wire_usage)))
            class Stream:
                def __iter__(self):
                    return iter(chunks)
                def close(self):
                    pass
            return Stream()
        return ChatCompletion.model_validate(dict(id=f'evaluation-{self.exchange.sequence}',
            object='chat.completion', created=int(time.time()), model='gpt-6.1-sol',
            choices=[dict(index=0, finish_reason='tool_calls' if calls else 'stop',
                          message=dict(role='assistant', content=payload['content'], tool_calls=calls or None))],
            usage=wire_usage))


def tool_loop(exchange, prompt, tool_names, run_id, filesystem_policy):
    from tools.registry import registry
    definitions = registry.get_definitions(set(tool_names), quiet=True)
    advertised = {row['function']['name'] for row in definitions}
    messages = [dict(role='user', content=prompt)]
    while True:
        payload = exchange.request(messages, definitions)
        calls = payload.get('tool_calls', [])
        messages.append(dict(role='assistant', content=payload['content'], tool_calls=[dict(
            id=call.get('id') or f'call-{exchange.sequence}-{index}', type='function',
            function=dict(name=call['name'], arguments=call['arguments_json']))
            for index, call in enumerate(calls)]))
        if not calls:
            return dict(final=payload['content'], messages=messages,
                        evaluation_scope='original_tools_custom_loop_conformance')
        for index, call in enumerate(calls):
            denied = filesystem_policy.refusal(call['name'], json.loads(call['arguments_json']))
            if denied is not None:
                result = json.dumps(denied)
            elif call['name'] not in advertised:
                result = json.dumps(dict(error='Tool was not advertised in this run'))
            else:
                result = registry.dispatch(call['name'], json.loads(call['arguments_json']), task_id=run_id)
            messages.append(dict(role='tool', tool_call_id=call.get('id') or
                                 f'call-{exchange.sequence}-{index}', content=result if
                                 isinstance(result, str) else json.dumps(result)))


def full_loop(exchange, prompt, run_id, toolsets, max_calls, filesystem_policy, setup_only=False, model_profile=None, seconds=None, per_call_seconds=None, deadline=None, second_user_message=None, owned_native_delegation=False, child_conflict_plan=None):
    from owned_original_model_exchange import (
        OwnedOriginalModelExchange, OriginalOwnedQuarantine, OriginalOwnedRetirementUnproven)
    owned_exchange = isinstance(exchange, OwnedOriginalModelExchange)
    delegation_errors = ()
    if owned_native_delegation:
        from owned_original_delegation import validate_opt_in, DelegationRefusal, DelegationUnsettled, DelegationFailureGroup
        import model_tools
        validate_opt_in(True, owned=owned_exchange,
            contained=hasattr(model_tools.handle_function_call, 'native_child_event'),
            mode='setup-only' if setup_only else 'full-loop', max_calls=max_calls, seconds=seconds)
        delegation_errors = (DelegationRefusal, DelegationUnsettled, DelegationFailureGroup)
    owner_box = {}
    from agent import model_metadata_http
    from hermes_constants import OPENROUTER_MODELS_URL
    metadata_requests = []
    def offline_metadata(url, **kwargs):
        # Original metadata parsing remains intact; no provider catalogue or
        # price is asserted. This explicit transport fixture reports no models.
        if url not in (OPENROUTER_MODELS_URL, 'https://evaluation.invalid/v1/models',
                       'https://evaluation.invalid/models'):
            raise EvaluationSeamAbort('Unmapped model metadata transport')
        metadata_requests.append(dict(kind='offline_empty_model_catalogue'))
        import httpx
        return httpx.Response(200, json=dict(data=[]), request=httpx.Request('GET', url))
    model_metadata_http.get = offline_metadata
    @contextmanager
    def offline_metadata_stream(url, **kwargs):
        yield offline_metadata(url, **kwargs)
    model_metadata_http.stream = offline_metadata_stream
    from run_agent import AIAgent
    from original_model_budget import ModelBudget
    budget = ModelBudget(seconds=seconds, per_call_seconds=per_call_seconds, deadline=deadline)
    client = SeamClient(exchange, filesystem_policy, model_budget=budget)
    if budget.remaining() <= 0:
        client.abort('Original shared run deadline exhausted')
    from original_compression_seam import declared_profile, install_native_compression
    declared = declared_profile(model_profile)
    if owned_exchange and not declared:
        raise ValueError('Owned original requires explicit common model profile')
    if declared:
        install_native_compression(client, client.abort,
            client_selector=(lambda: owner_box['owner'].current_core() if 'owner' in owner_box else client)
                            if owned_native_delegation else None)
        if owned_exchange and not owned_native_delegation:
            from owned_original_model_exchange import install_owned_compression_client
            install_owned_compression_client(client)
    if owned_exchange:
        client._model_lock = exchange.model_lock
    class EvaluationAgent(AIAgent):
        def run_conversation(self, *args, **kwargs):
            remaining = budget.remaining()
            if remaining <= 0:
                client.abort('Original shared run deadline exhausted')
            self.run_budget_seconds = remaining
            if owned_exchange:
                from agent.interrupt_scope import InterruptScope, bind_interrupt_scope
                scope = InterruptScope()
                self._evaluation_owned_interrupt_scope = scope
                with bind_interrupt_scope(scope):
                    return super().run_conversation(*args, **kwargs)
            return super().run_conversation(*args, **kwargs)
        def _append_guardrail_observation(self, tool_name, function_args, function_result, *, failed, tool_call_id=''):
            output = super()._append_guardrail_observation(tool_name, function_args, function_result, failed=failed, tool_call_id=tool_call_id)
            import model_tools
            dispatcher = model_tools.handle_function_call
            if (delegation_owner is not None and delegation_owner.child_conflict is not None
                    and tool_name == 'delegate_task'):
                delegation_owner.child_conflict.parent_tool(tool_call_id, function_result, output, failed=failed)
            if hasattr(dispatcher, 'observe_guardrail_transform'):
                dispatcher.observe_guardrail_transform(tool_name, tool_call_id, function_result, output)
            return output
        def _create_openai_client(self, *args, **kwargs):
            client.agent = self
            if owned_exchange and kwargs.get('shared') is False:
                return exchange.client(client, self)
            return client
    agent = None
    delegation_owner = None
    conflict_receipt = None
    persistence_original = None
    aggregate_persistence_original = None
    primary_failure = None
    try:
        agent = EvaluationAgent(model='gpt-6.1-sol', provider='custom',
            api_mode='chat_completions', api_key='evaluation-no-credential',
            base_url='https://evaluation.invalid/v1', max_iterations=max_calls,
            max_tokens=declared['max_output_tokens'] if declared else None,
            enabled_toolsets=toolsets, quiet_mode=True, skip_context_files=True,
            skip_memory=True, skip_background_review=True, load_soul_identity=False,
            session_id=run_id, run_budget_seconds=budget.remaining())
        client.agent = agent
        import model_tools
        if owned_native_delegation:
            from owned_original_delegation import (NativeDelegationOwner,
                install_native_bindings, install_exchange_attribution)
            import tools.delegate_tool as native_delegate
            import tools.daemon_pool as native_daemon
            import agent.tool_executor as native_executor
            import agent.periodic_scheduler as native_scheduler
            import hermes_state_registry as native_state_registry
            from agent.oneshot_footprint import is_single_query_session
            if (native_delegate._get_max_spawn_depth() != 1 or
                    native_delegate._get_orchestrator_enabled()):
                raise DelegationRefusal('delegation_native_profile_not_leaf')
            def child_core(child_exchange, child_policy, *, model_budget):
                if (child_exchange is not exchange or child_policy is not filesystem_policy or
                        model_budget is not budget):
                    raise DelegationRefusal('delegation_child_core_owner_mismatch')
                core = SeamClient(child_exchange, child_policy, model_budget=model_budget)
                core._model_lock = exchange.model_lock
                return core
            delegation_owner = NativeDelegationOwner(agent, client, child_core)
            delegation_owner.worker_dispatcher = model_tools.handle_function_call
            owner_box['owner'] = delegation_owner
            if child_conflict_plan is not None:
                from original_child_conflict import OriginalChildConflict
                conflict = OriginalChildConflict(delegation_owner, child_conflict_plan)
                delegation_owner.child_conflict = conflict
                def after_native_ack(operation, payload, request):
                    if operation.phase != 'main':
                        return payload
                    actual_agent = operation.client.agent
                    if actual_agent is agent:
                        conflict.parent_after_ack(operation, payload, request)
                    elif payload.get('complete') is True and payload.get('tool_calls') == []:
                        return conflict.after_ack(actual_agent, operation, payload)
                    return payload
                delegation_owner.patch(exchange, '_native_after_ack', after_native_ack)
            if agent._get_session_db_for_recall() is None or not agent._owns_session_db:
                raise DelegationRefusal('delegation_native_root_database_unavailable')
            delegation_owner.patch(model_tools.handle_function_call, 'native_child_context',
                                   delegation_owner.current_child_binding)
            delegation_owner.patch(model_tools.handle_function_call, 'native_delegation_owner', delegation_owner)
            install_native_bindings(delegation_owner, agent_class=AIAgent,
                delegate=native_delegate, executor=native_executor, daemon=native_daemon,
                scheduler=native_scheduler, state_registry=native_state_registry,
                profile=model_profile, is_single_query_session=is_single_query_session,
                observe_result=lambda row, name, call_id, raw, delivered:
                    model_tools.handle_function_call.observe_guardrail_transform(name, call_id, raw, delivered),
                validate_native_retirement=lambda owner, call_id: owner.validate_native_retirement(call_id))
            install_exchange_attribution(delegation_owner)
        if hasattr(model_tools.handle_function_call, 'observe_persisted_transform'):
            from persisted_result_observation import install_native_observer, install_native_aggregate_observer
            persistence_original = install_native_observer(model_tools.handle_function_call,
                Path(os.environ['HERMES_HOME']) / 'cache/spillover')
            aggregate_persistence_original = install_native_aggregate_observer(model_tools.handle_function_call,
                Path(os.environ['HERMES_HOME']) / 'cache/spillover')
        result = None if setup_only else agent.run_conversation(prompt, task_id=run_id)
        if delegation_owner is not None and delegation_owner.child_conflict is not None:
            delegation_owner.child_conflict.completed_parent(result)
            conflict_receipt = dict(protocol=child_conflict_plan['protocol'],
                fault_qualified=delegation_owner.child_conflict.qualified(),
                plan=copy.deepcopy(child_conflict_plan),
                parent_completed=delegation_owner.child_conflict.parent_completed,
                completed_children=[dict(binding=dict(cell['binding']), role=cell['role'],
                    entry=copy.deepcopy(cell['completed']),
                    source_content=cell['candidate']['raw'] if cell['candidate'] else None,
                    delivered_content=cell['candidate']['delivered'] if cell['candidate'] else None)
                    for cell in delegation_owner.child_conflict.cells.values()],
                receipts=delegation_owner.child_conflict.receipts)
        two_user_turn_receipt = None
        if second_user_message is not None:
            if setup_only:
                raise ValueError('Second user turn requires actual original loop')
            import model_tools
            from original_user_turn_protocol import continue_native_user_turn
            result, two_user_turn_receipt = continue_native_user_turn(agent,result,
                model_tools.handle_function_call,run_id,second_user_message,
                exchange=exchange,budget=budget)
    except (Exception, EvaluationSeamAbort, OriginalOwnedQuarantine, OriginalOwnedRetirementUnproven, *delegation_errors) as error:
        primary_failure = error
        if owned_exchange and agent is not None:
            import model_tools
            from original_failed_evidence import capture_on_failure
            capture_on_failure(exchange, agent, client, model_tools.handle_function_call, error)
        raise
    finally:
        delegation_cleanup = None
        if delegation_owner is not None:
            try:
                delegation_owner.settle(abnormal=primary_failure is not None)
                delegation_owner.validate_native_retirement()
                delegation_owner.root_database_receipt = delegation_owner.close_root_database()
            except BaseException as error:
                delegation_cleanup = error
        if persistence_original is not None:
            import agent.tool_executor as native_executor
            native_executor.maybe_persist_tool_result = persistence_original
        if aggregate_persistence_original is not None:
            import agent.tool_executor as native_executor
            native_executor.enforce_turn_budget = aggregate_persistence_original
        if owned_exchange:
            try:
                if delegation_owner is not None:
                    delegation_owner.retire_exchange()
                    if delegation_cleanup is None:
                        delegation_owner.uninstall()
                else:
                    exchange.retire()
            except BaseException as retirement_error:
                failures = [error for error in (primary_failure, delegation_cleanup, retirement_error)
                            if error is not None]
                if len(failures) > 1:
                    raise (DelegationFailureGroup if owned_native_delegation else BaseExceptionGroup)(
                        'original_primary_and_retirement_failures', failures)
                raise
        if delegation_cleanup is not None:
            if primary_failure is not None:
                raise DelegationFailureGroup('delegation_primary_and_cleanup',
                                         [primary_failure, delegation_cleanup])
            raise delegation_cleanup
    if client.failure:
        error = EvaluationSeamAbort(client.failure)
        if owned_exchange:
            import model_tools
            from original_failed_evidence import capture_on_failure
            capture_on_failure(exchange, agent, client, model_tools.handle_function_call, error)
        raise error
    import model_tools
    output = dict(result=result, two_user_turn_receipt=two_user_turn_receipt, main_model_image_receipts=client.main_model_image_receipts,
                model_phase_receipts=client.model_phase_receipts,
                dispatcher_fault_delivery_receipts=getattr(model_tools.handle_function_call, 'dispatcher_delivery_receipts', []),
                search_fault_delivery_receipts=getattr(model_tools.handle_function_call, 'search_delivery_receipts', []),
                **({'fixed_terminal_pdf_delivery_receipts':model_tools.handle_function_call.pdf_delivery_receipts}
                   if getattr(model_tools.handle_function_call, 'pdf_delivery_receipts', []) else {}),
                persisted_result_delivery_receipts=getattr(model_tools.handle_function_call, 'persisted_delivery_receipts', []),
                evaluation_scope='original_AIAgent_chat_completions_loop',
                metadata_transport='explicit_empty_offline_fixture_unknown_prices',
                metadata_request_count=len(metadata_requests))
    if conflict_receipt is not None:
        output['child_conflict_receipt'] = conflict_receipt
    if delegation_owner is not None:
        output['native_delegation_receipts'] = dict(
            component=delegation_owner.receipts,
            worker=delegation_owner.worker_dispatcher.native_child_receipts,
            inline_results=delegation_owner.worker_dispatcher.native_inline_receipts,
            model_attribution=delegation_owner.model_attribution,
            database_references=list(delegation_owner.database_receipts.values()),
            root_database=delegation_owner.root_database_receipt)
    if owned_exchange:
        output['owned_reasoner_receipts'] = exchange.retirement_receipts
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--manifest', required=True)
    parser.add_argument('--prompt-file', required=True)
    parser.add_argument('--run-id', required=True)
    parser.add_argument('--mode', choices=('tools', 'full-loop', 'setup-only'), default='tools')
    parser.add_argument('--second-user-message-file')
    parser.add_argument('--owned-native-delegation', action='store_true')
    parser.add_argument('--tools', default='web_search,web_extract,read_file,write_file,search_files')
    parser.add_argument('--toolsets', default='web,file')
    parser.add_argument('--max-calls', type=int, default=24)
    parser.add_argument('--seconds', type=float)
    parser.add_argument('--per-call-seconds', type=float)
    parser.add_argument('--deadline', type=float)
    parser.add_argument('--reasoner-transport', choices=('structured_argument_fields_v5_target_permission_context', 'structured_argument_fields_v6_owned_native_auxiliary'))
    parser.add_argument('--reasoner-phases')
    args = parser.parse_args()
    if args.owned_native_delegation and args.reasoner_transport != 'structured_argument_fields_v6_owned_native_auxiliary':
        raise ValueError('Native delegation requires explicit owned transport')
    from original_model_budget import ModelBudget
    budget = ModelBudget(seconds=args.seconds, per_call_seconds=args.per_call_seconds, deadline=args.deadline)
    assert_network_namespace()
    directory = Path(os.environ['UNBOUND_RESEARCH_BRIDGE_DIRECTORY'])
    manifest_path = Path(args.manifest)
    manifest = json.loads(manifest_path.read_text())
    from source_faults import child_conflict_from_schedule
    child_conflict_plan = child_conflict_from_schedule(manifest.get('fault_schedule', []),
        manifest.get('child_conflict_protocol'))
    if child_conflict_plan is not None and not args.owned_native_delegation:
        raise ValueError('Child conflict requires actual owned native delegation')
    violations = []
    hosts = {urlsplit(url).hostname: '8.8.8.8' for url in manifest['sources']}
    install_socket_guard(hosts, violations)
    owned_errors = ()
    if args.reasoner_transport == 'structured_argument_fields_v6_owned_native_auxiliary':
        from owned_original_model_exchange import OwnedOriginalModelExchange, OriginalOwnedRetirementUnproven, OriginalOwnedQuarantine
        if args.mode == 'tools' or not args.reasoner_phases:
            raise ValueError('Owned original requires actual native loop and explicit phases')
        exchange = OwnedOriginalModelExchange(directory, args.run_id,
            phases=args.reasoner_phases.split(','), deadline=budget.deadline,
            max_calls=args.max_calls, timeout=budget.per_call_seconds)
        owned_errors = (OriginalOwnedRetirementUnproven, OriginalOwnedQuarantine)
        if args.owned_native_delegation:
            from owned_original_delegation import DelegationRefusal, DelegationUnsettled, DelegationFailureGroup
            owned_errors += (DelegationRefusal, DelegationUnsettled, DelegationFailureGroup)
    else:
        if args.reasoner_phases is not None:
            raise ValueError('Original phases require explicit owned transport')
        exchange = ModelExchange(directory, args.run_id, max_calls=args.max_calls, timeout=budget.per_call_seconds)
    worker_descriptor = os.environ.get('UNBOUND_HERMES_TOOL_BROKER_FD')
    if worker_descriptor:
        import model_tools
        from tool_broker import DispatcherProxy
        # The original AIAgent executor still owns request/execution middleware
        # and post hooks. Its dispatcher alone crosses the contained pipe.
        model_tools.handle_function_call = DispatcherProxy(int(worker_descriptor),
            network_delivery=any(row.get('boundary') == 'network' for row in manifest.get('fault_schedule', [])))
    from original_common_tool_profile import validate_profile, install as install_common_profile
    if validate_profile(manifest):
        if args.mode == 'tools' or args.owned_native_delegation:
            raise ValueError('common_tool_profile_requires_native_leaf_loop')
        import model_tools
        install_common_profile(model_tools)
    filesystem_policy = EvaluationFilesystemPolicy(Path(os.environ['HERMES_HOME']) / 'workspace',
                                                  manifest_path.parent,
                                                  Path(os.environ.get('UNBOUND_HERMES_TOOL_CACHE',
                                                       str(Path(os.environ['HERMES_HOME']) / 'cache/web'))),
                                                  contained_dispatch=bool(worker_descriptor),
                                                  workspace_namespace=manifest.get('workspace_namespace'),
                                                  model_profile=manifest.get('model_profile'),
                                                  seeded_images=manifest.get('seeded_images', []))
    outcome = dict(status='failed', evaluation_scope=args.mode)
    try:
        from agent.web_search_registry import register_provider
        register_provider(frozen_provider(manifest, manifest_path.parent))
        importlib.import_module('tools.file_tools')
        importlib.import_module('tools.web_tools')
        atomic_json(directory / 'ready.json', dict(version=1, run_id=args.run_id,
                    operation='ready', payload=dict(stack='hermes', mode=args.mode)))
        prompt = Path(args.prompt_file).read_text()
        second_user_message = None
        if args.second_user_message_file:
            candidate = Path(args.second_user_message_file)
            if args.mode != 'full-loop' or not worker_descriptor or candidate.is_symlink() or not candidate.resolve().is_relative_to(manifest_path.parent.resolve()) or candidate.stat().st_size > 65536:
                raise ValueError('Unqualified explicit second user turn input')
            second_user_message = candidate.read_text()

        result = full_loop(exchange, prompt, args.run_id, args.toolsets.split(','), args.max_calls, filesystem_policy,
                           setup_only=args.mode == 'setup-only', model_profile=manifest.get('model_profile'),
                           seconds=budget.seconds, per_call_seconds=budget.per_call_seconds, deadline=budget.deadline, second_user_message=second_user_message,
                           owned_native_delegation=args.owned_native_delegation, child_conflict_plan=child_conflict_plan) \
            if args.mode != 'tools' else tool_loop(exchange, prompt, args.tools.split(','), args.run_id, filesystem_policy)
        if violations:
            raise RuntimeError('Unexpected network attempt invalidates evaluation')
        atomic_json(directory / 'protected-result.json', result)
        outcome = dict(status='completed', evaluation_scope=result['evaluation_scope'])
    except (Exception, EvaluationSeamAbort, *owned_errors) as error:
        # Exception content may contain public fixtures or prompts; never print it.
        outcome = dict(status='failed', error_type=type(error).__name__,
                       evaluation_scope=args.mode)
        atomic_json(directory / 'protected-failure.json', dict(error=str(error)))
        if owned_errors:
            capture_error_type = getattr(exchange, 'failed_native_capture_error', None)
            if capture_error_type is not None:
                outcome['partial_capture_error_type'] = capture_error_type
            from original_failed_evidence import stage
            try:
                stage(directory, args.run_id, exchange)
            except (OSError, TypeError, ValueError) as capture_error:
                error.add_note('Original partial staging failed: ' + type(capture_error).__name__)
                outcome['partial_capture_error_type'] = type(capture_error).__name__
    finally:
        owner_retired = True
        if owned_errors:
            try:
                exchange.retire()
            except owned_errors as error:
                owner_retired = False
                atomic_json(directory / 'protected-retained-owner.json',
                    dict(run_id=args.run_id, transport=args.reasoner_transport,
                        failure_type=type(error).__name__, pending_sequences=list(exchange._operations),
                        quarantined=exchange.quarantine is not None, terminal_published=False))
        if owner_retired:
            payload = dict(**outcome, model_calls=exchange.sequence,
                network_violation_count=len(violations), usage_receipts=exchange.receipts)
            if owned_errors:
                payload['owned_reasoner_retired'] = True
                payload['owned_reasoner_receipts'] = exchange.retirement_receipts
            atomic_json(directory / ('native-terminal-ready.json' if owned_errors else 'terminal.json'), dict(version=1, run_id=args.run_id,
                operation='terminal', payload=payload))
        atomic_json(directory / 'protected-network-policy.json', dict(violations=violations))
    print(json.dumps(dict(status=outcome['status'], model_calls=exchange.sequence,
                         network_violation_count=len(violations))))
    return 0 if outcome['status'] == 'completed' else 1


if __name__ == '__main__':
    raise SystemExit(main())
