# SPDX-License-Identifier: MIT
"""Opt-in evaluator adapter; native Hermes classes/loops remain authoritative.

Does not advertise delegation or change the filesystem guard. Installation is
process-local and requires explicit reviewed bindings. Thread settlement is a
component receipt, not a claim that native SQLite/process owners are retired.
"""
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass, field, replace
from functools import wraps
import inspect
import copy
import hashlib
import json
import os
import errno
import threading
import time

_ROUTE = dict(model='gpt-6.1-sol', provider='custom',
              base_url='https://evaluation.invalid/v1',
              api_key='evaluation-no-credential', api_mode='chat_completions')
_BUILD = ContextVar('evaluation_owned_child_build', default=None)
_BATCH = ContextVar('evaluation_owned_delegate_batch', default=None)
_AGENT = ContextVar('evaluation_owned_delegate_agent', default=None)


class DelegationRefusal(BaseException):
    """Escape native broad Exception retry/fabricated-summary handlers."""


class DelegationUnsettled(DelegationRefusal):
    pass


class DelegationFailureGroup(BaseExceptionGroup):
    """Known adapter ownership failures; preserves all primary/cleanup causes."""


@dataclass(eq=False)
class ChildOwner:
    parent: object
    call_id: str
    index: int
    agent: object = None
    core: object = None
    clients: list = field(default_factory=list)
    active_turns: int = 0
    turn_seen: bool = False
    close_returned: bool = False
    constructed: bool = False
    failed: bool = False
    session_id: str = ''
    task_ids: set = field(default_factory=set)
    current_task_id: str = ''
    databases: list = field(default_factory=list)
    worker_binding: dict = None
    worker_retirement: dict = None
    native_result: dict = None


class NativeDelegationOwner:
    def __init__(self, root, root_core, core_factory, *, cleanup_seconds=5):
        if (type(cleanup_seconds) not in (int, float) or
                not 0 < cleanup_seconds <= 5 or
                not getattr(root_core.exchange, 'owned_original_transport', False)):
            raise ValueError('delegation_owner_contract')
        self.root, self.root_core = root, root_core
        self.exchange, self.budget = root_core.exchange, root_core.model_budget
        self.core_factory, self.cleanup_seconds = core_factory, cleanup_seconds
        self.lock = threading.RLock()
        self.children, self.pools, self.handles = [], [], []
        self.close_workers = []
        self.receipts, self.patches = [], []
        self.model_attribution = []
        self.parent_task_ids = {}
        self.worker_dispatcher = None
        self.database_baselines = {}
        self.database_receipts = {}
        self.child_conflict = None
        self.cleanup_deadline = None
        self.retiring = False
        self.quarantined = False
        self.root_core.agent = root
        self.root_core._model_lock = self.exchange.model_lock

    def close_root_database(self):
        """Final root release is distinct from acknowledged child reference releases."""
        db = getattr(self.root, '_session_db', None)
        if db is None and not getattr(self.root, '_owns_session_db', False):
            return dict(root_database_acquired=False)
        if db is None or not getattr(self.root, '_owns_session_db', False):
            raise DelegationUnsettled('delegation_root_database_owner_unproven')
        if self.cleanup_deadline is None or self.cleanup_deadline <= time.monotonic():
            raise DelegationUnsettled('delegation_root_close_deadline_exhausted')
        errors = []
        def close():
            try:
                self.root.close()
            except BaseException as error:
                errors.append(error)
        worker = threading.Thread(target=close, daemon=True, name='owned-delegation-root-close')
        self.close_workers.append(worker)
        worker.start()
        worker.join(timeout=max(0, (self.cleanup_deadline or time.monotonic()) - time.monotonic()))
        if worker.is_alive():
            self.quarantined = True
            raise DelegationUnsettled('delegation_root_close_worker_retained')
        if errors:
            raise DelegationFailureGroup('delegation_root_close_failed', errors)
        writer = getattr(db, '_token_writer_thread', None)
        if (getattr(db, '_conn', object()) is not None or
                getattr(db, '_read_conns_closed', False) is not True or
                (writer is not None and writer.is_alive())):
            self.quarantined = True
            raise DelegationUnsettled('delegation_root_physical_database_retirement_unproven')
        return dict(root_database_connection_closed=True, root_token_writer_retired=True,
                    root_close_worker_retired=True)

    def retire_exchange(self):
        """Keep SDK settlement inside the same known cleanup window, retaining its worker on refusal."""
        if self.cleanup_deadline is None or self.cleanup_deadline <= time.monotonic():
            raise DelegationUnsettled('delegation_exchange_cleanup_deadline_exhausted')
        errors = []
        def retire():
            try:
                self.exchange.retire()
            except BaseException as error:
                errors.append(error)
        worker = threading.Thread(target=retire, daemon=True, name='owned-delegation-exchange-retirement')
        self.close_workers.append(worker)
        worker.start()
        worker.join(timeout=max(0, self.cleanup_deadline - time.monotonic()))
        if worker.is_alive():
            self.quarantined = True
            raise DelegationUnsettled('delegation_exchange_retirement_worker_retained')
        if errors:
            raise DelegationFailureGroup('delegation_exchange_retirement_failure', errors)

    def require_open(self):
        if self.retiring or self.quarantined or self.budget.remaining() <= 0:
            raise DelegationRefusal('delegation_owner_closed_or_deadline')

    def owner_for(self, agent):
        with self.lock:
            return next((row for row in self.children if row.agent is agent), None)

    @contextmanager
    def batch(self, parent, call_id, *, parent_task_id=None):
        if parent is not self.root or not isinstance(call_id, str) or not call_id:
            raise DelegationRefusal('delegation_parent_or_call_identity')
        with self.lock:
            self.require_open()
        if parent_task_id is not None:
            if not isinstance(parent_task_id, str) or not parent_task_id:
                raise DelegationRefusal('delegation_parent_task_identity')
            self.parent_task_ids[call_id] = parent_task_id
        token = _BATCH.set((self, parent, call_id))
        try:
            yield
        finally:
            _BATCH.reset(token)

    @contextmanager
    def acquisition(self, parent, call_id, index):
        if (_BATCH.get() != (self, parent, call_id) or
                type(index) is not int or not 0 <= index < 3):
            raise DelegationRefusal('delegation_child_acquisition_identity')
        with self.lock:
            self.require_open()
            if any(row.call_id == call_id and row.index == index for row in self.children):
                raise DelegationRefusal('delegation_duplicate_child_identity')
            row = ChildOwner(parent, call_id, index)
            self.children.append(row)  # BEFORE constructor/factory resource acquisition.
        token = _BUILD.set((self, row))
        try:
            yield row
        except BaseException:
            row.failed = True
            raise
        finally:
            _BUILD.reset(token)

    def bind_initializing_agent(self, agent, kwargs):
        state = _BUILD.get()
        if not state or state[0] is not self:
            raise DelegationRefusal('delegation_unregistered_constructor')
        row = state[1]
        if row.agent is not None and row.agent is not agent:
            raise DelegationRefusal('delegation_constructor_identity')
        if any(kwargs.get(key) != value for key, value in _ROUTE.items()):
            raise DelegationRefusal('delegation_unapproved_constructor_route')
        parent_tools = getattr(self.root, 'enabled_toolsets', None)
        child_tools = kwargs.get('enabled_toolsets')
        if (not isinstance(parent_tools, (tuple, list)) or
                not isinstance(child_tools, (tuple, list)) or
                not set(child_tools) <= set(parent_tools) or
                any(name in child_tools for name in ('delegation', 'delegate_task'))):
            raise DelegationRefusal('delegation_child_surface_not_inherited_leaf')
        if (kwargs.get('platform') != 'subagent' or not kwargs.get('side_agent') or
                not kwargs.get('skip_context_files') or not kwargs.get('skip_memory') or
                kwargs.get('clarify_callback') is not None or kwargs.get('fallback_model') or
                kwargs.get('credential_pool') is not None or kwargs.get('acp_command') or
                kwargs.get('command') or
                kwargs.get('requested_provider') not in (None, 'custom')):
            raise DelegationRefusal('delegation_unapproved_constructor_authority')
        with self.lock:
            self.require_open()
            row.agent = agent
            row.core = self.core_factory(self.exchange, self.root_core.filesystem_policy,
                                         model_budget=self.budget)
            if (row.core.exchange is not self.exchange or
                    row.core.model_budget is not self.budget):
                raise DelegationRefusal('delegation_forked_budget')
            row.core.agent = agent
            row.core._model_lock = self.exchange.model_lock
        return row

    def client(self, agent, client_kwargs):
        with self.lock:
            self.require_open()
            row = self.owner_for(agent)
            core = self.root_core if agent is self.root else row.core if row else None
            if core is None or core.agent is not agent:
                raise DelegationRefusal('delegation_unknown_client_agent')
            if (client_kwargs.get('api_key') != _ROUTE['api_key'] or
                    client_kwargs.get('base_url') != _ROUTE['base_url']):
                raise DelegationRefusal('delegation_unapproved_client_route')
            client = self.exchange.client(core, agent)
            if row:
                row.clients.append(client)
            return client  # Always the EXISTING owned native request client.

    @contextmanager
    def turn(self, agent, task_id):
        row = self.owner_for(agent)
        if row is None or not row.constructed or not isinstance(task_id, str) or not task_id:
            raise DelegationRefusal('delegation_turn_identity')
        with self.lock:
            self.require_open()
            if row.active_turns:
                raise DelegationRefusal('delegation_overlapping_same_child_turn')
            row.active_turns += 1
            row.current_task_id = task_id
            row.turn_seen = True
            row.task_ids.add(task_id)
            row.session_id = str(getattr(agent, 'session_id', '') or '')
            if not row.session_id:
                row.active_turns -= 1
                raise DelegationRefusal('delegation_session_identity')
            agent.run_budget_seconds = self.budget.remaining()
        token = _AGENT.set((self, agent))
        try:
            self.enter_worker(row)
            yield row
        finally:
            _AGENT.reset(token)
            with self.lock:
                row.active_turns -= 1
                row.current_task_id = ''

    def current_child_binding(self):
        state = _AGENT.get()
        row = self.owner_for(state[1]) if state and state[0] is self else None
        return dict(row.worker_binding) if row and row.worker_binding else None

    def enter_worker(self, row):
        if self.worker_dispatcher is None:
            return  # Pure component tests; never a native integration admission.
        binding = dict(parent_session_id=str(self.root.session_id),
                       parent_task_id=self.parent_task_ids[row.call_id],
                       parent_delegate_call_id=row.call_id, child_index=row.index,
                       child_session_id=row.session_id, child_task_id=row.current_task_id)
        validate_child_binding(binding, str(self.root.session_id))
        row.worker_binding = binding  # BEFORE RPC acquisition; retain on failure.
        receipt = self.worker_dispatcher.native_child_event('acquire', binding)
        if receipt.get('binding') != binding or receipt.get('event') != 'acquired':
            raise DelegationRefusal('delegation_worker_acquisition_unproven')

    def validate_native_retirement(self, call_id=None):
        if self.worker_dispatcher is None:
            raise DelegationUnsettled('delegation_native_worker_probe_missing')
        from tools import terminal_tool
        errors = []
        database_receipts = {}
        database_bindings = {}
        seen_bindings = set()
        rows = [row for row in self.children if call_id is None or row.call_id == call_id]
        for row in rows:
            if row.active_turns or not row.close_returned:
                errors.append(DelegationUnsettled('delegation_parent_child_close_unproven'))
                continue
            try:
                if row.worker_binding is not None and row.worker_retirement is None:
                    receipt = self.worker_dispatcher.native_child_event('retire', row.worker_binding,
                        cleanup_deadline=self.cleanup_deadline)
                    if (receipt.get('binding') != row.worker_binding or
                            receipt.get('event') != 'retired' or
                            receipt.get('native_resources_retired') is not True):
                        raise DelegationUnsettled('delegation_worker_retirement_unproven')
                    row.worker_retirement = receipt
                for task_id in row.task_ids:
                    terminal_tool.clear_task_env_overrides(task_id)
                    with terminal_tool._container_alias_lock:
                        if task_id in terminal_tool._container_aliases:
                            raise DelegationUnsettled('delegation_parent_alias_pending')
            except BaseException as error:
                errors.append(error)
        for row in rows:
            if not row.databases:
                continue
            try:
                binding = validate_child_binding(row.worker_binding, str(self.root.session_id))
                if (binding['parent_task_id'] != self.parent_task_ids.get(row.call_id) or
                        binding['parent_delegate_call_id'] != row.call_id or
                        binding['child_index'] != row.index or
                        binding['child_session_id'] != row.session_id or
                        binding['child_task_id'] not in row.task_ids or
                        not isinstance(row.worker_retirement, dict) or
                        row.worker_retirement.get('binding') != binding or
                        row.worker_retirement.get('native_resources_retired') is not True):
                    raise DelegationUnsettled('delegation_database_binding_unproven')
                identity = (binding['child_session_id'], binding['child_task_id'])
                if identity in seen_bindings:
                    raise DelegationUnsettled('delegation_database_binding_duplicate')
                seen_bindings.add(identity)
                database_bindings[id(row)] = binding
            except BaseException as error:
                errors.append(error)
        for db, baseline, registry in self.database_baselines.values():
            try:
                current = database_reference_count(registry, db)
                if current != baseline:
                    raise DelegationUnsettled('delegation_native_database_reference_unsettled')
                for row in rows:
                    references = [record for record in row.databases if record['db'] is db]
                    if not references:
                        continue
                    if id(row) not in database_bindings:
                        continue  # Binding failure is already retained; emit no receipt.
                    released = sum(record['release_returned'] is True for record in references)
                    if released != len(references):
                        raise DelegationUnsettled('delegation_database_reference_pending')
                    database_receipts[(row.call_id, row.index, id(db))] = dict(
                        parent_delegate_call_id=row.call_id, child_index=row.index,
                        child_session_id=row.session_id,
                        child_task_id=database_bindings[id(row)]['child_task_id'],
                        acquired_references=len(references), acknowledged_releases=released,
                        expected_root_reference_count=baseline,
                        observed_registry_reference_count=current,
                        registry_baseline_restored=True, physical_database_shutdown=False,
                        orphan_releases=[dict(record['orphan_release_receipt']) for record in references
                                         if 'orphan_release_receipt' in record])
            except BaseException as error:
                errors.append(error)
        if errors:
            self.quarantined = True
            raise DelegationFailureGroup('delegation_native_resources_unproven', errors)
        self.database_receipts.update(database_receipts)

    def current_core(self):
        build = _BUILD.get()
        if build and build[0] is self and build[1].core is not None:
            return build[1].core  # Native initialization metadata probe only;
                                 # request invocation still requires actual tracked turn.
        state = _AGENT.get()
        agent = state[1] if state and state[0] is self else None
        if agent is self.root:
            return self.root_core
        row = self.owner_for(agent)
        if row is None or not row.active_turns:
            raise DelegationRefusal('delegation_auxiliary_outside_native_turn')
        return row.core

    def register_pool(self, pool):
        if _BATCH.get() and _BATCH.get()[0] is self:
            with self.lock:
                self.require_open()
                self.pools.append(pool)

    def register_handle(self, handle):
        state = _AGENT.get()
        batch = _BATCH.get()
        if ((state and state[0] is self and state[1] is not self.root) or
                (batch and batch[0] is self)):
            with self.lock:
                self.handles.append(handle)

    def cancel(self):
        with self.lock:
            self.retiring = True
            rows = list(self.children)
        failures = []
        for row in rows:
            for client in row.clients:
                client.cancel()
            if row.agent is not None:
                try:
                    row.agent.interrupt(hard_cancel=True,
                                        tool_reason='evaluation_delegation_retirement')
                except BaseException as error:
                    failures.append(error)
        if failures:
            self.quarantined = True
            raise DelegationFailureGroup('delegation_cancel_failure', failures)

    def settle(self, *, abnormal=False, seal=True):
        """Bounded known thread/client fence. Native resource probes still required."""
        with self.lock:
            if seal or abnormal:
                self.retiring = True
        if self.cleanup_deadline is None or not self.quarantined:
            self.cleanup_deadline = time.monotonic() + self.cleanup_seconds
        deadline = self.cleanup_deadline
        errors = []
        if abnormal:
            try:
                self.cancel()
            except BaseException as error:
                errors.append(error)
        for pool in self.pools:
            try:
                pool.shutdown(wait=False, cancel_futures=True)
                for thread in list(pool._threads):
                    if thread is threading.current_thread():
                        raise DelegationUnsettled('delegation_settlement_on_owned_worker')
                    thread.join(max(0, deadline - time.monotonic()))
                    if thread.is_alive():
                        raise DelegationUnsettled('delegation_native_worker_pending')
            except BaseException as error:
                errors.append(error)
        for handle in self.handles:
            try:
                handle.cancel(wait=max(0, deadline - time.monotonic()))
                runner = handle._runner
                if runner is not None and runner.is_alive():
                    raise DelegationUnsettled('delegation_periodic_callback_pending')
            except BaseException as error:
                errors.append(error)
        workers_pending = any(isinstance(error, DelegationUnsettled) for error in errors)
        for row in self.children:
            if row.active_turns or workers_pending:
                errors.append(DelegationUnsettled('delegation_native_turn_pending'))
                continue  # Never close SQLite underneath a live native writer.
            if row.agent is not None and not row.close_returned:
                if time.monotonic() >= deadline:
                    errors.append(DelegationUnsettled('delegation_close_budget_exhausted'))
                    continue
                failures = []
                def close_owned(target=row, secondary=failures):
                    try:
                        target.agent.close()
                        target.close_returned = True
                    except BaseException as error:
                        secondary.append(error)
                worker = threading.Thread(target=close_owned, daemon=True,
                                          name='evaluation-owned-child-close')
                self.close_workers.append(worker)
                try:
                    worker.start()
                    worker.join(max(0, deadline - time.monotonic()))
                    if worker.is_alive():
                        errors.append(DelegationUnsettled('delegation_child_close_pending'))
                    else:
                        errors.extend(failures)
                except BaseException as error:
                    errors.append(error)
            for client in row.clients:
                client.close()
            for record in row.databases:
                if (not record['release_returned'] and
                        record.get('constructor_received') is False and row.close_returned and
                        not row.active_turns and not workers_pending):
                    try:
                        self.release_orphan_database(row, record, deadline)
                    except BaseException as error:
                        errors.append(error)
            if any(not record['release_returned'] for record in row.databases):
                errors.append(DelegationUnsettled('delegation_database_reference_pending'))
        if errors:
            self.quarantined = True
            raise DelegationFailureGroup('delegation_retirement_unproven', errors)
        receipt = dict(component='native_child_thread_and_client_fence',
                       children=len(self.children), pools=len(self.pools),
                       handles=len(self.handles), native_resource_retirement=False,
                       requires_native_sql_kernel_process_probes=True)
        self.receipts.append(receipt)
        return receipt

    def release_orphan_database(self, row, record, deadline):
        """Release one exact acquired lease never delivered to the native child."""
        if (not any(item is record for item in row.databases) or
                record.get('constructor_received') is not False or
                record['release_returned'] or record.get('release_attempted') is not False or
                not row.close_returned or row.active_turns or
                not callable(record.get('release_native')) or time.monotonic() >= deadline):
            raise DelegationUnsettled('delegation_orphan_database_release_unproven')
        db = record['db']
        captured = self.database_baselines.get(id(db))
        if captured is None or captured[0] is not db:
            raise DelegationUnsettled('delegation_orphan_database_identity')
        registry = captured[2]
        before = database_reference_count(registry, db)
        if before <= captured[1]:
            raise DelegationUnsettled('delegation_orphan_database_reference_missing')
        record['release_attempted'] = True  # Failure is retained; never blindly retry.
        failures = []
        def release_exact():
            try:
                record['release_native'](db)
                after = database_reference_count(registry, db)
                if after != before - 1:
                    raise DelegationUnsettled('delegation_orphan_database_count_changed')
                record['orphan_release_receipt'] = dict(reference_count_before=before,
                    reference_count_after=after, never_delivered=True, child_close_returned=True)
                record['release_returned'] = True
            except BaseException as error:
                failures.append(error)
        worker = threading.Thread(target=release_exact, daemon=True,
                                  name='evaluation-owned-orphan-database-release')
        self.close_workers.append(worker)
        worker.start()
        worker.join(max(0, deadline - time.monotonic()))
        if worker.is_alive():
            raise DelegationUnsettled('delegation_orphan_database_release_pending')
        if failures:
            raise DelegationFailureGroup('delegation_orphan_database_release_failed', failures)

    def patch(self, target, name, replacement):
        previous = getattr(target, name)
        self.patches.append((target, name, previous, replacement))
        setattr(target, name, replacement)
        return previous

    def uninstall(self):
        if self.children and not self.retiring:
            raise DelegationRefusal('delegation_uninstall_before_settlement')
        if self.quarantined:
            raise DelegationUnsettled('delegation_uninstall_quarantined')
        for target, name, previous, replacement in self.patches:
            if getattr(target, name) is not replacement:
                raise DelegationRefusal('delegation_foreign_hook_replacement')
        for target, name, previous, replacement in reversed(self.patches):
            setattr(target, name, previous)
        self.patches.clear()


def install_native_bindings(owner, *, agent_class, delegate, executor, daemon,
                            scheduler, state_registry, observe_result, profile,
                            validate_native_retirement, is_single_query_session):
    """Bindings are actual pinned modules supplied by contained bootstrap.

    Pure tests exercise adapter primitives separately. No modules are imported or
    provider constructors called here. Native invocation remains GO-held.
    """
    from original_compression_seam import declared_profile
    limits = declared_profile(profile)
    if not callable(is_single_query_session) or not is_single_query_session():
        raise DelegationRefusal('delegation_requires_native_finite_consumer')
    if not callable(validate_native_retirement):
        raise DelegationRefusal('delegation_native_resource_probe_required')
    if limits is None:
        raise DelegationRefusal('delegation_missing_fixed_profile')
    init, run = agent_class.__init__, agent_class.run_conversation
    close = agent_class.close
    build = delegate._build_child_agent
    build_sig, init_sig = inspect.signature(build), inspect.signature(init)
    resolve = executor._resolve_sequential_dispatch
    pool_type, schedule = daemon.DaemonThreadPoolExecutor, scheduler.schedule
    append = agent_class._append_guardrail_observation
    acquire_db, release_db = state_registry.acquire, state_registry.release_or_close
    credentials = delegate._resolve_delegation_credentials

    @wraps(init)
    def child_init(agent, *args, **kwargs):
        state = _BUILD.get()
        if state is None or state[0] is not owner:
            raise DelegationRefusal('delegation_unregistered_constructor')
        bound = init_sig.bind(agent, *args, **kwargs)
        bound.apply_defaults()
        values = dict(bound.arguments)
        values.update(values.pop('kwargs', {}))
        row = owner.bind_initializing_agent(agent, values)
        for record in row.databases:
            if values.get('session_db') is record['db']:
                record['constructor_received'] = True
        kwargs = dict(kwargs)
        kwargs.update(max_tokens=limits['max_output_tokens'],
                      skip_background_review=True, load_soul_identity=False)
        init(agent, *args, **kwargs)
        row.constructed = True

    def factory(agent, client_kwargs, *, reason, shared):
        return owner.client(agent, client_kwargs)

    @wraps(build)
    def child_build(*args, **kwargs):
        bound = build_sig.bind(*args, **kwargs)
        bound.apply_defaults()
        batch = _BATCH.get()
        if not batch or batch[0] is not owner:
            raise DelegationRefusal('delegation_missing_native_parent_call')
        parent, index = bound.arguments['parent_agent'], bound.arguments['task_index']
        if parent is not batch[1]:
            raise DelegationRefusal('delegation_child_parent_mismatch')
        with owner.acquisition(parent, batch[2], index) as row:
            actual = build(*args, **kwargs)
            if actual is not row.agent or not row.constructed:
                raise DelegationRefusal('delegation_native_constructor_bypass')
            return actual

    @wraps(run)
    def child_run(agent, *args, **kwargs):
        if agent is owner.root:
            token = _AGENT.set((owner, agent))
            try:
                return run(agent, *args, **kwargs)
            finally:
                _AGENT.reset(token)
        bound = inspect.signature(run).bind(agent, *args, **kwargs)
        bound.apply_defaults()
        with owner.turn(agent, bound.arguments.get('task_id')) as row:
            if owner.child_conflict is not None:
                owner.child_conflict.begin_child(agent, bound.arguments.get('user_message'))
            result = run(agent, *args, **kwargs)
            row.native_result = copy.deepcopy(result)
            return result

    @wraps(close)
    def child_close(agent):
        row = owner.owner_for(agent)
        if row and row.active_turns:
            raise DelegationUnsettled('delegation_close_during_native_turn')
        token = _AGENT.set((owner, agent)) if row else None
        try:
            result = close(agent)
            if row:
                row.close_returned = True
            return result
        finally:
            if token is not None:
                _AGENT.reset(token)

    @wraps(resolve)
    def dispatch(agent, ref, messages):
        actual = resolve(agent, ref, messages)
        if ref.name != 'delegate_task':
            return actual
        if agent is not owner.root:
            raise DelegationRefusal('delegation_recursive_child_dispatch')
        original_execute = actual.execute
        def execute(args):
            primary = None
            try:
                with owner.batch(agent, ref.call_id, parent_task_id=ref.task_id):
                    result = original_execute(args)
            except BaseException as error:
                primary = error
            try:
                owner.settle(abnormal=primary is not None, seal=False)
                validate_native_retirement(owner, ref.call_id)
            except BaseException as cleanup:
                owner.quarantined = True
                if primary is not None:
                    raise DelegationFailureGroup('delegation_primary_and_retirement_failure',
                                             [primary, cleanup])
                raise
            if primary is not None:
                raise primary
            if owner.child_conflict is not None:
                joined = json.loads(result)
                if not isinstance(joined, dict) or not isinstance(joined.get('results'), list):
                    raise DelegationRefusal('delegation_conflict_native_result_shape')
                for row in owner.children:
                    if row.call_id == ref.call_id:
                        entries = [entry for entry in joined['results'] if entry.get('task_index') == row.index]
                        if len(entries) != 1 or row.native_result is None:
                            raise DelegationRefusal('delegation_conflict_child_result_missing')
                        owner.child_conflict.completed_child(row.agent, row.native_result, entries[0])
            if owner.worker_dispatcher is not None:
                owner.worker_dispatcher.record_native_inline_delegation(owner, ref.call_id, ref.task_id, result)
            return result
        return replace(actual, execute=execute)

    class TrackedPool(pool_type):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, **kwargs)
            owner.register_pool(self)

    @wraps(schedule)
    def tracked_schedule(*args, **kwargs):
        handle = schedule(*args, **kwargs)
        owner.register_handle(handle)
        return handle

    @wraps(credentials)
    def inherited_credentials(cfg, parent_agent):
        batch = _BATCH.get()
        if (not batch or batch[0] is not owner or parent_agent is not owner.root or
                any(getattr(parent_agent, key, None) != value for key, value in _ROUTE.items()) or
                getattr(parent_agent, '_fallback_chain', None) or
                any(cfg.get(key) for key in ('provider', 'base_url', 'api_key', 'api_mode',
                                            'command', 'args', 'acp_command', 'acp_args')) or
                cfg.get('model') not in (None, '', _ROUTE['model']) or
                cfg.get('fallback_providers') not in (None, []) or
                (cfg.get('request_overrides') and
                 cfg['request_overrides'] != getattr(parent_agent, 'request_overrides', None))):
            raise DelegationRefusal('delegation_credentials_not_fixed_inheritance')
        if (delegate._get_max_spawn_depth() != 1 or
                delegate._get_orchestrator_enabled()):
            raise DelegationRefusal('delegation_requires_leaf_depth_one')
        return credentials(cfg, parent_agent)

    def fixed_no_credential_pool(effective_provider, parent_agent, effective_base_url=None,
                                 effective_requested_provider=None):
        state = _BUILD.get()
        if (not state or state[0] is not owner or parent_agent is not owner.root or
                effective_provider != _ROUTE['provider'] or
                effective_base_url != _ROUTE['base_url'] or
                effective_requested_provider not in (None, 'custom') or
                getattr(parent_agent, '_credential_pool', None) is not None):
            raise DelegationRefusal('delegation_credential_pool_unapproved')
        return None  # Fixed synthetic offline route never leases live credentials.

    @wraps(acquire_db)
    def tracked_acquire(*args, **kwargs):
        state = _BUILD.get()
        if state and state[0] is owner:
            with owner.lock:
                owner.require_open()
        db = acquire_db(*args, **kwargs)
        if state and state[0] is owner:
            with owner.lock:
                count = database_reference_count(state_registry, db)
                owner.database_baselines.setdefault(id(db), (db, count - 1, state_registry))
                state[1].databases.append(dict(db=db, release_returned=False,
                    constructor_received=False, release_native=release_db, release_attempted=False))
        return db

    @wraps(release_db)
    def tracked_release(db):
        state = _BUILD.get() or _AGENT.get()
        row = state[1] if state and state[0] is owner and isinstance(state[1], ChildOwner) else None
        if row is None and state and state[0] is owner:
            row = owner.owner_for(state[1])
        # Normal native close runs outside turn context. The owner is unambiguous
        # only if an exact child close wrapper provides its identity below.
        result = release_db(db)
        if row:
            with owner.lock:
                record = next((item for item in row.databases
                               if item['db'] is db and not item['release_returned']), None)
                if record is None:
                    raise DelegationRefusal('delegation_unowned_database_release')
                record['release_returned'] = True
        return result

    @wraps(append)
    def child_observation(agent, tool_name, function_args, function_result,
                          *, failed, tool_call_id=''):
        body = append(agent, tool_name, function_args, function_result,
                      failed=failed, tool_call_id=tool_call_id)
        row = owner.owner_for(agent)
        if agent is owner.root:
            return body  # Existing EvaluationAgent handles the parent's observation.
        if row is None:
            raise DelegationRefusal('delegation_unknown_tool_observation')
        observe_result(row, tool_name, tool_call_id, function_result, body)
        return body

    for target, name, replacement in (
        (agent_class, '__init__', child_init),
        (agent_class, '_create_openai_client', factory),
        (agent_class, 'run_conversation', child_run),
        (agent_class, 'close', child_close),
        (agent_class, '_append_guardrail_observation', child_observation),
        (delegate, '_build_child_agent', child_build),
        (delegate, '_resolve_delegation_credentials', inherited_credentials),
        (delegate, '_resolve_child_credential_pool', fixed_no_credential_pool),
        (executor, '_resolve_sequential_dispatch', dispatch),
        (daemon, 'DaemonThreadPoolExecutor', TrackedPool),
        (scheduler, 'schedule', tracked_schedule),
        (state_registry, 'acquire', tracked_acquire),
        (state_registry, 'release_or_close', tracked_release),
    ):
        owner.patch(target, name, replacement)


def install_exchange_attribution(owner):
    """Sidecar-only native child identity; existing provider envelope is unchanged."""
    from owned_original_model_exchange import _NATIVE_CLIENT
    original = owner.exchange.request
    @wraps(original)
    def request(messages, tools, *, request_kind=None, max_tokens=None):
        with owner.exchange.model_lock:
            client = _NATIVE_CLIENT.get()
            if client is None:
                raise DelegationRefusal('delegation_attribution_unowned_client')
            row = owner.owner_for(client.agent)
            if client.agent is owner.root:
                binding = dict(native_agent='root', session_id=str(owner.root.session_id))
            else:
                state = _AGENT.get()
                if (row is None or client.core is not row.core or
                        state != (owner, row.agent) or row.active_turns != 1 or
                        not row.current_task_id or row.call_id not in owner.parent_task_ids):
                    raise DelegationRefusal('delegation_attribution_missing_actual_turn')
                binding = dict(native_agent='child', session_id=row.session_id,
                               child_task_id=row.current_task_id,
                               parent_session_id=str(owner.root.session_id),
                               parent_task_id=owner.parent_task_ids[row.call_id],
                               parent_delegate_call_id=row.call_id, child_index=row.index)
            before = owner.exchange.sequence
            receipt = dict(**binding, request_kind=request_kind,
                           attempted_sequence=before + 1,
                           messages_sha256=hashlib.sha256(json.dumps(messages,
                               sort_keys=True, ensure_ascii=False).encode()).hexdigest(),
                           tools_sha256=hashlib.sha256(json.dumps(tools,
                               sort_keys=True, ensure_ascii=False).encode()).hexdigest(),
                           native_response_returned=False)
            owner.model_attribution.append(receipt)
            try:
                result = original(messages, tools, request_kind=request_kind,
                                  max_tokens=max_tokens)
            except BaseException as error:
                receipt['failure_type'] = type(error).__name__
                raise
            else:
                receipt['native_response_returned'] = True
                return result
            finally:
                receipt['allocated_sequence'] = (owner.exchange.sequence
                    if owner.exchange.sequence > before else None)
    owner.patch(owner.exchange, 'request', request)


_CHILD_KEYS = frozenset({'parent_session_id', 'parent_task_id',
                         'parent_delegate_call_id', 'child_session_id',
                         'child_task_id', 'child_index'})


def validate_child_binding(binding, root_task_id):
    if (not isinstance(binding, dict) or set(binding) != _CHILD_KEYS or
            type(binding['child_index']) is not int or not 0 <= binding['child_index'] < 3 or
            any(not isinstance(binding[key], str) or not binding[key] or
                len(binding[key]) > 200 or any(ord(char) < 32 for char in binding[key])
                for key in _CHILD_KEYS - {'child_index'}) or
            binding['parent_session_id'] != root_task_id or
            binding['parent_task_id'] != root_task_id or
            binding['child_session_id'] == root_task_id or
            binding['child_task_id'] == root_task_id):
        raise ValueError('native_child_binding_identity')
    return dict(binding)


class WorkerChildOwners:
    """Protected worker lifecycle; never a model-selectable public tool."""
    def __init__(self, root_task_id, runtime, *, cleanup_seconds=5):
        if (type(cleanup_seconds) not in (int, float) or not 0 < cleanup_seconds <= 5 or
                not isinstance(root_task_id, str) or not root_task_id):
            raise ValueError('native_child_root_identity')
        self.root_task_id, self.runtime = root_task_id, runtime
        self.rows, self.receipts = {}, []
        self.cleanup_seconds = cleanup_seconds

    def acquire(self, binding):
        binding = validate_child_binding(binding, self.root_task_id)
        key = binding['child_task_id']
        if (key in self.rows or any(row['binding']['child_session_id'] == binding['child_session_id'] or
                (row['binding']['parent_delegate_call_id'], row['binding']['child_index']) ==
                (binding['parent_delegate_call_id'], binding['child_index']) for row in self.rows.values())):
            raise ValueError('native_child_duplicate_acquisition')
        row = dict(binding=binding, state='acquiring', effects_started=True)
        self.rows[key] = row  # Retained even if actual alias acquisition fails.
        try:
            self.runtime.acquire(binding)
        except BaseException:
            row['state'] = 'retained'
            raise
        row['state'] = 'active'
        receipt = dict(binding=binding, event='acquired', native_alias_registered=True)
        self.receipts.append(receipt)
        return receipt

    def require(self, binding, task_id):
        binding = validate_child_binding(binding, self.root_task_id)
        row = self.rows.get(task_id)
        if row is None or row['binding'] != binding or row['state'] != 'active':
            raise ValueError('native_child_dispatch_not_owned')
        return row

    @contextmanager
    def dispatch(self, binding, task_id):
        if binding is None:
            if task_id in self.rows:
                raise ValueError('native_child_dispatch_binding_missing')
            yield
            return
        row = self.require(binding, task_id)
        try:
            with self.runtime.context(row['binding']):
                yield
        except BaseException:
            # A native failure may occur between subprocess creation and publication.
            # Known references are still cleaned, but a successful child receipt is withheld.
            row['dispatch_acquisition_failure'] = True
            raise

    def retire(self, binding, *, cleanup_deadline=None):
        binding = validate_child_binding(binding, self.root_task_id)
        row = self.rows.get(binding['child_task_id'])
        if row is None or row['binding'] != binding:
            raise ValueError('native_child_retirement_not_owned')
        if row['state'] == 'retired':
            raise ValueError('native_child_duplicate_retirement')
        if cleanup_deadline is None:
            cleanup_deadline = time.monotonic() + self.cleanup_seconds
        if type(cleanup_deadline) not in (int, float) or not 0 < cleanup_deadline - time.monotonic() <= 5:
            raise ValueError('native_child_cleanup_deadline_exhausted_or_invalid')
        previous = row.get('retirement_worker')
        if previous is not None and previous.is_alive():
            raise ValueError('native_child_retirement_worker_retained')
        row['state'] = 'retiring'
        result, errors = [], []
        def retire_actual():
            try:
                result.append(self.runtime.retire(binding, deadline=cleanup_deadline))
            except BaseException as error:
                errors.append(error)
        worker = threading.Thread(target=retire_actual, daemon=True,
                                  name='owned-native-child-retirement')
        row['retirement_worker'] = worker
        try:
            worker.start()
            worker.join(timeout=max(0, cleanup_deadline - time.monotonic()))
            if worker.is_alive():
                raise ValueError('native_child_retirement_worker_retained')
            if errors:
                raise errors[0]
            actual = result[0]
            if row.get('dispatch_acquisition_failure'):
                raise ValueError('native_child_dispatch_resource_acquisition_unproven')
        except BaseException:
            row['state'] = 'retained'
            raise
        if not isinstance(actual, dict) or actual.get('native_resources_retired') is not True:
            row['state'] = 'retained'
            raise ValueError('native_child_retirement_receipt_unproven')
        row['state'] = 'retired'
        receipt = dict(binding=binding, event='retired', **actual)
        self.receipts.append(receipt)
        return receipt


def install_kernel_thread_capture(kernel_module, capture):
    """Observe only the three actual kernel-owned spawn targets, before Thread.start."""
    native_threading = kernel_module.threading
    targets = (kernel_module._rpc_forever, kernel_module._stdout_reader, kernel_module._stderr_reader)
    class KernelThread(native_threading.Thread):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, **kwargs)
            target = kwargs.get('target', args[1] if len(args) > 1 else None)
            arguments = kwargs.get('args', args[3] if len(args) > 3 else ())
            if target in targets and arguments:
                capture(arguments[0], self)
    class ThreadingFacade:
        Thread = KernelThread
        def __getattr__(self, name):
            return getattr(native_threading, name)
    kernel_module.threading = ThreadingFacade()
    return native_threading


def worker_native_runtime():
    """Resolve actual pinned upstream APIs only inside contained worker startup."""
    from agent.delegation_context import delegated_child_context
    from tools import terminal_tool, file_tools, code_kernel, code_kernel_remote
    from tools.process_registry import process_registry
    from tools.environments.local import LocalEnvironment
    from native_parent_owner import identity, retire_native_parent

    class NativeResources:
        def __init__(self):
            self.active = ContextVar('owned_worker_child', default=None)
            self.processes = {}
            self.kernels = {}
            self.kernel_resources = {}
            self.kernel_threads = {}
            self.lock = threading.RLock()
            original_bash = LocalEnvironment._run_bash
            original_track = process_registry._track_started
            original_spawn = code_kernel._spawn
            runtime = self

            @wraps(original_bash)
            def observed_bash(environment, *args, **kwargs):
                process = original_bash(environment, *args, **kwargs)
                runtime.capture(process)
                return process

            @wraps(original_track)
            def observed_track(session, *args, **kwargs):
                binding = runtime.active.get()
                if binding and session.owner_task_id == binding['child_task_id']:
                    runtime.capture(session.process, registry_session=session)
                return original_track(session, *args, **kwargs)

            @wraps(original_spawn)
            def observed_spawn(kernel, *args, **kwargs):
                binding = runtime.active.get()
                if binding is None:
                    return original_spawn(kernel, *args, **kwargs)
                if not code_kernel.delegated_child_owner_matcher(binding['child_session_id'])(kernel.owner):
                    raise DelegationRefusal('native_child_kernel_owner_mismatch')
                with runtime.lock:
                    runtime.kernels[binding['child_task_id']].append(kernel)
                primary = None
                try:
                    return original_spawn(kernel, *args, **kwargs)
                except BaseException as error:
                    primary = error
                    raise
                finally:
                    try:
                        # Capture before native cell failure handling discards its registry row.
                        runtime.capture_kernel_resources(kernel)
                        if kernel.proc is not None:
                            runtime.capture(kernel.proc)
                    except BaseException as cleanup:
                        if primary is not None:
                            raise DelegationFailureGroup('native_child_spawn_and_capture_failure',
                                                         [primary, cleanup])
                        raise

            install_kernel_thread_capture(code_kernel, runtime.capture_kernel_thread)
            code_kernel._spawn = observed_spawn
            # Exact native acquisition seams; default/root execution is untouched.
            LocalEnvironment._run_bash = observed_bash
            process_registry._track_started = observed_track

        def capture_kernel_thread(self, kernel, worker):
            binding = self.active.get()
            if binding is None:
                return
            if not code_kernel.delegated_child_owner_matcher(binding['child_session_id'])(kernel.owner):
                raise DelegationRefusal('native_child_kernel_thread_owner_mismatch')
            with self.lock:
                self.kernel_threads.setdefault(id(kernel), []).append(worker)

        def capture_kernel_resources(self, kernel):
            descriptor = kernel.death_pipe_w
            snapshot = None
            if descriptor is not None:
                value = os.fstat(descriptor)
                snapshot = (descriptor, value.st_dev, value.st_ino, value.st_mode)
            with self.lock:
                self.kernel_resources[id(kernel)] = dict(death_pipe=snapshot,
                    server_socket=kernel.server_sock, sock_path=kernel.sock_path,
                    tmpdir=kernel.tmpdir)

        def prove_kernel_settled(self, kernel, deadline):
            with self.lock:
                workers = list(self.kernel_threads.get(id(kernel), []))
                resources = self.kernel_resources.get(id(kernel))
            if resources is None:
                raise ValueError('native_child_kernel_acquisition_unproven')
            for worker in workers:
                if worker.ident is not None:
                    worker.join(timeout=max(0, deadline - time.monotonic()))
                if worker.is_alive():
                    raise ValueError('native_child_kernel_thread_retained')
            process = kernel.proc
            if process is not None:
                for stream in (process.stdin, process.stdout, process.stderr):
                    if stream is not None:
                        stream.close()
                        if not stream.closed:
                            raise ValueError('native_child_kernel_pipe_retained')
            sock = resources['server_socket']
            if sock is not None and sock.fileno() != -1:
                raise ValueError('native_child_kernel_socket_retained')
            death = resources['death_pipe']
            if death is not None:
                try:
                    current = os.fstat(death[0])
                except OSError as error:
                    if error.errno != errno.EBADF:
                        raise
                else:
                    if (current.st_dev, current.st_ino, current.st_mode) == death[1:]:
                        raise ValueError('native_child_kernel_death_pipe_retained')
            for key in ('sock_path', 'tmpdir'):
                if resources[key] and os.path.lexists(resources[key]):
                    raise ValueError('native_child_kernel_path_retained')
            return dict(kernel_threads_observed=len(workers), kernel_threads_retired=True,
                        kernel_socket_closed=True, kernel_death_pipe_retired=True,
                        kernel_paths_absent=True, kernel_process_pipes_closed=True)

        def capture(self, process, registry_session=None):
            binding = self.active.get()
            if binding is None:
                return
            task = binding['child_task_id']
            with self.lock:
                rows = self.processes[task]
                if process is None:
                    rows.append(dict(process=None, identity=None, session=registry_session))
                elif not any(row['process'] is process for row in rows):
                    record = dict(process=process, identity=None, session=registry_session)
                    rows.append(record)  # Own Popen retained even if identity observation fails.
                    record['identity'] = identity(process.pid)
                elif registry_session is not None:
                    next(row for row in rows if row['process'] is process)['session'] = registry_session

        @contextmanager
        def context(self, binding):
            token = self.active.set(binding)
            try:
                with delegated_child_context(binding['child_session_id']):
                    yield
            finally:
                self.active.reset(token)

        def acquire(self, binding):
            self.processes[binding['child_task_id']] = []
            self.kernels[binding['child_task_id']] = []
            terminal_tool.register_container_alias(binding['child_task_id'],
                                                   binding['parent_task_id'])
            # Native child cwd inherits the actual parent's cwd, not an operator path.
            cwd = terminal_tool.get_session_cwd(binding['parent_task_id'])
            if cwd:
                terminal_tool.record_session_cwd(binding['child_task_id'], cwd)

        def retire(self, binding, *, deadline):
            task, session = binding['child_task_id'], binding['child_session_id']
            matching = code_kernel.delegated_child_owner_matcher(session)
            captured = []
            for registry in (code_kernel._REGISTRY, code_kernel_remote._REGISTRY):
                with registry.lock:
                    owned = [kernel for key, kernel in registry.kernels.items() if matching(key[0])]
                for kernel in owned:
                    # Remote environments are not in this declared local profile.
                    process = getattr(kernel, 'proc', None)
                    if process is None:
                        raise ValueError('native_child_kernel_process_unproven')
                    captured.append((process, identity(process.pid)))
            with process_registry._lock:
                processes = [row for store in (process_registry._running, process_registry._finished)
                             for row in store.values() if row.owner_task_id == task]
            with self.lock:
                acquired = list(self.processes[task])
            if any(row['process'] is None for row in acquired):
                raise ValueError('native_child_nonlocal_process_unproven')
            if any(getattr(process, 'systemd_unit', '') for process in processes):
                raise ValueError('native_child_handoff_process_retained')
            if any(not any(row['session'] is process for row in acquired) for process in processes):
                raise ValueError('native_child_process_acquisition_unproven')
            if any(getattr(process, 'persist_on_release', False) for process in processes):
                raise ValueError('native_child_persisted_process_retained')
            for process in processes:
                result = process_registry.kill_process(process.id,
                    source='agent_close', consume_output=True)
                if result.get('process_running') or result.get('status') == 'error':
                    raise ValueError('native_child_process_retirement_unproven')
            code_kernel.shutdown_kernels_for_delegated_child(session)
            with self.lock:
                acquired_kernels = list(self.kernels[task])
            for kernel in acquired_kernels:
                kernel.teardown()  # Native idempotent teardown also covers discarded failed-spawn rows.
            kernel_receipts = [retire_native_parent(process, start, deadline=deadline)
                               for process, start in captured]
            process_receipts = [retire_native_parent(row['process'], row['identity'], deadline=deadline)
                                for row in acquired]
            for process in processes:
                reader = getattr(process, '_reader_thread', None)
                if reader is not None:
                    reader.join(timeout=max(0, deadline - time.monotonic()))
                    if reader.is_alive():
                        raise ValueError('native_child_process_reader_survived')
            kernel_resource_receipts = [self.prove_kernel_settled(kernel, deadline)
                                        for kernel in acquired_kernels]
            if process_registry.running_owned_by(task):
                raise ValueError('native_child_process_survived')
            for registry in (code_kernel._REGISTRY, code_kernel_remote._REGISTRY):
                with registry.lock:
                    if any(matching(key[0]) for key in registry.kernels):
                        raise ValueError('native_child_kernel_survived')
            # Native clear only drops this RAW child alias/cwd/override key;
            # never cleanup_vm(_resolve_container_task_id(child)) (shared parent).
            terminal_tool.clear_task_env_overrides(task)
            file_tools.clear_file_ops_cache(task)
            with terminal_tool._container_alias_lock:
                if task in terminal_tool._container_aliases:
                    raise ValueError('native_child_alias_survived')
            if time.monotonic() > deadline:
                raise ValueError('native_child_retirement_deadline')
            return dict(native_resources_retired=True, kernel_receipts=kernel_receipts,
                        kernel_count=len(captured), process_count=len(acquired),
                        process_receipts=process_receipts, kernel_resource_receipts=kernel_resource_receipts,
                        alias_absent=True, parent_environment_untouched=True)
    return NativeResources()


def validate_opt_in(enabled, *, owned, contained, mode, max_calls, seconds):
    if type(enabled) is not bool:
        raise ValueError('native_delegation_opt_in_type')
    if enabled and (not owned or not contained or mode not in ('full-loop', 'setup-only') or
            type(max_calls) is not int or not 1 <= max_calls <= 24 or
            type(seconds) not in (int, float) or not 0 < seconds <= 900):
        raise ValueError('native_delegation_requires_bounded_owned_graph')
    return enabled


def database_reference_count(registry, db):
    with registry._lock:
        generations = list(registry._generations.values()) + list(registry._retired.values())
        matches = [generation.refcount for generation in generations if generation.db is db]
    if len(matches) != 1 or type(matches[0]) is not int or matches[0] < 1:
        raise DelegationUnsettled('delegation_native_database_generation_unproven')
    return matches[0]
