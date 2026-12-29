# SPDX-License-Identifier: MIT
"""Fresh opt-in v6. Native request ownership; no model/provider implementation."""
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass
import hashlib
import copy
import json
import math
import os
from pathlib import Path
import stat
import threading
import tempfile
import time
from types import SimpleNamespace

from protocol import atomic_json

TRANSPORT = 'structured_argument_fields_v6_owned_native_auxiliary'
ADAPTER = 'structured_argument_fields_v5_target_permission_context'
PHASES = frozenset(('main', 'compression', 'aux_ocr', 'aux_ui'))
_NATIVE_CLIENT = ContextVar('owned_original_native_client', default=None)


class OriginalOwnedCancellation(InterruptedError):
    """A latched native request cancellation, not a provider retry."""


class OriginalOwnedRetirementUnproven(BaseException):
    def __init__(self, owner, sequence, cause):
        self.owner, self.sequence, self.cause = owner, sequence, cause
        super().__init__('original_owned_retirement_unproven')


class OriginalOwnedQuarantine(BaseException):
    def __init__(self, owner, sequence, cause):
        self.owner, self.sequence, self.cause = owner, sequence, cause
        super().__init__('original_owned_protocol_quarantined')


@dataclass
class _Operation:
    sequence: int
    digest: str
    client: object
    phase: str
    cancelled: bool = False
    ack: dict | None = None
    ledger_sha256: str | None = None
    canonical_response: dict | None = None
    deadline_expired: bool = False
    request_deadline: float = 0


def _read_snapshot(path, bound):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, 'rb') as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise ValueError('owned_original_nonregular_sidecar')
        raw = stream.read(bound + 1)
    if len(raw) > bound:
        raise ValueError('owned_original_sidecar_bound')
    value = json.loads(raw.decode('utf-8'))
    if not isinstance(value, dict):
        raise ValueError('owned_original_sidecar_shape')
    return value, hashlib.sha256(raw).hexdigest()


def _publish_cancel(path, value):
    """Idempotent trusted actors; private temporary files avoid cross-process races."""
    if os.path.lexists(path):
        existing,_=_read_snapshot(path,65536)
        if existing!=value or type(existing.get('version')) is not int or type(existing.get('sequence')) is not int:
            raise ValueError('owned_original_foreign_cancel')
    descriptor,temporary=tempfile.mkstemp(prefix=path.name+'.',suffix='.tmp',dir=path.parent)
    try:
        with os.fdopen(descriptor,'w',encoding='utf-8') as stream:
            json.dump(value,stream,ensure_ascii=False)
            stream.flush();os.fsync(stream.fileno())
        if os.path.lexists(path):
            existing,_=_read_snapshot(path,65536)
            if existing!=value or type(existing.get('version')) is not int or type(existing.get('sequence')) is not int:
                raise ValueError('owned_original_foreign_cancel')
        os.replace(temporary,path)
    finally:
        if os.path.lexists(temporary): os.unlink(temporary)


class OwnedOriginalModelExchange:
    """One protected parent-writer ledger; no hostile-writer authentication."""
    owned_original_transport = True
    def __init__(self, directory, run_id, *, phases, deadline, timeout=300,
                 max_calls=24, retirement_timeout=5):
        if (not isinstance(run_id, str) or not run_id or
                type(max_calls) is not int or max_calls <= 0 or
                not isinstance(phases, (set, frozenset, list, tuple)) or
                any(not isinstance(phase, str) for phase in phases) or
                len(phases) != len(set(phases)) or 'main' not in phases or
                not set(phases) <= PHASES or
                any(type(value) not in (int, float) or not math.isfinite(value) or value <= 0
                    for value in (deadline, timeout, retirement_timeout))):
            raise ValueError('owned_original_declaration')
        self.directory, self.run_id = Path(directory), run_id
        self.phases = frozenset(phases)
        self.deadline, self.timeout = deadline, timeout
        self.max_calls, self.retirement_timeout = max_calls, retirement_timeout
        self.sequence = 0
        self.receipts, self.retirement_receipts = [], []
        self.model_lock = threading.RLock()
        self._state_lock = threading.RLock()
        self._operations, self._frames = {}, {}
        self._retiring = False
        self._native_after_ack = None
        self.quarantine = None

    def client(self, core, agent):
        return OwnedNativeRequestClient(self, core, agent)

    @contextmanager
    def invocation(self, client):
        from agent.interrupt_scope import _ACTIVE_SCOPE, InterruptScope
        from run_agent import AIAgent
        scope = _ACTIVE_SCOPE.get()
        if not isinstance(scope, InterruptScope) or not isinstance(client.agent, AIAgent):
            raise ValueError('owned_original_native_scope_required')
        with scope._lock:
            if client.agent not in scope._agents:
                raise ValueError('owned_original_untracked_native_agent')
        frame = threading.Event()
        with self._state_lock:
            if self._retiring or self.quarantine is not None:
                raise OriginalOwnedCancellation('owned_original_closed_owner')
            self._frames[frame] = client
        token = None
        started = False
        try:
            client.begin(scope)
            started = True
            token = _NATIVE_CLIENT.set(client)
            yield
        finally:
            if started:
                client.end()
            if token is not None:
                _NATIVE_CLIENT.reset(token)
            frame.set()
            with self._state_lock:
                self._frames.pop(frame, None)

    def _cancel(self, operation):
        with self._state_lock:
            if operation.ack is not None:
                return
            operation.cancelled = True
            stem = f'model-{operation.sequence:06d}'
            try:
                _publish_cancel(self.directory / f'{stem}.cancel.json', dict(
                    version=1, run_id=self.run_id, sequence=operation.sequence,
                    operation='model_cancel', request_sha256=operation.digest))
            except Exception as error:
                self.quarantine=error
                raise OriginalOwnedQuarantine(self,operation.sequence,error) from error

    def request(self, messages, tools, *, request_kind=None, max_tokens=None):
        client = _NATIVE_CLIENT.get()
        if not isinstance(client, OwnedNativeRequestClient) or client.exchange is not self:
            raise ValueError('owned_original_native_client_required')
        if (request_kind not in self.phases or
                (request_kind != 'main' and tools != []) or
                not isinstance(messages, list) or not isinstance(tools, list) or
                (max_tokens is not None and
                 (type(max_tokens) is not int or max_tokens <= 0))):
            raise ValueError('owned_original_request_contract')
        with self.model_lock:
            if self._retiring or self.quarantine is not None or client.cancelled():
                raise OriginalOwnedCancellation('owned_original_native_cancelled')
            if time.monotonic() >= self.deadline or self.sequence >= self.max_calls:
                raise RuntimeError('owned_original_shared_budget_exhausted')
            sequence = self.sequence + 1
            stem = f'model-{sequence:06d}'
            for suffix in ('request', 'request.json.tmp', 'cancel', 'retired', 'response'):
                name = f'{stem}.{suffix}' if suffix.endswith('.tmp') else f'{stem}.{suffix}.json'
                if os.path.lexists(self.directory / name):
                    raise ValueError('owned_original_stale_sidecar')
            envelope = dict(version=1, run_id=self.run_id, sequence=sequence,
                operation='model_request', payload=dict(messages=messages,
                    tools=tools, model_request_seq=sequence, run_id=self.run_id,
                    reasoner_transport=TRANSPORT, request_kind=request_kind,
                    max_tokens=max_tokens))
            raw = json.dumps(envelope, ensure_ascii=False).encode('utf-8')
            if len(raw) > 1048576:
                raise ValueError('owned_original_request_byte_bound')
            operation = _Operation(sequence, hashlib.sha256(raw).hexdigest(),
                                   client, request_kind)
            call_deadline = min(self.deadline, time.monotonic() + self.timeout)
            operation.request_deadline = call_deadline
            request_path = self.directory / f'{stem}.request.json'
            with self._state_lock:
                if self._retiring or client.cancelled():
                    raise OriginalOwnedCancellation('owned_original_native_cancelled')
                self.sequence = sequence
                self._operations[sequence] = operation
                try:
                    atomic_json(request_path, envelope)
                except Exception:
                    if not os.path.lexists(request_path):
                        self._operations.pop(sequence)
                        self.sequence -= 1
                    raise
            try:
                self._await_ack(operation, call_deadline)
                if operation.deadline_expired:
                    raise TimeoutError('owned_original_model_deadline')
                if operation.cancelled or client.cancelled():
                    raise OriginalOwnedCancellation('owned_original_native_cancelled')
                if operation.ack['failure'] is not None:
                    raise RuntimeError('owned_original_parent_refusal')
                response = self._response(operation)
                payload = response['payload']
                if client.cancelled():
                    raise OriginalOwnedCancellation('owned_original_native_cancelled')
                calls = payload.get('tool_calls', [])
                if (not isinstance(payload.get('content'), str) or
                        not isinstance(calls, list) or len(calls) > 32 or
                        any(not isinstance(call, dict) or
                            not isinstance(call.get('name'), str) or
                            not isinstance(call.get('arguments_json'), str)
                            for call in calls)):
                    raise ValueError('owned_original_reply_shape')
                # Malformed JSON remains the original native parser's input.
                self.receipts.append(dict(sequence=sequence,
                    tool_call_count=len(calls), usage=payload.get('usage'),
                    request_kind=request_kind, request_sha256=operation.digest,
                    canonical_ledger_sha256=operation.ledger_sha256))
                if self._native_after_ack is not None:
                    transformed = self._native_after_ack(operation, copy.deepcopy(payload), copy.deepcopy(envelope))
                    if (not isinstance(transformed, dict) or set(transformed) != set(payload) or
                            not isinstance(transformed.get('content'), str) or
                            any(transformed[key] != payload[key] for key in payload if key != 'content')):
                        raise ValueError('owned_original_callback_content_only')
                    payload = transformed
                return payload
            except (OriginalOwnedCancellation, OriginalOwnedRetirementUnproven):
                raise
            except Exception as error:
                if operation.ack is None:
                    self._cancel(operation)
                    self.quarantine = error
                    raise OriginalOwnedQuarantine(self, sequence, error) from error
                raise
            finally:
                if operation.ack is not None:
                    with self._state_lock:
                        self._operations.pop(sequence, None)

    def _await_ack(self, operation, deadline, *, retirement_deadline=None):
        if operation.ack is not None:
            return
        path = self.directory / f'model-{operation.sequence:06d}.retired.json'
        while True:
            available = path.exists()
            expired = time.monotonic() >= deadline
            if operation.client.cancelled() or self._retiring or expired:
                operation.deadline_expired = operation.deadline_expired or expired
                self._cancel(operation)
                retirement_deadline = retirement_deadline or time.monotonic() + self.retirement_timeout
            if available:
                break
            if retirement_deadline is not None and time.monotonic() >= retirement_deadline:
                raise OriginalOwnedRetirementUnproven(self, operation.sequence, 'ack_missing')
            time.sleep(.01)
        try:
            ack, _ = _read_snapshot(path, 65536)
            self._validate_canonical(operation, ack)
        except Exception as error:
            self._cancel(operation)
            self.quarantine = error
            raise OriginalOwnedQuarantine(self, operation.sequence, error) from error
        with self._state_lock:
            if operation.ack is None:
                operation.ack = ack
                self.retirement_receipts.append(dict(**ack, request_kind=operation.phase,
                    canonical_ledger_sha256=operation.ledger_sha256,
                    native_client_cancel_latched=operation.client.closed.is_set(),
                    native_scope_cancel_latched=operation.client.scope.reason is not None))

    def _validate_canonical(self, operation, ack):
        keys = {'version', 'run_id', 'sequence', 'operation', 'request_sha256',
                'transport', 'retirement_state', 'direct_child_reaped', 'owned_pid',
                'returncode', 'failure', 'descendant_retirement', 'inference_adapter_transport'}
        reaped = ack.get('retirement_state') == 'direct_child_reaped'
        if (set(ack) != keys or type(ack['version']) is not int or ack['version'] != 1 or
                type(ack['sequence']) is not int or ack['sequence'] != operation.sequence or
                ack['run_id'] != self.run_id or ack['operation'] != 'model_retired' or
                ack['request_sha256'] != operation.digest or ack['transport'] != TRANSPORT or
                type(ack['direct_child_reaped']) is not bool or ack['direct_child_reaped'] != reaped or
                ack['descendant_retirement'] != 'not_credited_by_this_ack' or
                ack['inference_adapter_transport'] not in (None, ADAPTER) or
                (ack['failure'] is not None and
                 (not isinstance(ack['failure'], str) or not ack['failure'] or len(ack['failure']) > 256)) or
                (reaped and (type(ack['owned_pid']) is not int or ack['owned_pid'] <= 1 or
                             type(ack['returncode']) is not int)) or
                (not reaped and (ack['retirement_state'] != 'no_child_started' or
                 ack['owned_pid'] is not None or ack['returncode'] is not None or
                 not isinstance(ack['failure'], str)))):
            raise ValueError('owned_original_ack_identity')
        ledger, digest = _read_snapshot(self.directory / 'reasoner-ledger.json', 8 * 1024 * 1024)
        calls = ledger.get('calls')
        if (ledger.get('run_id') != self.run_id or ledger.get('transport') != TRANSPORT or
                ledger.get('owned_phases') != sorted(self.phases) or
                not isinstance(calls, list) or len(calls) < operation.sequence):
            raise ValueError('owned_original_canonical_ledger')
        entry = calls[operation.sequence - 1]
        if (not isinstance(entry, dict) or type(entry.get('sequence')) is not int or
                entry['sequence'] != operation.sequence or entry.get('owned_state') != 'settled' or
                entry.get('request_sha256') != operation.digest or
                entry.get('retirement_ack') != ack or entry.get('failure') != ack['failure'] or
                entry.get('retirement_ack_sha256') != hashlib.sha256(
                    json.dumps(entry['retirement_ack'], ensure_ascii=False).encode()).hexdigest() or
                entry.get('usage_status') not in ('measured', 'no_child_started', 'unknown_after_retirement')):
            raise ValueError('owned_original_canonical_entry')
        response = entry.get('response')
        if ack['failure'] == 'own_model_cancelled':
            if response is not None:
                raise ValueError('owned_original_cancel_response')
        elif not isinstance(response, dict):
            raise ValueError('owned_original_canonical_response')
        operation.ledger_sha256 = digest
        operation.canonical_response = response

    def _response(self, operation):
        path = self.directory / f'model-{operation.sequence:06d}.response.json'
        deadline = operation.request_deadline
        while not path.exists():
            if operation.client.cancelled():
                raise OriginalOwnedCancellation('owned_original_native_cancelled')
            if time.monotonic() >= deadline:
                raise TimeoutError('owned_original_response_projection_deadline')
            time.sleep(.01)
        if time.monotonic() >= deadline:
            raise TimeoutError('owned_original_response_projection_deadline')
        response, _ = _read_snapshot(path, 1048576)
        if (response != operation.canonical_response or set(response) !=
                {'version', 'run_id', 'sequence', 'operation', 'payload'} or
                type(response['version']) is not int or response['version'] != 1 or
                type(response['sequence']) is not int or response['sequence'] != operation.sequence or
                response['run_id'] != self.run_id or response['operation'] != 'model_response' or
                not isinstance(response['payload'], dict)):
            raise ValueError('owned_original_response_projection')
        return response

    def retire(self):
        """Rejoin retained operations; no new model request or terminal write."""
        self._retiring = True
        with self._state_lock:
            operations, frames = list(self._operations.values()), list(self._frames.items())
        for _, client in frames:
            client.cancel()
        for operation in operations:
            self._cancel(operation)
        deadline = time.monotonic() + self.retirement_timeout
        for operation in operations:
            if self.quarantine is not None:
                raise OriginalOwnedQuarantine(self, operation.sequence, self.quarantine)
            if operation.ack is None:
                self._await_ack(operation, deadline, retirement_deadline=deadline)
            with self._state_lock:
                self._operations.pop(operation.sequence, None)
        for frame, _ in frames:
            if not frame.wait(max(0, deadline - time.monotonic())):
                raise OriginalOwnedRetirementUnproven(self, self.sequence, 'native_frame_pending')


class OwnedNativeRequestClient:
    """Native SDK cancel/close hook, latched for this actual request client."""
    def __init__(self, exchange, core, agent):
        self.exchange, self.core, self.agent = exchange, core, agent
        self.chat = SimpleNamespace(completions=self)
        self.closed = threading.Event()
        self.scope = None
        self._in_use = False
        self._invocation_cancelled = False
        self._lock = threading.Lock()

    def __getattr__(self, name):
        return getattr(self.core, name)

    def begin(self, scope):
        with self._lock:
            if self._in_use or self.closed.is_set():
                raise OriginalOwnedCancellation('owned_original_client_closed')
            self._in_use, self.scope = True, scope
            self._invocation_cancelled = False

    def end(self):
        with self._lock:
            self._in_use = False

    def cancelled(self):
        with self._lock:
            from original_compression_seam import MODEL_PHASE
            hard = getattr(self.agent, '_hard_interrupt_requested', None)
            interrupted = self.agent.is_interrupted
            if MODEL_PHASE.get() == 'compression':
                interrupted = hard is not None and hard.is_set()
            if (self.closed.is_set() or (self.scope is not None and self.scope.reason is not None)
                    or interrupted):
                self._invocation_cancelled = True
            return self._invocation_cancelled

    def cancel(self):
        self.closed.set()

    def close(self):
        self.cancel()

    def with_options(self, **kwargs):
        return self

    def is_closed(self):
        return self.closed.is_set()

    def create(self, **kwargs):
        with self.exchange.invocation(self):
            result = self.core.create(**kwargs)
            if self.cancelled():
                raise OriginalOwnedCancellation('owned_original_native_cancelled')
            return result


def install_owned_compression_client(core):
    """Wrap the already guarded native auxiliary constructor, not its methods."""
    from agent import auxiliary_client
    guarded = auxiliary_client._create_openai_client
    def constructor(*args, **kwargs):
        actual = guarded(*args, **kwargs)
        if actual is not core:
            raise ValueError('owned_original_auxiliary_core_identity')
        return core.exchange.client(core, core.agent)
    auxiliary_client._create_openai_client = constructor


def validate_owned_declaration(qualification):
    """Absent v6 is legacy; a v6 declaration is explicit and bounded."""
    qualification = qualification or {}
    if not isinstance(qualification, dict):
        raise ValueError('owned_original_qualification_shape')
    if qualification.get('reasoner_transport') != TRANSPORT:
        if 'reasoner_phases' in qualification:
            raise ValueError('owned_original_phases_without_v6')
        return None
    phases=qualification.get('reasoner_phases')
    if (not isinstance(phases,list) or not phases or
            any(not isinstance(phase,str) for phase in phases) or
            len(set(phases))!=len(phases) or 'main' not in phases or not set(phases)<=PHASES):
        raise ValueError('owned_original_declared_phases')
    return phases


def retire_launcher_requests(directory, run_id, phases, *, max_calls, deadline, cancel_only=False):
    """Parent-owned deadline join after isolated native publication is stopped.

    This proves canonical parent direct-child settlement, not native graceful exit.
    """
    directory=Path(directory)
    owner=OwnedOriginalModelExchange(directory,run_id,phases=phases,
        deadline=max(deadline,time.monotonic()+.001),max_calls=max_calls)
    requests=sorted(directory.glob('model-*.request.json'))
    if len(requests)>max_calls:
        raise ValueError('owned_original_launcher_request_count')
    operations=[]
    for sequence,path in enumerate(requests,1):
        request,digest=_read_snapshot(path,1048576)
        if (path.name!=f'model-{sequence:06d}.request.json' or set(request)!=
                {'version','run_id','sequence','operation','payload'} or
                type(request['version']) is not int or request['version']!=1 or
                type(request['sequence']) is not int or request['sequence']!=sequence or
                request['run_id']!=run_id or request['operation']!='model_request' or
                not isinstance(request['payload'],dict) or
                request['payload'].get('reasoner_transport')!=TRANSPORT or
                request['payload'].get('request_kind') not in phases):
            raise ValueError('owned_original_launcher_request_identity')
        operation=_Operation(sequence,digest,None,request['payload']['request_kind'])
        if not (directory/f'model-{sequence:06d}.retired.json').exists():
            owner._cancel(operation)
        operations.append(operation)
    if cancel_only:
        return []
    receipts=[]
    for operation in operations:
        path=directory/f'model-{operation.sequence:06d}.retired.json'
        while not path.exists():
            if time.monotonic()>=deadline:
                raise OriginalOwnedRetirementUnproven(owner,operation.sequence,'launcher_ack_missing')
            time.sleep(.01)
        ack,_=_read_snapshot(path,65536)
        owner._validate_canonical(operation,ack)
        receipts.append(dict(**ack,canonical_ledger_sha256=operation.ledger_sha256))
    return receipts
