# SPDX-License-Identifier: MIT
"""Parent-owned bounded tool IPC; the model namespace receives only a socket.

The original model loop keeps executor middleware. Its original dispatcher
executes in the separately contained worker; parallel calls are serialized.
No task, oracle, control, or model exchange files enter that worker.
"""
import json
import copy
import hashlib
import socket
import threading
import time
import errno
from contextlib import nullcontext


MAX_MESSAGE = 2_000_000


class _OwnedSocketClosed(Exception):
    """Only the broker's own socket operation observed its local close."""


def receive(channel):
    chunks = bytearray()
    while True:
        chunk = channel.recv(1)
        if not chunk:
            raise EOFError('Tool broker pipe closed')
        if chunk == b'\n':
            return json.loads(chunks)
        chunks.extend(chunk)
        if len(chunks) > MAX_MESSAGE:
            raise ValueError('Tool broker message exceeds budget')


def send(channel, value):
    data = json.dumps(value).encode()
    if len(data) > MAX_MESSAGE:
        raise ValueError('Tool broker message exceeds budget')
    channel.sendall(data + b'\n')


class DispatcherProxy:
    def __init__(self, descriptor, timeout=120, *, network_delivery=False):
        self.channel = socket.socket(fileno=descriptor)
        self.channel.settimeout(timeout)
        self.lock = threading.Lock()
        self.sequence = 0
        self.network_delivery = network_delivery
        self.deliveries = None
        self._model_image_calls = {}
        self.dispatcher_deliveries = None
        self.dispatcher_delivery_receipts = []
        self.search_deliveries = None
        self.search_delivery_receipts = []
        self._native_results = {}
        self._native_guardrails = {}
        self.persisted_deliveries = None
        self.persisted_delivery_receipts = []
        self.native_child_context = None
        self.native_child_receipts = []
        self.native_delegation_owner = None
        self.native_inline_receipts = []
        self.pdf_deliveries = None
        self._pdf_witness_calls = {}
        self.pdf_delivery_receipts = []

    def __call__(self, function_name, function_args, task_id=None,
                 tool_call_id=None, **context):
        with self.lock:
            self.sequence += 1
            identity = dict(version=1, sequence=self.sequence,
                            name=function_name, tool_call_id=tool_call_id)
            child = self.native_child_context() if self.native_child_context else None
            if child is not None and child['child_task_id'] != task_id:
                raise ValueError('Native child dispatcher task mismatch')
            send(self.channel, dict(**identity, operation='dispatch',
                arguments=function_args, run_id=task_id,
                dispatcher_context=context,
                **({'native_child':child} if child is not None else {})))
            response = receive(self.channel)
            if any(response.get(k) != v for k, v in identity.items()):
                raise ValueError('Tool broker identity mismatch')
            if response.get('operation') != 'dispatch_result':
                raise ValueError('Tool broker operation mismatch')
            if response.get('failed'):
                raise RuntimeError('Contained original dispatcher failed')
            from network_delivery_ack import content_digest
            if not isinstance(tool_call_id, str) or tool_call_id in self._native_results:
                raise ValueError('Ambiguous native dispatch result identity')
            self._native_results[tool_call_id] = dict(name=function_name,
                raw_result=copy.deepcopy(response['result']), sequence=self.sequence,
                persistence_epoch=response.get('native_persistence_epoch'),
                native_child=copy.deepcopy(child))
            pdf_witnesses = response.get('fixed_terminal_pdf_witness_receipts', [])
            if pdf_witnesses:
                if (function_name not in {'execute_code', 'terminal'}
                        or not isinstance(pdf_witnesses, list)
                        or not 1 <= len(pdf_witnesses) <= 128
                        or tool_call_id in self._pdf_witness_calls):
                    raise ValueError('Invalid fixed terminal PDF broker witness')
                # A real but incomplete observation is only a failed proof. It
                # must not change the native tool's return or become a runtime
                # error. Only a claimed complete join enters the trusted
                # delivery tracker, where every parent/body field is checked.
                complete_witnesses = [witness for witness in pdf_witnesses
                    if isinstance(witness, dict) and witness.get(
                        'complete_native_output_joined_to_outer_result') is True]
                if complete_witnesses:
                    try:
                        outer = json.loads(response['result']) if isinstance(response['result'], str) else response['result']
                    except (TypeError, ValueError):
                        outer = None
                    output = outer.get('output') if isinstance(outer, dict) else None
                    from local_source_observer import (
                        PDF_WITNESS_CONTRACT, _complete_native_output_delivery,
                        arguments_sha256, pdf_witness_observation_id,
                    )
                    code_sha = (hashlib.sha256(function_args['code'].encode('utf-8')).hexdigest()
                                if function_name == 'execute_code'
                                and isinstance(function_args.get('code'), str) else None)
                    outer_success = (isinstance(outer, dict)
                        and outer.get('error') in {None, ''}
                        and type(outer.get('exit_code')) is int
                        and outer['exit_code'] == 0
                        and isinstance(output, str) and bool(output))
                    if function_name == 'execute_code':
                        outer_success = (outer_success
                            and outer.get('status') == 'success'
                            and outer.get('stdout_truncated') is False
                            and outer.get('stdout_bytes_omitted') == 0)
                    observation_ids = set()
                    for witness in complete_witnesses:
                        observation_id = pdf_witness_observation_id(witness)
                        if observation_id is None or observation_id in observation_ids:
                            raise ValueError('Duplicate fixed terminal PDF child observation')
                        observation_ids.add(observation_id)
                        delivered_kind = _complete_native_output_delivery(
                            output, witness.get('complete_native_output_sha256'),
                            witness.get('complete_native_output_bytes'))
                        if (witness.get('contract_version') != PDF_WITNESS_CONTRACT
                                or witness.get('actual_parent_tool_call_id') != tool_call_id
                                or witness.get('parent_tool') != function_name
                                or witness.get('outer_tool') != function_name
                                or witness.get('parent_arguments_sha256') != arguments_sha256(function_args)
                                or witness.get('outer_arguments_sha256') != arguments_sha256(function_args)
                                or witness.get('parent_code_sha256') != code_sha
                                or witness.get('outer_code_sha256') != code_sha
                                or not outer_success
                                or witness.get('outer_dispatch_successful') is not True
                                or witness.get('native_terminal_successful') is not True
                                or witness.get('native_output_delivered_in_outer_result') is not True
                                or delivered_kind not in {
                                    'exact_raw_outer_output',
                                    'exact_bounded_json_string_leaf'}
                                or witness.get('native_output_delivery_kind') != delivered_kind
                                or witness.get('outer_result_body_sha256')
                                    != content_digest(response['result'])
                                or witness.get('outer_result_output_sha256')
                                    != (hashlib.sha256(output.encode('utf-8')).hexdigest()
                                        if isinstance(output, str) else None)):
                            raise ValueError('Fixed terminal PDF result differs from outer dispatch')
                    from network_delivery_ack import DeliveryAcks, native_serialized_content
                    if self.pdf_deliveries is None:
                        self.pdf_deliveries = DeliveryAcks('trusted-fixed-terminal-pdf-witness-v1')
                    self.pdf_deliveries.record(public_call=self.sequence,
                        tool_call_id=tool_call_id, raw_result=response['result'],
                        serialized_content=native_serialized_content(
                            function_name, response['result'], tool_call_id))
                    self._pdf_witness_calls[tool_call_id] = copy.deepcopy(complete_witnesses)
            images = response.get('model_image_tool_receipts', [])
            if images:
                if (function_name != 'vision_analyze' or not isinstance(images, list) or len(images) > 8
                        or not isinstance(tool_call_id, str) or tool_call_id in self._model_image_calls
                        or any(not isinstance(row, dict) or row.get('tool_call_id') != tool_call_id or row.get('tool_name') != function_name or row.get('native_vision') is not True for row in images)):
                    raise ValueError('Invalid trusted worker image receipt')
                self._model_image_calls[tool_call_id] = dict(name=function_name, tool_call_id=tool_call_id, model_image_tool_receipts=copy.deepcopy(images))
            faults = response.get('dispatcher_fault_receipts', [])
            if faults:
                from network_delivery_ack import DeliveryAcks, content_digest, native_serialized_content
                if len(faults) != 1 or faults[0].get('tool_call_id') != tool_call_id or faults[0].get('actual_result_sha256') != content_digest(response['result']):
                    raise ValueError('Invalid trusted dispatcher fault result binding')
                self.dispatcher_deliveries = DeliveryAcks('trusted-dispatcher-fault-v1')
                self.dispatcher_deliveries.record(public_call=faults[0]['public_call'], tool_call_id=tool_call_id, raw_result=response['result'], serialized_content=native_serialized_content(function_name,response['result'],tool_call_id))
            search_faults = response.get('search_fault_receipts', [])
            if search_faults:
                from network_delivery_ack import DeliveryAcks, content_digest, native_serialized_content
                if (function_name != 'web_search' or not isinstance(search_faults, list) or len(search_faults) != 1 or search_faults[0].get('tool_call_id') != tool_call_id or search_faults[0].get('actual_dispatch_returned') is not True or search_faults[0].get('actual_result_sha256') != content_digest(response['result'])):
                    raise ValueError('Invalid trusted empty search result binding')
                if self.search_deliveries is not None:
                    raise ValueError('Duplicate empty search delivery epoch')
                self.search_deliveries = DeliveryAcks('trusted-empty-search-v1')
                self.search_deliveries.record(public_call=search_faults[0]['public_call'], tool_call_id=tool_call_id, raw_result=response['result'], serialized_content=native_serialized_content(function_name,response['result'],tool_call_id))
            if self.network_delivery:
                from network_delivery_ack import DeliveryAcks
                receipt = response['network_delivery_receipt']
                if self.deliveries is None:
                    self.deliveries = DeliveryAcks(receipt['epoch'])
                self.deliveries.record_trusted(receipt)
            return response['result']

    def native_child_event(self, event, binding, *, cleanup_deadline=None):
        if self.native_child_context is None or event not in {'acquire', 'retire'}:
            raise ValueError('Native child lifecycle not opted in')
        with self.lock:
            previous_timeout = self.channel.gettimeout()
            if event == 'retire':
                remaining = cleanup_deadline - time.monotonic() if type(cleanup_deadline) in (int, float) else 0
                if not 0 < remaining <= 5:
                    raise ValueError('Native child cleanup deadline exhausted or invalid')
                self.channel.settimeout(min(previous_timeout or remaining, remaining))
            try:
                self.sequence += 1
                send(self.channel, dict(version=1, sequence=self.sequence,
                    operation='native_child_' + event, binding=binding,
                    **({'cleanup_deadline':cleanup_deadline} if event == 'retire' else {})))
                response = receive(self.channel)
                if (set(response) != {'version','sequence','operation','binding','receipt'} or
                        response['version'] != 1 or response['sequence'] != self.sequence or
                        response['operation'] != 'native_child_' + event + '_result' or
                        response['binding'] != binding):
                    raise ValueError('Native child broker response mismatch')
                self.native_child_receipts.append(response)
                return response['receipt']
            finally:
                self.channel.settimeout(previous_timeout)

    def record_native_inline_delegation(self, owner, call_id, task_id, raw_result):
        """Actual native inline result, after owner settlement; never a worker-transport receipt."""
        from owned_original_delegation import NativeDelegationOwner
        from network_delivery_ack import content_digest
        if (not isinstance(owner, NativeDelegationOwner) or self.native_delegation_owner is not owner or
                owner.worker_dispatcher is not self or owner.current_core() is not owner.root_core or
                owner.parent_task_ids.get(call_id) != task_id or task_id != owner.root.session_id):
            raise ValueError('Unbound native inline delegation owner')
        owner.require_open()
        if not isinstance(raw_result, str):
            raise ValueError('Native inline delegation result must be original text')
        children = [row for row in owner.children if row.call_id == call_id]
        if any(row.active_turns or not row.close_returned or row.worker_binding is None or
               not isinstance(row.worker_retirement, dict) or
               row.worker_retirement.get('native_resources_retired') is not True or
               row.worker_retirement.get('binding') != row.worker_binding for row in children):
            raise ValueError('Unsettled native inline delegation children')
        if not isinstance(call_id, str) or not call_id or call_id in self._native_results:
            raise ValueError('Ambiguous native inline delegation result identity')
        scope = dict(origin='native_inline_delegation', native_call_id=call_id,
                     parent_session_id=owner.root.session_id, task_id=task_id,
                     children=len(children), raw_result_sha256=content_digest(raw_result),
                     worker_transport=False, source_processing_credit=False)
        self._native_results[call_id] = dict(name='delegate_task', raw_result=copy.deepcopy(raw_result),
            native_child=None, sequence=None, persistence_epoch=None, inline_scope=scope)
        self.native_inline_receipts.append(copy.deepcopy(scope))

    def trusted_model_image_calls(self):
        return copy.deepcopy(list(self._model_image_calls.values()))

    def begin_user_turn(self, declaration):
        with self.lock:
            self.sequence += 1
            send(self.channel,dict(version=1,sequence=self.sequence,
                operation='begin_user_turn',declaration=declaration))
            response=receive(self.channel)
            if set(response) != {'version','sequence','operation','receipt'} or response['version'] != 1 or response['sequence'] != self.sequence or response['operation'] != 'begin_user_turn_result':
                raise ValueError('Invalid original second user turn transport')
            return response['receipt']

    def observe_guardrail_transform(self, tool_name, tool_call_id, raw_result, output):
        from network_delivery_ack import native_serialized_content
        from network_delivery_ack import content_digest
        actual = self._native_results.get(tool_call_id)
        child = self.native_child_context() if self.native_child_context else None
        if actual is not None and actual.get('native_child') != child:
            raise ValueError('Native child guardrail owner mismatch')
        if actual is None or actual['name'] != tool_name or content_digest(actual['raw_result']) != content_digest(raw_result):
            raise ValueError('Unbound native guardrail source result')
        if 'inline_scope' in actual and tool_call_id in self._native_guardrails:
            raise ValueError('Native inline delegation guardrail replay')
        self._native_guardrails[tool_call_id] = copy.deepcopy(output)
        trackers = [tracker for tracker in (self.deliveries, self.dispatcher_deliveries,
                    self.search_deliveries, self.pdf_deliveries)
                    if tracker is not None and tool_call_id in tracker.records]
        if not trackers:
            if self.network_delivery and 'inline_scope' not in actual:
                raise ValueError('Original transform observed before actual dispatch')
            return
        serialized = native_serialized_content(tool_name, output, tool_call_id)
        for tracker in trackers:
            tracker.observe_guardrail_transform(tool_call_id, raw_result, output, serialized)

    def observe_persisted_transform(self, observation):
        from network_delivery_ack import DeliveryAcks, native_serialized_content, content_digest
        identity = observation.get('tool_call_id')
        if self._native_results.get(identity, {}).get('inline_scope') is not None:
            raise ValueError('Native inline delegation persistence is unqualified')
        actual = self._native_results.get(identity)
        guardrail = self._native_guardrails.get(identity)
        if actual is None or actual['name'] != observation.get('tool_name') or content_digest(guardrail) != observation.get('input_digest'):
            raise ValueError('Persistence differs from actual native guardrail return')
        with self.lock:
            self.sequence += 1
            send(self.channel, dict(version=1, sequence=self.sequence,
                operation='persisted_result_observation', observation=observation,
                epoch=actual['persistence_epoch'],
                raw_result_digest=content_digest(actual['raw_result']),
                guardrail_output=guardrail))
            response = receive(self.channel)
            if response != dict(version=1, sequence=self.sequence,
                    operation='persisted_result_observation_result', registered=True):
                raise ValueError('Invalid trusted persistence registration')
        if self.persisted_deliveries is None:
            self.persisted_deliveries = DeliveryAcks('trusted-native-persistence-v1')
        self.persisted_deliveries.record(public_call=actual['sequence'], tool_call_id=identity,
            raw_result=actual['raw_result'], serialized_content=native_serialized_content(actual['name'], actual['raw_result'], identity))
        self.persisted_deliveries.observe_guardrail_transform(identity, actual['raw_result'],
            guardrail, native_serialized_content(actual['name'], guardrail, identity))
        for tracker in (self.persisted_deliveries, self.deliveries, self.dispatcher_deliveries, self.search_deliveries):
            if tracker is not None and identity in tracker.records:
                tracker.observe_persisted_transform(observation)

    def acknowledge_messages(self, messages, *, model_request_sequence=None,
                             request_kind='main', pdf_request_published=True):
        if (self.pdf_deliveries is not None and request_kind == 'main'
                and pdf_request_published is True):
            for acknowledgement in self.pdf_deliveries.observed_messages(messages):
                if type(model_request_sequence) is not int or model_request_sequence < 1:
                    raise ValueError('Fixed terminal PDF witness lacks next MAIN sequence')
                self.pdf_deliveries.verify(acknowledgement)
                witnesses = self._pdf_witness_calls[acknowledgement['tool_call_id']]
                if isinstance(witnesses, dict):
                    witnesses = [witnesses]
                from local_source_observer import pdf_witness_observation_id
                outputs = [dict(
                    observation_id=pdf_witness_observation_id(witness),
                    source_path=witness.get('source_path'),
                    first_page=witness.get('first_page'),
                    last_page=witness.get('last_page'),
                    native_terminal_arguments_sha256=witness.get(
                        'native_terminal_arguments_sha256'),
                    complete_native_output_sha256=witness.get(
                        'complete_native_output_sha256'),
                    complete_native_output_bytes=witness.get(
                        'complete_native_output_bytes'))
                    for witness in witnesses]
                receipt = dict(
                    tool_call_id=acknowledgement['tool_call_id'],
                    model_request_sequence=model_request_sequence,
                    request_kind=request_kind,
                    actual_main_request_published=True,
                    actual_tool_result_delivered_to_main=True,
                    actual_tool_result_sha256=acknowledgement['result_digest'],
                    actual_native_result_sha256=acknowledgement['raw_result_digest'],
                    complete_native_outputs=outputs)
                if len(outputs) == 1:
                    receipt['complete_native_output_sha256'] = outputs[0][
                        'complete_native_output_sha256']
                self.pdf_delivery_receipts.append(receipt)
        if self.persisted_deliveries is not None:
            for acknowledgement in self.persisted_deliveries.observed_messages(messages):
                self.persisted_deliveries.verify(acknowledgement)
                self.persisted_delivery_receipts.append(dict(tool_call_id=acknowledgement['tool_call_id'],
                    model_request_sequence=model_request_sequence, request_kind=request_kind,
                    actual_native_persisted_TOOL_delivered=True,
                    result_digest=acknowledgement['result_digest'],
                    persistence=acknowledgement['guardrail_transform']['native_persistence']))
        if self.dispatcher_deliveries is not None:
            for acknowledgement in self.dispatcher_deliveries.observed_messages(messages):
                self.dispatcher_deliveries.verify(acknowledgement)
                self.dispatcher_delivery_receipts.append(dict(tool_call_id=acknowledgement['tool_call_id'], raw_result_sha256=acknowledgement['raw_result_digest'], actual_tool_result_sha256=acknowledgement['result_digest'], actual_tool_result_delivered=True))
        if self.search_deliveries is not None and request_kind == 'main':
            for acknowledgement in self.search_deliveries.observed_messages(messages):
                if type(model_request_sequence) is not int or model_request_sequence < 1:
                    raise ValueError('Empty search missing actual main request sequence')
                self.search_deliveries.verify(acknowledgement)
                self.search_delivery_receipts.append(dict(tool_call_id=acknowledgement['tool_call_id'], public_call=acknowledgement['public_call'], raw_result_sha256=acknowledgement['raw_result_digest'], actual_tool_result_sha256=acknowledgement['result_digest'], model_request_sequence=model_request_sequence, request_kind=request_kind, actual_tool_result_delivered=True, observer_contract='trusted_native_search_delivery_v1'))
        if not self.network_delivery or self.deliveries is None:
            return
        with self.lock:
            for acknowledgement in self.deliveries.observed_messages(messages):
                self.sequence += 1
                send(self.channel, dict(version=1, sequence=self.sequence,
                    operation='network_delivery_ack', acknowledgement=acknowledgement))
                response = receive(self.channel)
                if response != dict(version=1, sequence=self.sequence, operation='network_delivery_ack_result', acknowledged=True):
                    raise ValueError('Invalid broker network delivery ACK')
                self.deliveries.verify(acknowledgement)


class ParentToolBroker:
    def __init__(self, worker, *, filesystem_policy=None, spill_publication=None):
        self.worker = worker
        self.spill_publication = spill_publication
        self.filesystem_policy = filesystem_policy
        self.filesystem_refusal_receipts = []
        self._dispatch_digests = {}
        self.spill_copies = None
        self.parent, self.child = socket.socketpair()
        self.failure = None
        self._closing = threading.Event()
        self._socket_shutdown = threading.Event()
        self._socket_state_lock = threading.Lock()
        self._close_lock = threading.Lock()
        self._worker_closed = False
        from network_delivery_ack import DeliveryAcks
        self.deliveries = DeliveryAcks(worker.network_epoch) if getattr(worker, 'network_epoch', None) else None
        self.thread = threading.Thread(target=self._serve, daemon=True)

    def start(self):
        self.thread.start()

    def _socket_io(self, operation, *args):
        try:
            return operation(self.parent, *args)
        except OSError as error:
            with self._socket_state_lock:
                locally_closed = (error.errno == errno.EBADF and self.parent.fileno() == -1)
                locally_shutdown = (self._socket_shutdown.is_set() and error.errno in
                                    {errno.EPIPE, errno.ENOTCONN, errno.ESHUTDOWN})
                owned_shutdown = self._closing.is_set() and (locally_closed or locally_shutdown)
            if owned_shutdown:
                raise _OwnedSocketClosed() from error
            raise

    def _serve(self):
        try:
            sequence = 0
            while True:
                request = self._socket_io(receive)
                sequence += 1
                if request.get('version') != 1 or request.get('sequence') != sequence \
                        or request.get('operation') not in {'dispatch', 'network_delivery_ack', 'begin_user_turn', 'persisted_result_observation', 'native_child_acquire', 'native_child_retire'}:
                    raise ValueError('Invalid tool broker request')
                if request['operation'] in {'native_child_acquire', 'native_child_retire'}:
                    if (set(request) != ({'version','sequence','operation','binding','cleanup_deadline'}
                            if request['operation'] == 'native_child_retire' else {'version','sequence','operation','binding'}) or
                            getattr(self.worker, 'delegation_root_task_id', None) is None):
                        raise ValueError('Unopted or malformed broker native child event')
                    receipt = self.worker.native_child_event(
                        request['operation'].removeprefix('native_child_'), request['binding'],
                        **({'cleanup_deadline':request['cleanup_deadline']}
                           if request['operation'] == 'native_child_retire' else {}))
                    self._socket_io(send, dict(version=1, sequence=sequence,
                        operation=request['operation']+'_result', binding=request['binding'],
                        receipt=receipt))
                    continue
                if request['operation'] == 'persisted_result_observation':
                    from network_delivery_ack import content_digest
                    from persisted_result_observation import OwnedSpillCopies
                    if set(request) != {'version','sequence','operation','observation','raw_result_digest','guardrail_output','epoch'}:
                        raise ValueError('Malformed native persistence event')
                    observation = request['observation']
                    identity = observation.get('tool_call_id')
                    if (request['epoch'] != self.worker.persistence_epoch or identity not in self._dispatch_digests or
                            request['raw_result_digest'] != self._dispatch_digests[identity] or
                            content_digest(request['guardrail_output']) != observation.get('input_digest')):
                        raise ValueError('Persistence event differs from actual worker identity')
                    if self.filesystem_policy is None:
                        raise ValueError('Native spill requires owning filesystem policy')
                    if self.spill_copies is None:
                        workspace = self.filesystem_policy.workspace
                        self.spill_copies = OwnedSpillCopies(workspace.parent / 'cache/spillover', workspace,
                            self.worker.upstream / 'tools/tool_result_storage.py', self.worker.persistence_epoch)
                    registered = self.spill_copies.register(observation)
                    if (self.spill_publication is not None
                            and observation['tool_name'] in {'web_extract', 'web_search', 'read_file', 'execute_code', 'terminal'}):
                        self.spill_publication.publish_registered(registered, producer=observation['tool_name'])
                    self._socket_io(send, dict(version=1,sequence=sequence,
                        operation='persisted_result_observation_result', registered=True))
                    continue
                if request['operation'] == 'begin_user_turn':
                    if set(request) != {'version','sequence','operation','declaration'}:
                        raise ValueError('Malformed broker user turn event')
                    receipt=self.worker.begin_user_turn(request['declaration'])
                    self._socket_io(send,dict(version=1,sequence=sequence,
                        operation='begin_user_turn_result',receipt=receipt))
                    continue
                if request['operation'] == 'network_delivery_ack':
                    if self.deliveries is None:
                        raise ValueError('Unopted broker network delivery ACK')
                    self.deliveries.verify(request.get('acknowledgement'))
                    self.worker.acknowledge_network_delivery(request['acknowledgement'])
                    self._socket_io(send, dict(version=1, sequence=sequence, operation='network_delivery_ack_result', acknowledged=True))
                    continue
                if self.spill_publication is not None:
                    self.spill_publication.validate()
                original_spill = None
                invalidated_spill = None
                arguments = request['arguments']
                if (self.spill_copies is not None and request['name'] == 'read_file'
                        and arguments.get('path') in self.spill_copies.entries):
                    original_spill = arguments['path']
                    try:
                        mapped = self.spill_copies.before_read(original_spill)
                    except (ValueError, OSError):
                        # The actual worker independently refuses the original
                        # external path; no stale copied body is dispatched.
                        invalidated_spill = original_spill
                        original_spill = None
                    else:
                        arguments = dict(arguments, path=mapped)
                copy_identity = self.spill_copies.entries[original_spill]['copy'] if original_spill else None
                with (self.filesystem_policy.verified_owned_read(copy_identity) if copy_identity else nullcontext()):
                    denied = self.filesystem_policy.refusal(request['name'], arguments) if self.filesystem_policy else None
                if invalidated_spill is not None and denied is None:
                    raise ValueError('Invalidated spill unexpectedly has ordinary path authority')
                if denied is not None:
                    self.filesystem_refusal_receipts.append(dict(sequence=sequence,
                        name=request['name'], tool_call_id=request['tool_call_id'], code=denied['code']))
                    result = self.worker.refuse(request['name'], request['arguments'],
                        request['run_id'], request['tool_call_id'],
                        **({'native_child':request['native_child']} if 'native_child' in request else {}))
                    if invalidated_spill is not None:
                        self.worker.receipts[-1]['persisted_result_read_refusal'] = dict(
                            requested_native_path=invalidated_spill,
                            read_tool_call_id=request['tool_call_id'],
                            reason='registered_spill_identity_invalidated',
                            original_dispatcher_called=False, changed_bytes_delivered=False)
                else:
                    result = self.worker.call(request['name'], arguments,
                        request['run_id'], request['tool_call_id'],
                        dispatcher_context=request.get('dispatcher_context', {}),
                        **({'native_child':request['native_child']} if 'native_child' in request else {}),
                        **({'persisted_read':dict(copy_identity=copy_identity,
                            epoch=self.worker.persistence_epoch,
                            originating_tool_call_id=self.spill_copies.entries[original_spill]['tool_call_id'],
                            read_tool_call_id=request['tool_call_id'])} if copy_identity else {}))
                if self.spill_publication is not None:
                    # Never deliver a successful result after in-flight source
                    # invalidation. This is not transactional read revocation.
                    self.spill_publication.validate()
                if original_spill is not None:
                    projection = self.worker.receipts[-1].get('persisted_read_native_projection')
                    if projection is None:
                        raise ValueError('Mapped read lacks actual native source projection')
                    read_receipt = self.spill_copies.after_read(original_spill, arguments, result, request['tool_call_id'], projection)
                    self.worker.receipts[-1]['persisted_result_read_receipt'] = read_receipt
                from network_delivery_ack import content_digest
                self._dispatch_digests[request['tool_call_id']] = content_digest(result)
                if self.deliveries is not None:
                    self.deliveries.record_trusted(self.worker.receipts[-1]['network_delivery_receipt'])
                self._socket_io(send, dict(version=1, sequence=sequence,
                    operation='dispatch_result', name=request['name'],
                    tool_call_id=request['tool_call_id'], result=result,
                    native_persistence_epoch=getattr(self.worker, 'persistence_epoch', None),
                    **({'search_fault_receipts': (getattr(self.worker, 'receipts', None) or [{}])[-1]['search_fault_receipts']} if (getattr(self.worker, 'receipts', None) or [{}])[-1].get('search_fault_receipts') else {}),
                    **({'dispatcher_fault_receipts': (getattr(self.worker, 'receipts', None) or [{}])[-1]['dispatcher_fault_receipts']} if (getattr(self.worker, 'receipts', None) or [{}])[-1].get('dispatcher_fault_receipts') else {}),
                    **({'model_image_tool_receipts': (getattr(self.worker, 'receipts', None) or [{}])[-1]['model_image_tool_receipts']} if (getattr(self.worker, 'receipts', None) or [{}])[-1].get('model_image_tool_receipts') else {}),
                    **({'fixed_terminal_pdf_witness_receipts': (getattr(self.worker, 'receipts', None) or [{}])[-1]['fixed_terminal_pdf_witness_receipts']} if (getattr(self.worker, 'receipts', None) or [{}])[-1].get('fixed_terminal_pdf_witness_receipts') else {}),
                    **({'network_delivery_receipt': self.worker.receipts[-1]['network_delivery_receipt']} if self.deliveries else {})))
        except EOFError:
            pass
        except _OwnedSocketClosed:
            pass
        except Exception as error:
            self.failure = type(error).__name__
            self.parent.close()

    def close(self, *, deadline=None, retire_publication=True):
        acquired = (self._close_lock.acquire() if deadline is None else
                    self._close_lock.acquire(timeout=max(0, deadline-time.monotonic())))
        if not acquired:
            raise RuntimeError('Tool broker cleanup owner remains active')
        try:
            self._closing.set()
            self.child.close()
            with self._socket_state_lock:
                try:
                    self.parent.shutdown(socket.SHUT_RDWR)
                    self._socket_shutdown.set()
                except OSError:
                    pass
                self.parent.close()
            if not self._worker_closed:
                if deadline is None:
                    self.worker.close()
                else:
                    self.worker.close(deadline=deadline)
                self._worker_closed = True
            self.thread.join(timeout=10 if deadline is None else max(0,deadline-time.monotonic()))
            if self.thread.is_alive():
                raise RuntimeError('Tool broker did not settle within cleanup budget')
            if self.spill_publication is not None and not self.spill_publication.retired:
                if retire_publication:
                    self.spill_publication.retire()
                else:
                    self.spill_publication.close_handles()
        finally:
            self._close_lock.release()
