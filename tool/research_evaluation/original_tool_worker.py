# SPDX-License-Identifier: MIT
"""Original tool dispatcher in a separate namespace; stdin/stdout are tool IPC.

No model exchange, task manifest, or oracle paths are mounted into this worker.
The parent owns every usage and scoring receipt. This remains opt-in until its
containment and original-tool conformance probes are qualified.
"""
from contextlib import redirect_stdout, redirect_stderr, nullcontext
import io
import json
import os
from pathlib import Path
import sys
from urllib.parse import urlsplit

from isolation import assert_network_namespace, install_socket_guard
from source_boundary import refusal, FINITE_BOUNDARY


def main():
    assert_network_namespace()
    violations = []
    initialize = json.loads(sys.stdin.readline())
    if initialize.get('operation') != 'initialize' or initialize.get('version') != 1:
        raise ValueError('Invalid tool-worker initialization')
    if ('unlisted_permission_policy' in initialize
            and initialize['unlisted_permission_policy'] != 'deny_unlisted_permission_v1'):
        raise ValueError('Unsupported original unlisted permission policy')
    if 'persistence_epoch' in initialize:
        epoch = initialize['persistence_epoch']
        if (not isinstance(epoch, str) or len(epoch) != 32
                or any(character not in '0123456789abcdef' for character in epoch)):
            raise ValueError('Invalid original persistence epoch')
    from original_vision_proof import supports_vision, validate_seeded_images, authorize_image, tool_image_receipt
    from original_common_tool_profile import validate_profile, install as install_common_profile, checked_context
    common_profile = validate_profile(initialize)
    vision_enabled = supports_vision(initialize.get('model_profile'))
    seeded_images = validate_seeded_images(initialize.get('seeded_images', []), vision_enabled)
    if ('vision' in initialize['toolsets']) != vision_enabled:
        raise ValueError('Original vision toolset capability mismatch')
    corpus = Path(initialize['corpus']).resolve()
    boundary = initialize.get('source_boundary')
    if boundary is not None and boundary != FINITE_BOUNDARY:
        raise ValueError('Invalid original worker source boundary')
    manifest = dict(sources=initialize['sources'], search=initialize.get('search', {}),
                    fault_schedule=initialize.get('fault_schedule', []), search_fault_protocol=initialize.get('search_fault_protocol'), search_fault_scope=initialize.get('search_fault_scope'))
    if 'required_tool_contract' in initialize:
        manifest['required_tool_contract'] = initialize['required_tool_contract']
    if 'local_source_contract' in initialize:
        manifest['local_source_contract'] = initialize['local_source_contract']
    if 'fixed_terminal_pdf_witness' in initialize:
        manifest['fixed_terminal_pdf_witness'] = initialize['fixed_terminal_pdf_witness']
    from dispatcher_faults import from_schedule as dispatcher_from_schedule
    dispatcher_faults = dispatcher_from_schedule(manifest['fault_schedule'], initialize.get('dispatcher_fault_protocol'),
        admitted_urls=initialize.get('dispatcher_fault_urls'), known_urls=manifest['sources'])
    from network_pause_restore import from_schedule
    network = from_schedule(manifest['fault_schedule'], initialize.get('network_fault_protocol'))
    from network_delivery_ack import DeliveryAcks
    deliveries = DeliveryAcks(initialize.get('network_epoch')) if network else None
    install_socket_guard({urlsplit(url).hostname: '8.8.8.8' for url in manifest['sources']}, violations, allow_private_unix=True)
    # Keep original import/dispatch diagnostics separate from the IPC stream.
    with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
        import model_tools
        from local_source_observer import install, PDF_WITNESS_CONTRACT, validate_pdf_witness_contract
        pdf_witness = None
        if manifest.get('local_source_contract') == PDF_WITNESS_CONTRACT:
            pdf_witness = validate_pdf_witness_contract(manifest.get('fixed_terminal_pdf_witness'))
        elif 'fixed_terminal_pdf_witness' in manifest:
            raise ValueError('Unselected fixed terminal PDF witness contract')
        local_reads = install(workspace_namespace=initialize.get('workspace_namespace'),
                              workspace=os.environ['TERMINAL_CWD'], pdf_witness=pdf_witness)
        from native_write_witness import validate_contract, install as install_writes
        native_writes = install_writes(workspace_namespace=initialize.get('workspace_namespace'), workspace=os.environ['TERMINAL_CWD']) if validate_contract(manifest) else []
        from agent.web_search_registry import register_provider
        from original_hermes_bridge import frozen_provider
        provider = frozen_provider(manifest, corpus, network=network)
        register_provider(provider)
        if common_profile:
            install_common_profile(model_tools)
        tools = model_tools.get_tool_definitions(enabled_toolsets=initialize['toolsets'])
        from permission_faults import EditPermissionFaults
        from acp_adapter.edit_approval import set_edit_approval_requester
        permissions = EditPermissionFaults([item for item in manifest['fault_schedule']
                                           if item.get('boundary') == 'control'],
                                           workspace=os.environ['TERMINAL_CWD'],
                                           controls=initialize.get('permission_controls', []),
                                           unlisted_permission_policy=initialize.get('unlisted_permission_policy'))
        if permissions.pending or permissions.controls:
            set_edit_approval_requester(permissions.approve)
    from filesystem_policy import EvaluationFilesystemPolicy
    filesystem_policy = EvaluationFilesystemPolicy(os.environ['TERMINAL_CWD'], corpus,
        Path(os.environ['HERMES_HOME']) / 'cache/web', contained_dispatch=True,
        workspace_namespace=initialize.get('workspace_namespace'),
        model_profile=initialize.get('model_profile'), seeded_images=seeded_images)
    model_tools.handle_function_call = filesystem_policy.wrap_dispatcher(model_tools.handle_function_call)
    from original_user_turn_protocol import OriginalUserTurns
    user_turns = OriginalUserTurns(permissions)
    child_owners = None
    if 'delegation_root_task_id' in initialize:
        from owned_original_delegation import WorkerChildOwners, worker_native_runtime
        child_owners = WorkerChildOwners(initialize['delegation_root_task_id'], worker_native_runtime())
    allowed = {tool['function']['name'] for tool in tools}
    sys.stdout.write(json.dumps(dict(version=1, operation='ready', tools=tools,
        **({'native_delegation_root_task_id':child_owners.root_task_id}
           if child_owners is not None else {}))) + '\n')
    sys.stdout.flush()
    failed_network_calls = set()
    delivery_names = {}
    seen_call_ids = set()
    last_request_sequence = 0
    for line in sys.stdin:
        request = json.loads(line)
        sequence = request.get('sequence')
        if type(sequence) is not int or sequence != last_request_sequence + 1:
            raise ValueError('Invalid worker request sequence')
        last_request_sequence = sequence
        if request.get('operation') in {'native_child_acquire', 'native_child_retire'}:
            if (child_owners is None or request.get('version') != 1 or
                    set(request) != ({'version','operation','sequence','binding','cleanup_deadline'}
                        if request['operation'] == 'native_child_retire' else {'version','operation','sequence','binding'})):
                raise ValueError('Unopted or malformed native child event')
            receipt, failure_type, failure_code = None, None, None
            try:
                if request['operation'] == 'native_child_acquire':
                    receipt = child_owners.acquire(request['binding'])
                else:
                    receipt = child_owners.retire(request['binding'], cleanup_deadline=request['cleanup_deadline'])
            except Exception as error:
                failure_type = type(error).__name__
                code = str(error)
                if code.startswith('native_child_') and len(code) <= 192 and all(c in 'abcdefghijklmnopqrstuvwxyz0123456789_' for c in code):
                    failure_code = code
            sys.stdout.write(json.dumps(dict(version=1,operation=request['operation']+'_result',
                sequence=sequence,binding=request['binding'],receipt=receipt,
                failure_type=failure_type,failure_code=failure_code))+'\n')
            sys.stdout.flush()
            continue
        if request.get('operation') == 'begin_user_turn':
            if set(request) != {'version', 'operation', 'sequence', 'declaration'} or request['version'] != 1:
                raise ValueError('Malformed trusted user turn event')
            permissions, turn_receipt = user_turns.begin(request['declaration'])
            set_edit_approval_requester(permissions.approve)
            sys.stdout.write(json.dumps(dict(version=1,operation='begin_user_turn_result',
                sequence=sequence,receipt=turn_receipt)) + '\n')
            sys.stdout.flush()
            continue
        if request.get('operation') == 'network_delivery_ack':
            if not deliveries or request.get('version') != 1:
                raise ValueError('Unopted network delivery ACK')
            from agent.tool_dispatch_helpers import make_tool_result_message
            acknowledgement = request.get('acknowledgement')
            from network_delivery_ack import native_serialized_content
            public_call = deliveries.verify(acknowledgement, serialize=lambda output, identity: native_serialized_content(delivery_names[identity], output, identity))
            network.result_delivered(public_call, failed=public_call in failed_network_calls,
                                     actual_result_id=request['acknowledgement']['result_digest'],
                                     failure_visible=delivery_names[acknowledgement['tool_call_id']] in {'web_search', 'web_extract'})
            sys.stdout.write(json.dumps(dict(version=1, operation='network_delivery_ack_result',
                sequence=request['sequence'], acknowledged=True, network_pause_restore_receipts=list(network.receipts),
                network_fault_qualified=network.qualified)) + '\n')
            sys.stdout.flush()
            continue
        sequence, name = request['sequence'], request['name']
        dispatcher_fault_before = len(dispatcher_faults.receipts) if dispatcher_faults else 0
        if request.get('version') != 1 or request.get('operation') not in {'tool_call', 'policy_refusal'} or name not in allowed:
            raise ValueError('Unadvertised original tool request')
        identity = request.get('tool_call_id')
        if not isinstance(identity, str) or not identity or identity in seen_call_ids:
            raise ValueError('Invalid worker tool-call identity')
        native_child = request.get('native_child')
        if native_child is not None:
            if child_owners is None:
                raise ValueError('Unopted native child dispatch')
            child_owners.require(native_child, request['run_id'])
        elif child_owners is not None and request['run_id'] in child_owners.rows:
            raise ValueError('Missing native child dispatch binding')
        policy_denied = None
        if request['operation'] == 'policy_refusal':
            if set(request) != ({'version', 'operation', 'sequence', 'name', 'arguments', 'run_id', 'tool_call_id', 'dispatcher_context'} | ({'native_child'} if native_child is not None else set())) or request['dispatcher_context'] != {} or not isinstance(request['run_id'], str) or not request['run_id'] or not isinstance(request['arguments'], dict):
                raise ValueError('Invalid trusted policy refusal event')
            policy_denied = filesystem_policy.refusal(name, request['arguments'])
            if policy_denied is None:
                raise ValueError('Policy refusal event does not match actual policy')
        user_turns.observe_call(request.get('run_id'))
        seen_call_ids.add(identity)
        public_call = network.public_call() if network else None
        provider.network_public_call = public_call
        if provider.search_fault:
            provider.search_fault.public_call(request['tool_call_id'], name)
        before = len(violations)
        search_faults_before = len(provider.search_fault_receipts)
        faults_before = len(provider.fault_receipts)
        accesses_before = len(provider.source_access_receipts)
        permissions_before = len(permissions.receipts)
        grants_before = len(permissions.control_receipts)
        local_before = len(local_reads)
        write_before = len(native_writes)
        context = request.get('dispatcher_context', {})
        allowed_context = {'session_id', 'turn_id', 'api_request_id', 'user_task',
            'enabled_tools', 'skip_pre_tool_call_hook', 'skip_tool_request_middleware',
            'skip_tool_execution_middleware', 'tool_request_middleware_trace',
            'enabled_toolsets', 'disabled_toolsets'}
        if not isinstance(context, dict) or set(context) - allowed_context:
            raise ValueError('Unsupported original dispatcher context')
        if common_profile:
            context = checked_context(context)
        else:
            context.setdefault('enabled_tools', list(allowed))
        mapped_read = request.get('persisted_read')
        if mapped_read is not None and (name != 'read_file' or request['operation'] != 'tool_call'
                or not isinstance(mapped_read, dict) or set(mapped_read) != {'copy_identity','read_tool_call_id','epoch','originating_tool_call_id'}
                or not isinstance(initialize.get('persistence_epoch'),str)
                or mapped_read['epoch'] != initialize['persistence_epoch']
                or mapped_read['originating_tool_call_id'] not in seen_call_ids
                or mapped_read['read_tool_call_id'] != identity
                or mapped_read['copy_identity'].get('path') != request['arguments'].get('path')):
            raise ValueError('Invalid trusted mapped native read')
        image_receipts = []
        image_descriptor = None
        image_refusal = None
        if name == 'vision_analyze' and policy_denied is None:
            try:
                image_descriptor = authorize_image(request['arguments'], os.environ['TERMINAL_CWD'],
                    seeded_images, vision_enabled, workspace_namespace=initialize.get('workspace_namespace'))
            except ValueError:
                image_refusal = dict(error='original_vision_seed_scope_denied')
            if image_refusal is None:
                from tools.vision_tools import _should_use_native_vision_fast_path
                if not _should_use_native_vision_fast_path():
                    image_refusal = dict(error='original_vision_native_fast_path_required')
        dispatch_arguments = dispatcher_faults.before(name, request['arguments'], identity) if dispatcher_faults and policy_denied is None else request['arguments']
        denied = refusal(boundary, manifest['sources'], name, dispatch_arguments)
        original_dispatcher_called = False
        if policy_denied is not None:
            result = json.dumps(policy_denied)
        elif image_refusal is not None:
            result = image_refusal
        elif denied is not None:
            result = denied['result']
        else:
            with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                with model_tools.suppress_post_tool_call_hook():
                    original_dispatcher_called = True
                    from local_source_observer import dispatch_scope
                    with dispatch_scope(name, dispatch_arguments, request['tool_call_id']), \
                            (child_owners.dispatch(native_child, request['run_id']) if child_owners else nullcontext()), \
                            (filesystem_policy.verified_owned_read(mapped_read['copy_identity']) if mapped_read else nullcontext()):
                        result = model_tools.handle_function_call(name, dispatch_arguments,
                            request['run_id'], tool_call_id=request['tool_call_id'], **context)
        pdf_witnesses = []
        if pdf_witness is not None:
            from local_source_observer import finalize_pdf_witnesses
            pdf_witnesses = finalize_pdf_witnesses(local_reads.pdf_witnesses,
                name, dispatch_arguments, request['tool_call_id'], result)
        if image_descriptor is not None and image_refusal is None:
            image_receipts.append(tool_image_receipt(result, image_descriptor, request['tool_call_id'], sequence))
        persisted_projection = None
        if mapped_read is not None:
            from persisted_result_observation import native_read_projection
            persisted_projection = native_read_projection(mapped_read['copy_identity'],
                request['arguments'], result, request['run_id'], os.environ['TERMINAL_CWD'])
        if dispatcher_faults and original_dispatcher_called:
            dispatcher_faults.returned(identity, result)
        for search_receipt in provider.search_fault_receipts[search_faults_before:]:
            from network_delivery_ack import content_digest
            search_receipt['actual_result_sha256'] = content_digest(result)
            search_receipt['actual_dispatch_returned'] = original_dispatcher_called
        response = dict(version=1, operation='tool_result', sequence=sequence,
            name=name, tool_call_id=request['tool_call_id'], result=result,
            network_violations=violations[before:],
            source_fault_receipts=provider.fault_receipts[faults_before:],
            search_fault_receipts=provider.search_fault_receipts[search_faults_before:])
        if native_child is not None:
            response['native_child'] = native_child
        if network:
            from agent.tool_dispatch_helpers import make_tool_result_message
            serialized = make_tool_result_message(name, result, request['tool_call_id'])['content']
            deliveries.record(public_call=public_call, tool_call_id=request['tool_call_id'], serialized_content=serialized, raw_result=result)
            delivery_names[request['tool_call_id']] = name
            if any(row.get('public_call') == public_call and row.get('offline') for row in network.receipts):
                if name in {'web_search', 'web_extract'}:
                    failed_network_calls.add(public_call)
                elif not any(row.get('event') == 'unsupported_nested_failure_delivery' for row in network.receipts):
                    network.receipts.append(dict(event='unsupported_nested_failure_delivery', public_call=public_call, tool_name=name))
            response['network_delivery_receipt'] = deliveries.records[request['tool_call_id']]
            response['network_pause_restore_receipts'] = list(network.receipts)
        response['filesystem_refusal_receipts'] = [dict(kind='filesystem_scope_refusal', tool_call_id=identity, code=policy_denied['code'], original_dispatcher_called=False, network_attempted=False)] if policy_denied else []
        if persisted_projection is not None:
            response['persisted_read_native_projection'] = persisted_projection
        response['search_fault_observations'] = list(provider.search_fault.observations) if provider.search_fault else []
        response['model_image_tool_receipts'] = image_receipts
        response['dispatcher_fault_receipts'] = dispatcher_faults.receipts[dispatcher_fault_before:] if dispatcher_faults else []
        response['source_boundary_refusal_receipts'] = [denied['receipt']] if denied else []
        response['user_turn_receipts'] = list(user_turns.receipts)
        response['first_controller_denial_preserved'] = user_turns.controllers[0].denied
        response['permission_fault_receipts'] = permissions.receipts[permissions_before:]
        response['source_access_receipts'] = provider.source_access_receipts[accesses_before:]
        response['local_source_read_receipts'] = local_reads[local_before:]
        if pdf_witnesses:
            response['fixed_terminal_pdf_witness_receipts'] = pdf_witnesses
        if manifest.get('required_tool_contract') is not None:
            response['native_write_receipts'] = native_writes[write_before:]
        from local_source_observer import native_dispatch_receipt
        response['native_source_dispatch_receipt'] = native_dispatch_receipt(
            name, dispatch_arguments, request['tool_call_id'], result, original_dispatcher_called)
        response['permission_control_receipts'] = permissions.control_receipts[grants_before:]
        sys.stdout.write(json.dumps(response, ensure_ascii=False) + '\n')
        sys.stdout.flush()


if __name__ == '__main__':
    main()
