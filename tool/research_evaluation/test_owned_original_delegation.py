# SPDX-License-Identifier: MIT
"""Pure adapter controls. Fixtures are NOT native Hermes or TOOL success."""
import ast
import json
from concurrent.futures import ThreadPoolExecutor
from contextvars import copy_context
from dataclasses import dataclass
from pathlib import Path
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

BASE = Path(__file__).resolve().parent
sys.path.insert(0, str(BASE))
from original_model_budget import ModelBudget
from owned_original_model_exchange import (OwnedOriginalModelExchange,
                                           OwnedNativeRequestClient, _NATIVE_CLIENT)
from owned_original_delegation import (NativeDelegationOwner, DelegationRefusal,
                                      DelegationUnsettled, _ROUTE,
                                      install_native_bindings, install_exchange_attribution)


class AgentFixture:
    def __init__(self, **kwargs):
        self.session_id = kwargs.get('session_id', 'synthetic-child-session')
        self.interrupts = 0
        self.closed = False
        self.max_tokens = kwargs.get('max_tokens')
        self._session_db = kwargs.get('session_db')
        if kwargs.get('fail_after_client'):
            self._create_openai_client(dict(api_key=_ROUTE['api_key'],
                                           base_url=_ROUTE['base_url']),
                                       reason='agent_init', shared=True)
            raise ValueError('specific_constructor_failure')

    def _create_openai_client(self, client_kwargs, *, reason, shared):
        raise AssertionError('wire factory must not execute')

    def run_conversation(self, user_message, *, task_id=None):
        return 'fixture-only-no-native-success'

    def _append_guardrail_observation(self, tool_name, function_args,
                                     function_result, *, failed, tool_call_id=''):
        return 'fixture-envelope:' + function_result

    def interrupt(self, *, hard_cancel, tool_reason):
        self.interrupts += 1

    @property
    def is_interrupted(self):
        return bool(self.interrupts)

    def close(self):
        self.closed = True


def core_factory(exchange, policy, *, model_budget):
    return SimpleNamespace(exchange=exchange, model_budget=model_budget,
                           filesystem_policy=policy, agent=None)


def route(**extra):
    return dict(_ROUTE, platform='subagent', side_agent=True,
                skip_context_files=True, skip_memory=True,
                clarify_callback=None, enabled_toolsets=['web', 'file'], **extra)


class Controls(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = AgentFixture(session_id='synthetic-parent')
        self.root.enabled_toolsets = ['web', 'file', 'terminal', 'code_execution']
        self.exchange = OwnedOriginalModelExchange(
            self.directory.name, 'synthetic-root', phases=['main', 'compression'],
            deadline=time.monotonic() + 900, max_calls=24)
        budget = ModelBudget(seconds=900, deadline=self.exchange.deadline)
        core = core_factory(self.exchange, object(), model_budget=budget)
        self.owner = NativeDelegationOwner(self.root, core, core_factory,
                                           cleanup_seconds=.2)

    def child(self, index=0, call='native-parent-call'):
        with self.owner.batch(self.root, call):
            with self.owner.acquisition(self.root, call, index) as row:
                agent = AgentFixture(session_id='synthetic-' + str(index))
                self.owner.bind_initializing_agent(agent, route())
                row.constructed = True
        return row

    def test_database_reference_receipt_requires_ack_and_actual_registry_baseline(self):
        row = self.child()
        row.close_returned = True
        row.session_id = row.agent.session_id
        row.current_task_id = ''  # Actual turn finally clears this volatile field.
        row.task_ids.add('synthetic-child-task')
        self.owner.parent_task_ids[row.call_id] = self.root.session_id
        row.worker_binding = dict(parent_session_id=self.root.session_id,
            parent_task_id=self.root.session_id, parent_delegate_call_id=row.call_id,
            child_index=row.index, child_session_id=row.session_id, child_task_id='synthetic-child-task')
        row.worker_retirement = dict(binding=row.worker_binding, native_resources_retired=True)
        database = object()
        record = dict(db=database, release_returned=True)
        row.databases.append(record)
        generation = SimpleNamespace(db=database, refcount=1)
        registry = SimpleNamespace(_lock=threading.RLock(), _generations={'owned': generation}, _retired={})
        self.owner.database_baselines[id(database)] = (database, 1, registry)
        self.owner.worker_dispatcher = SimpleNamespace()
        terminal = SimpleNamespace(clear_task_env_overrides=lambda task: None,
            _container_alias_lock=threading.Lock(), _container_aliases={})
        with patch.dict(sys.modules, tools=SimpleNamespace(terminal_tool=terminal)):
            self.owner.validate_native_retirement(row.call_id)
            receipt, = self.owner.database_receipts.values()
            self.assertEqual(receipt['acquired_references'], 1)
            self.assertEqual(receipt['acknowledged_releases'], 1)
            self.assertEqual(receipt['observed_registry_reference_count'], 1)
            self.assertEqual(receipt['child_task_id'], 'synthetic-child-task')
            self.assertFalse(receipt['physical_database_shutdown'])
            self.owner.validate_native_retirement(row.call_id)
            self.assertEqual(len(self.owner.database_receipts), 1)
            self.owner.database_receipts.clear()
            original_binding = dict(row.worker_binding)
            for field in original_binding:
                with self.subTest(foreign_binding_field=field):
                    row.worker_binding = dict(original_binding)
                    row.worker_binding[field] = 1 if field == 'child_index' else 'foreign-identity'
                    with self.assertRaises(BaseExceptionGroup):
                        self.owner.validate_native_retirement(row.call_id)
                    self.assertEqual(self.owner.database_receipts, {})
            row.worker_binding = None
            with self.assertRaises(BaseExceptionGroup):
                self.owner.validate_native_retirement(row.call_id)
            self.assertEqual(self.owner.database_receipts, {})
            row.worker_binding = dict(original_binding)
            row.task_ids.clear()
            with self.assertRaises(BaseExceptionGroup):
                self.owner.validate_native_retirement(row.call_id)
            self.assertEqual(self.owner.database_receipts, {})
            row.task_ids.add(original_binding['child_task_id'])
            self.owner.children.append(row)
            with self.assertRaises(BaseExceptionGroup):
                self.owner.validate_native_retirement(row.call_id)
            self.assertEqual(self.owner.database_receipts, {})
            self.owner.children.pop()
            record['release_returned'] = False
            with self.assertRaises(BaseExceptionGroup):
                self.owner.validate_native_retirement(row.call_id)
            self.assertEqual(self.owner.database_receipts, {})
            record['release_returned'] = True
            generation.refcount = 2
            with self.assertRaises(BaseExceptionGroup):
                self.owner.validate_native_retirement(row.call_id)
            self.assertEqual(self.owner.database_receipts, {})

    def orphan_database_fixture(self):
        row = self.child()
        row.close_returned = True
        db = object()
        generation = SimpleNamespace(db=db, refcount=2)
        registry = SimpleNamespace(_lock=threading.RLock(), _generations={'owned':generation}, _retired={})
        calls = []
        def release(actual):
            self.assertIs(actual, db)
            calls.append(actual)
            generation.refcount -= 1
        record = dict(db=db, release_returned=False, constructor_received=False,
                      release_native=release, release_attempted=False)
        row.databases.append(record)
        self.owner.database_baselines[id(db)] = (db, 1, registry)
        return row, record, generation, calls

    def test_never_delivered_database_lease_released_once_after_actual_close(self):
        row, record, generation, calls = self.orphan_database_fixture()
        self.owner.settle()
        self.assertTrue(record['release_returned'])
        self.assertEqual(generation.refcount, 1)
        self.assertEqual(len(calls), 1)
        self.assertEqual(record['orphan_release_receipt']['reference_count_before'], 2)
        self.owner.settle()
        self.assertEqual(len(calls), 1)

    def test_delivered_database_lease_not_released_by_orphan_fence(self):
        row, record, generation, calls = self.orphan_database_fixture()
        record['constructor_received'] = True
        with self.assertRaises(BaseExceptionGroup):
            self.owner.settle()
        self.assertEqual(calls, [])
        self.assertFalse(record['release_returned'])

    def test_failed_native_release_never_retried_after_partial_decrement(self):
        row, record, generation, calls = self.orphan_database_fixture()
        native_release = record['release_native']
        def failed_release(db):
            native_release(db)
            raise RuntimeError('specific_native_release_failure')
        record['release_native'] = failed_release
        with self.assertRaises(BaseExceptionGroup):
            self.owner.settle()
        self.assertEqual(generation.refcount, 1)
        self.assertFalse(record['release_returned'])
        with self.assertRaises(BaseExceptionGroup):
            self.owner.settle()
        self.assertEqual(len(calls), 1)

    def test_database_without_acquired_extra_reference_is_not_released(self):
        row, record, generation, calls = self.orphan_database_fixture()
        generation.refcount = 1
        with self.assertRaises(BaseExceptionGroup):
            self.owner.settle()
        self.assertEqual(calls, [])

    def test_expired_shared_cleanup_deadline_admits_no_root_close_or_exchange_worker(self):
        self.owner.settle()
        deadline = self.owner.cleanup_deadline
        self.assertLessEqual(deadline - time.monotonic(), self.owner.cleanup_seconds)
        self.owner.cleanup_deadline = time.monotonic() - 1
        self.root._session_db = SimpleNamespace(_conn=object())
        self.root._owns_session_db = True
        with self.assertRaisesRegex(DelegationUnsettled, 'root_close_deadline_exhausted'):
            self.owner.close_root_database()
        with self.assertRaisesRegex(DelegationUnsettled, 'exchange_cleanup_deadline_exhausted'):
            self.owner.retire_exchange()
        self.assertFalse(self.root.closed)
        self.assertEqual(self.owner.close_workers, [])
        self.assertEqual(self.exchange.sequence, 0)

    def inline_proxy_fixture(self, *, network_delivery=False):
        import os
        import socket
        from tool_broker import DispatcherProxy
        from owned_original_delegation import _AGENT
        left, right = socket.socketpair()
        proxy = DispatcherProxy(os.dup(left.fileno()), network_delivery=network_delivery)
        self.addCleanup(proxy.channel.close)
        self.addCleanup(left.close)
        self.addCleanup(right.close)
        self.owner.worker_dispatcher = proxy
        proxy.native_delegation_owner = self.owner
        proxy.native_child_context = self.owner.current_child_binding
        call = 'synthetic-inline-call'
        self.owner.parent_task_ids[call] = self.root.session_id
        token = _AGENT.set((self.owner, self.root))
        self.addCleanup(_AGENT.reset, token)
        return proxy, call

    def test_inline_actual_return_copy_guardrail_and_explicit_trackless_network(self):
        # Controlled actual-return value; no native Hermes child-success credit.
        from network_delivery_ack import content_digest
        proxy, call = self.inline_proxy_fixture(network_delivery=True)
        body = '{"results":[{"task_index":0,"status":"controlled_fixture","summary":"synthetic"}]}'
        proxy.record_native_inline_delegation(self.owner, call, self.root.session_id, body)
        expected = body
        body = body.replace('synthetic', 'later-caller-mutation')
        actual = proxy._native_results[call]['raw_result']
        self.assertEqual(actual, expected)
        self.assertEqual(proxy.native_inline_receipts[0]['raw_result_sha256'], content_digest(actual))
        self.assertFalse(proxy.native_inline_receipts[0]['worker_transport'])
        self.assertIsNone(proxy._native_results[call]['persistence_epoch'])
        proxy.observe_guardrail_transform('delegate_task', call, actual, 'controlled-wrapped-output')
        self.assertIsNone(proxy.deliveries)
        self.assertEqual(proxy.sequence, 0)
        with self.assertRaisesRegex(ValueError, 'guardrail replay'):
            proxy.observe_guardrail_transform('delegate_task', call, actual, 'controlled-wrapped-output')
        with self.assertRaisesRegex(ValueError, 'Ambiguous'):
            proxy.record_native_inline_delegation(self.owner, call, self.root.session_id, actual)
        with self.assertRaisesRegex(ValueError, 'Unbound'):
            proxy.observe_guardrail_transform('delegate_task', 'unregistered', actual, actual)

    def test_inline_persistence_is_typed_unqualified_not_fake_worker_epoch(self):
        proxy, call = self.inline_proxy_fixture()
        body = '{"results":[]}'
        proxy.record_native_inline_delegation(self.owner, call, self.root.session_id, body)
        proxy.observe_guardrail_transform('delegate_task', call, body, body)
        with self.assertRaisesRegex(ValueError, 'inline delegation persistence is unqualified'):
            proxy.observe_persisted_transform(dict(tool_call_id=call))
        self.assertIsNone(proxy.persisted_deliveries)
        self.assertIsNone(proxy._native_results[call]['persistence_epoch'])
        self.assertEqual(proxy.persisted_delivery_receipts, [])

    def test_inline_foreign_scope_and_unsettled_child_cannot_register_actual_result(self):
        proxy, call = self.inline_proxy_fixture()
        with self.assertRaisesRegex(ValueError, 'Unbound'):
            proxy.record_native_inline_delegation(self.owner, call, 'different-task', 'controlled')
        child = self.child(call=call)
        child.close_returned = False
        with self.assertRaisesRegex(ValueError, 'Unsettled'):
            proxy.record_native_inline_delegation(self.owner, call, self.root.session_id, 'controlled')
        self.assertEqual(proxy._native_results, {})
        self.assertEqual(proxy.native_inline_receipts, [])

    def test_actual_bridge_nested_factory_binds_through_real_owner(self):
        # Compile the actual production factory body, then exercise the exact owner callsite.
        # This is a source-bound wiring control, not native Hermes constructor credit.
        from original_hermes_bridge import SeamClient
        source = BASE / 'original_hermes_bridge.py'
        function = next(node for node in ast.walk(ast.parse(source.read_text()))
                        if isinstance(node, ast.FunctionDef) and node.name == 'child_core')
        namespace = dict(SeamClient=SeamClient, exchange=self.exchange,
                         filesystem_policy=self.owner.root_core.filesystem_policy,
                         budget=self.owner.budget, DelegationRefusal=DelegationRefusal)
        exec(compile(ast.Module(body=[function], type_ignores=[]), str(source), 'exec'), namespace)
        self.owner.core_factory = namespace['child_core']
        child = self.child()
        self.assertIsInstance(child.core, SeamClient)
        self.assertIs(child.core.agent, child.agent)
        self.assertIs(child.core.exchange, self.exchange)
        self.assertIs(child.core.model_budget, self.owner.budget)
        self.assertIs(child.core._model_lock, self.exchange.model_lock)
        with self.assertRaisesRegex(DelegationRefusal, 'core_owner_mismatch'):
            namespace['child_core'](object(), self.owner.root_core.filesystem_policy,
                                     model_budget=self.owner.budget)
        self.assertEqual(self.exchange.sequence, 0)

    def test_distinct_actual_owned_clients_same_exchange_budget_and_lock(self):
        a, b = self.child(0), self.child(1)
        ca = self.owner.client(a.agent, _ROUTE)
        cb = self.owner.client(b.agent, _ROUTE)
        self.assertIsInstance(ca, OwnedNativeRequestClient)
        self.assertIsInstance(cb, OwnedNativeRequestClient)
        self.assertIsNot(ca.core, cb.core)
        for row, client in [(a, ca), (b, cb)]:
            self.assertIs(client.agent, row.agent)
            self.assertIs(client.core.exchange, self.exchange)
            self.assertIs(client.core.model_budget, self.owner.budget)
            self.assertIs(client.core._model_lock, self.exchange.model_lock)
        self.assertEqual(self.exchange.max_calls, 24)
        self.assertEqual(self.exchange.sequence, 0)

    def test_real_exchange_global_call_cap_refuses_each_child_before_transport(self):
        rows = [self.child(0), self.child(1)]
        self.exchange.sequence = 24
        for row in rows:
            client = self.owner.client(row.agent, _ROUTE)
            client.begin(SimpleNamespace(reason=None))
            token = _NATIVE_CLIENT.set(client)
            try:
                with self.assertRaisesRegex(RuntimeError, 'shared_budget_exhausted'):
                    self.exchange.request([], [], request_kind='main')
            finally:
                _NATIVE_CLIENT.reset(token)
                client.end()
        self.assertEqual(list(Path(self.directory.name).iterdir()), [])
        self.assertEqual(self.exchange.sequence, 24)

    def test_deadline_not_reset_for_child(self):
        row = self.child()
        self.owner.budget.deadline = time.monotonic() - 1
        with self.assertRaisesRegex(DelegationRefusal, 'deadline'):
            self.owner.client(row.agent, _ROUTE)
        self.assertEqual(self.exchange.sequence, 0)

    def test_unknown_agent_and_foreign_endpoint_refused(self):
        with self.assertRaisesRegex(DelegationRefusal, 'unknown_client'):
            self.owner.client(AgentFixture(), _ROUTE)
        row = self.child()
        for change in [{'base_url': 'https://openrouter.ai'}, {'api_key': 'foreign'}]:
            with self.assertRaisesRegex(DelegationRefusal, 'client_route'):
                self.owner.client(row.agent, dict(_ROUTE, **change))
        self.assertEqual(row.clients, [])

    def test_constructor_route_and_authority_refused_before_core(self):
        for index, change in enumerate([{'model': 'other'}, {'fallback_model': {'model': 'other'}},
                                        {'acp_command': 'command'}]):
            with self.owner.batch(self.root, 'c' + str(index)):
                with self.assertRaisesRegex(DelegationRefusal, 'unapproved_constructor'):
                    with self.owner.acquisition(self.root, 'c' + str(index), 0):
                        values = route()
                        values.update(change)
                        self.owner.bind_initializing_agent(AgentFixture(), values)
        self.assertTrue(all(row.core is None for row in self.owner.children))

    def test_unknown_parent_recursive_acquisition_and_duplicate_index_refused(self):
        with self.assertRaises(DelegationRefusal):
            with self.owner.batch(AgentFixture(), 'call'):
                pass
        with self.assertRaises(DelegationRefusal):
            with self.owner.acquisition(self.root, 'call', 0):
                pass
        self.child()
        with self.owner.batch(self.root, 'native-parent-call'):
            with self.assertRaisesRegex(DelegationRefusal, 'duplicate_child'):
                with self.owner.acquisition(self.root, 'native-parent-call', 0):
                    pass

    def test_acquisition_failure_keeps_previously_acquired_owner(self):
        first = self.child(0)
        with self.owner.batch(self.root, 'native-parent-call'):
            with self.assertRaisesRegex(ValueError, 'specific'):
                with self.owner.acquisition(self.root, 'native-parent-call', 1) as second:
                    self.owner.bind_initializing_agent(AgentFixture(), route())
                    raise ValueError('specific_failure')
        self.assertTrue(second.failed)
        self.assertIs(self.owner.children[0], first)
        self.owner.settle(abnormal=True)
        self.assertTrue(first.agent.closed)
        self.assertTrue(second.agent.closed)

    def test_real_concurrent_turn_contexts_and_compression_selection_isolated(self):
        a, b = self.child(0), self.child(1)
        barrier = threading.Barrier(2)
        def run(row):
            with self.owner.turn(row.agent, 'task-' + str(row.index)):
                barrier.wait(timeout=1)
                self.assertIs(self.owner.current_core(), row.core)
                self.assertEqual(row.active_turns, 1)
        with ThreadPoolExecutor(2) as pool:
            futures = [pool.submit(run, row) for row in [a, b]]
            for future in futures:
                future.result(timeout=2)
        with self.assertRaisesRegex(DelegationRefusal, 'outside_native_turn'):
            self.owner.current_core()
        self.assertEqual(a.task_ids, {'task-0'})
        self.assertEqual(b.task_ids, {'task-1'})
        self.assertEqual(a.active_turns + b.active_turns, 0)

    def test_owned_cancel_latches_and_new_child_refused(self):
        row = self.child()
        client = self.owner.client(row.agent, _ROUTE)
        client.begin(SimpleNamespace(reason=None))
        self.owner.cancel()
        self.assertTrue(client.cancelled())
        row.agent.interrupts = 0
        self.assertTrue(client.cancelled())
        with self.assertRaises(DelegationRefusal):
            self.child(1)
        client.end()

    def test_live_turn_settlement_refuses_without_closing_writer(self):
        row = self.child()
        with self.owner.turn(row.agent, 'task'):
            with self.assertRaises(BaseExceptionGroup) as caught:
                self.owner.settle()
            self.assertIn('native_turn_pending', str(caught.exception.exceptions[0]))
            self.assertFalse(row.agent.closed)
        self.assertTrue(self.owner.quarantined)

    def test_live_real_worker_timeout_quarantines_no_close_under_worker(self):
        row = self.child()
        release, entered = threading.Event(), threading.Event()
        pool = ThreadPoolExecutor(1)
        with self.owner.batch(self.root, 'native-parent-call'):
            self.owner.register_pool(pool)
        future = pool.submit(lambda: (entered.set(), release.wait(2)))
        self.assertTrue(entered.wait(1))
        try:
            with self.assertRaises(BaseExceptionGroup) as caught:
                self.owner.settle(abnormal=True)
            self.assertIn('native_worker_pending', str(caught.exception.exceptions[0]))
            self.assertFalse(row.agent.closed)
            self.assertTrue(self.owner.quarantined)
        finally:
            release.set()
            future.result(timeout=2)
            pool.shutdown(wait=True)

    def test_normal_real_worker_settlement_is_component_only(self):
        row = self.child()
        pool = ThreadPoolExecutor(1)
        with self.owner.batch(self.root, 'native-parent-call'):
            self.owner.register_pool(pool)
        self.assertEqual(pool.submit(lambda: 7).result(timeout=1), 7)
        receipt = self.owner.settle()
        self.assertTrue(row.agent.closed)
        self.assertFalse(receipt['native_resource_retirement'])
        self.assertTrue(all(not thread.is_alive() for thread in pool._threads))

    def test_database_release_failure_blocks_component_settlement(self):
        row = self.child()
        row.databases.append(dict(db=object(), release_returned=False))
        with self.assertRaises(BaseExceptionGroup) as caught:
            self.owner.settle()
        self.assertIn('database_reference_pending', str(caught.exception.exceptions[0]))

    def test_close_failure_preserved_and_later_child_also_attempted(self):
        a, b = self.child(0), self.child(1)
        def fail():
            raise ValueError('specific_close_failure')
        a.agent.close = fail
        with self.assertRaises(BaseExceptionGroup) as caught:
            self.owner.settle()
        self.assertIn('specific_close_failure', str(caught.exception.exceptions[0]))
        self.assertTrue(b.agent.closed)


    def test_blocked_close_has_bounded_refusal_and_known_worker_receipt(self):
        row = self.child()
        release = threading.Event()
        row.agent.close = lambda: release.wait(2)
        started = time.monotonic()
        try:
            with self.assertRaises(BaseExceptionGroup) as caught:
                self.owner.settle()
            self.assertIn('child_close_pending', str(caught.exception.exceptions[0]))
            self.assertLess(time.monotonic() - started, .7)
            self.assertEqual(len(self.owner.close_workers), 1)
            self.assertTrue(self.owner.close_workers[0].is_alive())
            self.assertTrue(self.owner.quarantined)
        finally:
            release.set()
            self.owner.close_workers[0].join(1)
            self.assertFalse(self.owner.close_workers[0].is_alive())

    def test_surface_expansion_refused_before_core(self):
        with self.owner.batch(self.root, 'call'):
            with self.owner.acquisition(self.root, 'call', 0):
                values = route()
                values['enabled_toolsets'] = ['web', 'delegation']
                with self.assertRaisesRegex(DelegationRefusal, 'surface_not_inherited'):
                    self.owner.bind_initializing_agent(AgentFixture(), values)

    def test_foreign_hook_uninstall_validates_all_before_restoring_any(self):
        target = SimpleNamespace(a='old-a', b='old-b')
        a, b = object(), object()
        self.owner.patch(target, 'a', a)
        self.owner.patch(target, 'b', b)
        target.a = 'foreign'
        with self.assertRaisesRegex(DelegationRefusal, 'foreign_hook'):
            self.owner.uninstall()
        self.assertIs(target.b, b)
        target.a = a
        self.owner.uninstall()
        self.assertEqual((target.a, target.b), ('old-a', 'old-b'))

    def bindings(self):
        @dataclass
        class Dispatch:
            execute: object
        def build(*, task_index, parent_agent, task_count=2):
            return AgentFixture(**route(session_id='bound-' + str(task_index)))
        delegate = SimpleNamespace(
            _build_child_agent=build,
            _resolve_delegation_credentials=lambda cfg, parent_agent: dict(model=None),
            _get_max_spawn_depth=lambda: 1,
            _get_orchestrator_enabled=lambda: False,
            _resolve_child_credential_pool=lambda *args: (_ for _ in ()).throw(
                AssertionError('live credential lookup must never execute')))
        def execute(args):
            child = delegate._build_child_agent(task_index=0, parent_agent=self.root)
            child.run_conversation('fixture', task_id='actual-fixture-task')
            return 'NOT_NATIVE_TOOL_SUCCESS'
        executor = SimpleNamespace(_resolve_sequential_dispatch=lambda *args: Dispatch(execute))
        scheduler = SimpleNamespace(schedule=lambda *args: None)
        registry = SimpleNamespace(acquire=lambda *args: object(), release_or_close=lambda db: None)
        daemon = SimpleNamespace(DaemonThreadPoolExecutor=ThreadPoolExecutor)
        observations = []
        install_native_bindings(self.owner, agent_class=AgentFixture, delegate=delegate,
            executor=executor, daemon=daemon, scheduler=scheduler, state_registry=registry,
            observe_result=lambda *args: observations.append(args),
            profile=dict(supports_vision=False, context_length=258400, max_output_tokens=4096),
            validate_native_retirement=lambda owner, call: None,
            is_single_query_session=lambda: True)
        self.addCleanup(self.restore_bindings)
        return delegate, executor, observations

    def restore_bindings(self):
        # Fixtures have no native resources. Preserve quarantine while restoring
        # test-only class methods directly, never a production uninstall bypass.
        for target, name, original, replacement in reversed(self.owner.patches):
            setattr(target, name, original)
        self.owner.patches.clear()

    def test_installed_hooks_exact_child_identity_profile_and_dispatch_context(self):
        delegate, executor, observations = self.bindings()
        ref = SimpleNamespace(name='delegate_task', call_id='native-call-id', task_id='parent-native-task')
        result = executor._resolve_sequential_dispatch(self.root, ref, []).execute({})
        self.assertEqual(result, 'NOT_NATIVE_TOOL_SUCCESS')
        row = self.owner.children[0]
        self.assertEqual((row.call_id, row.index), ('native-call-id', 0))
        self.assertEqual(row.task_ids, {'actual-fixture-task'})
        self.assertEqual(row.agent.max_tokens, 4096)
        self.assertTrue(row.agent.closed)
        self.assertEqual(self.exchange.sequence, 0)
        self.assertEqual(observations, [])

    def test_credentials_preflight_refuses_before_original_provider_resolution(self):
        delegate, _, _ = self.bindings()
        for key, value in _ROUTE.items():
            setattr(self.root, key, value)
        with self.owner.batch(self.root, 'call'):
            with self.assertRaisesRegex(DelegationRefusal, 'fixed_inheritance'):
                delegate._resolve_delegation_credentials({'provider': 'openrouter'}, self.root)
            self.assertEqual(delegate._resolve_delegation_credentials({}, self.root), {'model': None})

    def test_native_resource_probe_failure_withholds_dispatch_result(self):
        delegate, executor, _ = self.bindings()
        # Reinstall a fresh fixture graph with the same real adapter and rejecting
        # probe; no fixture TOOL success can be delivered when resource proof fails.
        self.restore_bindings()
        def fail_probe(owner, call):
            raise ValueError('specific_native_resource_unproven')
        # The install closure captures this exact callback, so replace fixture
        # validation via an explicitly fresh installer, not a claimed native probe.
        scheduler = SimpleNamespace(schedule=lambda *a: None)
        registry = SimpleNamespace(acquire=lambda *a: object(), release_or_close=lambda db: None)
        install_native_bindings(self.owner, agent_class=AgentFixture, delegate=delegate,
            executor=executor, daemon=SimpleNamespace(DaemonThreadPoolExecutor=ThreadPoolExecutor),
            scheduler=scheduler, state_registry=registry, observe_result=lambda *a: None,
            profile=dict(supports_vision=False, context_length=258400, max_output_tokens=4096),
            validate_native_retirement=fail_probe, is_single_query_session=lambda: True)
        with self.assertRaisesRegex(ValueError, 'specific_native_resource_unproven'):
            executor._resolve_sequential_dispatch(self.root,
                SimpleNamespace(name='delegate_task', call_id='call', task_id='parent-native-task'), []).execute({})
        self.assertTrue(self.owner.quarantined)


    def test_attribution_real_exchange_refusal_keeps_exact_child_and_no_dispatch_credit(self):
        row = self.child()
        self.owner.parent_task_ids[row.call_id] = 'actual-parent-task'
        client = self.owner.client(row.agent, _ROUTE)
        self.exchange.sequence = 24
        install_exchange_attribution(self.owner)
        with self.owner.turn(row.agent, 'actual-child-task'):
            client.begin(SimpleNamespace(reason=None))
            token = _NATIVE_CLIENT.set(client)
            try:
                with self.assertRaisesRegex(RuntimeError, 'shared_budget_exhausted'):
                    self.exchange.request([], [], request_kind='main')
            finally:
                _NATIVE_CLIENT.reset(token)
                client.end()
        record = self.owner.model_attribution[0]
        self.assertEqual(record['child_task_id'], 'actual-child-task')
        self.assertEqual(record['parent_task_id'], 'actual-parent-task')
        self.assertEqual(record['parent_delegate_call_id'], row.call_id)
        self.assertEqual(record['child_index'], 0)
        self.assertIsNone(record['allocated_sequence'])
        self.assertFalse(record['native_response_returned'])
        self.assertEqual(list(Path(self.directory.name).iterdir()), [])

    def test_attribution_refuses_client_without_actual_native_turn_before_exchange(self):
        row = self.child()
        client = self.owner.client(row.agent, _ROUTE)
        install_exchange_attribution(self.owner)
        token = _NATIVE_CLIENT.set(client)
        try:
            with self.assertRaisesRegex(DelegationRefusal, 'missing_actual_turn'):
                self.exchange.request([], [], request_kind='main')
        finally:
            _NATIVE_CLIENT.reset(token)
        self.assertEqual(self.owner.model_attribution, [])
        self.assertEqual(self.exchange.sequence, 0)

    def test_same_child_concurrent_turn_refused(self):
        row = self.child()
        with self.owner.turn(row.agent, 'first'):
            with self.assertRaisesRegex(DelegationRefusal, 'overlapping_same_child'):
                with self.owner.turn(row.agent, 'second'):
                    pass
            self.assertEqual(row.current_task_id, 'first')
        self.assertEqual(row.current_task_id, '')

    def test_initializing_child_metadata_core_not_parent_core(self):
        with self.owner.batch(self.root, 'call'):
            with self.owner.acquisition(self.root, 'call', 0) as row:
                self.owner.bind_initializing_agent(AgentFixture(), route())
                self.assertIs(self.owner.current_core(), row.core)
                self.assertIsNot(self.owner.current_core(), self.owner.root_core)


    def test_periodic_cancel_timeout_does_not_count_as_settled(self):
        row = self.child()
        release = threading.Event()
        runner = threading.Thread(target=lambda: release.wait(2), daemon=True)
        runner.start()
        handle = SimpleNamespace(_runner=runner, cancel=lambda wait: None)
        with self.owner.batch(self.root, 'native-parent-call'):
            self.owner.register_handle(handle)
        try:
            with self.assertRaises(BaseExceptionGroup) as caught:
                self.owner.settle()
            self.assertIn('periodic_callback_pending', str(caught.exception.exceptions[0]))
            self.assertFalse(row.agent.closed)
        finally:
            release.set()
            runner.join(1)
            self.assertFalse(runner.is_alive())

    def test_root_periodic_lease_not_registered_as_child_resource(self):
        from owned_original_delegation import _AGENT
        token = _AGENT.set((self.owner, self.root))
        try:
            self.owner.register_handle(object())
        finally:
            _AGENT.reset(token)
        self.assertEqual(self.owner.handles, [])


    def test_fixed_child_credential_pool_never_looks_up_live_credentials(self):
        delegate, _, _ = self.bindings()
        with self.owner.batch(self.root, 'call'):
            with self.owner.acquisition(self.root, 'call', 0):
                self.assertIsNone(delegate._resolve_child_credential_pool(
                    'custom', self.root, _ROUTE['base_url']))
                with self.assertRaisesRegex(DelegationRefusal, 'credential_pool_unapproved'):
                    delegate._resolve_child_credential_pool('openrouter', self.root,
                                                            'https://openrouter.ai')

    def test_private_compression_selector_returns_existing_child_owned_client(self):
        # Pure module-protocol fixture only, never native compression or a request.
        import original_compression_seam as seam
        from unittest.mock import patch
        a, b = self.child(0), self.child(1)
        feasibility_agents = []
        auxiliary = SimpleNamespace(call_llm=lambda **kwargs: None,
            resolve_provider_client=lambda task=None, provider=None, model=None,
                async_mode=False, raw_codex=False, is_vision=False,
                explicit_base_url=None, explicit_api_key=None, api_mode=None: None)
        conversation = SimpleNamespace(check_compression_model_feasibility=
                                        lambda agent: feasibility_agents.append(agent))
        compressor = SimpleNamespace(call_llm=None)
        agent_module = SimpleNamespace(auxiliary_client=auxiliary,
            context_compressor=compressor, conversation_compression=conversation)
        def abort(reason):
            raise DelegationRefusal(reason)
        with patch.dict(sys.modules, {'agent': agent_module}):
            seam.install_native_compression(self.owner.root_core, abort,
                                            client_selector=self.owner.current_core)
            for row in [a, b]:
                with self.owner.turn(row.agent, 'task-' + str(row.index)):
                    token = seam.MODEL_PHASE.set('compression')
                    try:
                        client = auxiliary._create_openai_client(
                            api_key=seam.KEY, base_url=seam.BASE_URL)
                        self.assertIsInstance(client, OwnedNativeRequestClient)
                        self.assertIs(client.agent, row.agent)
                        self.assertIs(client.core, row.core)
                    finally:
                        seam.MODEL_PHASE.reset(token)
            with self.assertRaises(DelegationRefusal):
                auxiliary._create_openai_client(api_key=seam.KEY, base_url=seam.BASE_URL)
        self.assertEqual(self.exchange.sequence, 0)



class WorkerLifecycleControls(unittest.TestCase):
    def test_actual_launcher_fresh_opt_in_disables_undeclared_native_title_phase(self):
        from isolation import write_isolated_config
        tree = ast.parse((BASE / 'launch_hermes.py').read_text())
        block = next(node for node in ast.walk(tree) if isinstance(node, ast.If)
                     and any(isinstance(call, ast.Call) and isinstance(call.func, ast.Attribute)
                             and call.func.attr == 'write_text' for call in ast.walk(node)))
        with tempfile.TemporaryDirectory() as directory:
            profile = Path(directory) / 'fresh-profile'
            write_isolated_config(profile, model_profile=dict(supports_vision=False,
                context_length=258400, max_output_tokens=4096))
            environment = dict(args=SimpleNamespace(profile=str(profile), owned_native_delegation=True),
                               Path=Path, json=json)
            exec(compile(ast.Module(body=[block], type_ignores=[]), 'actual_opt_in_config', 'exec'), environment)
            config = json.loads((profile / 'config.yaml').read_text())
            self.assertEqual(config.get('auxiliary', {}).get('title_generation', {}).get('enabled'), False)
            self.assertEqual(config['auxiliary']['compression']['provider'], 'custom')
            self.assertEqual(config['delegation'], dict(max_spawn_depth=1, orchestrator_enabled=False))
            write_isolated_config(profile, model_profile=dict(supports_vision=False,
                context_length=258400, max_output_tokens=4096))
            before = (profile / 'config.yaml').read_bytes()
            environment['args'].owned_native_delegation = False
            exec(compile(ast.Module(body=[block], type_ignores=[]), 'actual_default_config', 'exec'), environment)
            self.assertEqual((profile / 'config.yaml').read_bytes(), before)

    """Internal lifecycle protocol controls; no native Hermes retirement credit."""

    def setUp(self):
        from contextlib import contextmanager
        from owned_original_delegation import WorkerChildOwners
        self.events = []
        test = self

        class Resources:
            def acquire(self, binding):
                test.events.append(('acquire', dict(binding)))

            @contextmanager
            def context(self, binding):
                session = binding['child_session_id']
                test.events.append(('enter', session))
                try:
                    yield
                finally:
                    test.events.append(('leave', session))

            def retire(self, binding, *, deadline):
                test.events.append(('retire', dict(binding)))
                return dict(native_resources_retired=True)

        self.manager = WorkerChildOwners('root', Resources())
        self.binding = dict(parent_session_id='root', parent_task_id='root',
                            parent_delegate_call_id='call-1', child_index=0,
                            child_session_id='child-session', child_task_id='child-task')

    def test_acquisition_context_and_single_retirement(self):
        acquired = self.manager.acquire(self.binding)
        self.assertEqual(acquired['event'], 'acquired')
        with self.manager.dispatch(self.binding, 'child-task'):
            self.assertEqual(self.events[-1], ('enter', 'child-session'))
        self.assertEqual(self.events[-1], ('leave', 'child-session'))
        self.assertEqual(self.manager.retire(self.binding)['event'], 'retired')
        with self.assertRaisesRegex(ValueError, 'duplicate_retirement'):
            self.manager.retire(self.binding)
        with self.assertRaisesRegex(ValueError, 'dispatch_not_owned'):
            with self.manager.dispatch(self.binding, 'child-task'):
                self.fail('retired child dispatched')

    def test_wrong_parent_missing_binding_and_cross_child_refused(self):
        bad = dict(self.binding, parent_task_id='unrelated')
        with self.assertRaises(ValueError):
            self.manager.acquire(bad)
        self.assertEqual(self.events, [])
        self.manager.acquire(self.binding)
        for binding, task in ((None, 'child-task'), (self.binding, 'other-task'),
                              (dict(self.binding, child_index=1), 'child-task')):
            with self.subTest(binding=binding, task=task), self.assertRaises(ValueError):
                with self.manager.dispatch(binding, task):
                    self.fail('foreign identity dispatched')
        self.assertEqual(len(self.events), 1)

    def test_acquire_failure_retains_known_identity(self):
        def fail(binding):
            raise OSError('controlled-acquisition-failure')
        self.manager.runtime.acquire = fail
        with self.assertRaisesRegex(OSError, 'controlled-acquisition-failure'):
            self.manager.acquire(self.binding)
        row = self.manager.rows['child-task']
        self.assertNotEqual(row['state'], 'active')
        self.assertEqual(row['binding'], self.binding)
        with self.assertRaises(ValueError):
            self.manager.acquire(self.binding)

    def test_failed_retirement_never_grants_receipt(self):
        self.manager.acquire(self.binding)
        self.manager.runtime.retire = lambda binding, **kwargs: dict(native_resources_retired=False)
        with self.assertRaisesRegex(ValueError, 'retirement_receipt_unproven'):
            self.manager.retire(self.binding)
        self.assertEqual(self.manager.rows['child-task']['state'], 'retained')
        self.assertFalse(any(row['event'] == 'retired' for row in self.manager.receipts))

    def test_fresh_profile_refuses_supplied_incompatible_config_without_mutation(self):
        from launch_hermes import require_fresh_delegation_profile
        with tempfile.TemporaryDirectory() as directory:
            profile = Path(directory) / 'profile'
            require_fresh_delegation_profile(profile)
            profile.mkdir()
            require_fresh_delegation_profile(profile)
            config = profile / 'config.yaml'
            before = b'{"delegation":{"max_spawn_depth":3,"orchestrator_enabled":true}}'
            config.write_bytes(before)
            with self.assertRaisesRegex(ValueError, 'requires_fresh_profile'):
                require_fresh_delegation_profile(profile)
            self.assertEqual(config.read_bytes(), before)
            alias = Path(directory) / 'alias'
            alias.symlink_to(profile, target_is_directory=True)
            with self.assertRaises(ValueError):
                require_fresh_delegation_profile(alias)

    def test_kernel_thread_capture_preserves_actual_threads_and_excludes_reaper(self):
        from owned_original_delegation import install_kernel_thread_capture
        entered, release = threading.Event(), threading.Event()
        def rpc(kernel):
            entered.set()
            release.wait(1)
        def stdout(kernel):
            release.wait(1)
        def stderr(kernel):
            release.wait(1)
        def reaper():
            pass
        module = SimpleNamespace(threading=threading, _rpc_forever=rpc,
                                 _stdout_reader=stdout, _stderr_reader=stderr)
        captured = []
        kernel = object()
        install_kernel_thread_capture(module, lambda actual, worker: captured.append((actual, worker)))
        workers = [module.threading.Thread(target=target, args=(kernel,), daemon=True)
                   for target in (rpc, stdout, stderr)]
        shared = module.threading.Thread(target=reaper, daemon=True)
        self.assertEqual([row[0] for row in captured], [kernel] * 3)
        self.assertEqual([row[1] for row in captured], workers)
        try:
            for worker in [*workers, shared]:
                worker.start()
            self.assertTrue(entered.wait(1))
            self.assertEqual(len(captured), 3)
            self.assertTrue(all(isinstance(worker, threading.Thread) for worker in workers))
        finally:
            release.set()
            for worker in [*workers, shared]:
                worker.join(1)
        self.assertFalse(any(worker.is_alive() for worker in [*workers, shared]))
        self.assertIs(module.threading.Lock, threading.Lock)

    def test_blocked_worker_retirement_is_bounded_and_retained(self):
        from owned_original_delegation import WorkerChildOwners
        release = threading.Event()
        self.manager.cleanup_seconds = .02
        def blocked(binding, **kwargs):
            release.wait(2)
            return dict(native_resources_retired=True)
        self.manager.runtime.retire = blocked
        self.manager.acquire(self.binding)
        start = time.monotonic()
        try:
            with self.assertRaisesRegex(ValueError, 'retirement_worker_retained'):
                self.manager.retire(self.binding)
            self.assertLess(time.monotonic() - start, .5)
            row = self.manager.rows['child-task']
            self.assertEqual(row['state'], 'retained')
            self.assertTrue(row['retirement_worker'].is_alive())
            with self.assertRaisesRegex(ValueError, 'retirement_worker_retained'):
                self.manager.retire(self.binding)
            self.assertFalse(any(row['event'] == 'retired' for row in self.manager.receipts))
        finally:
            release.set()
            self.manager.rows['child-task']['retirement_worker'].join(1)
        self.assertFalse(self.manager.rows['child-task']['retirement_worker'].is_alive())
        self.assertEqual(self.manager.rows['child-task']['state'], 'retained')

    def test_exception_during_dispatch_cleans_known_resources_but_withholds_success(self):
        self.manager.acquire(self.binding)
        with self.assertRaisesRegex(OSError, 'controlled-inflight-acquisition-failure'):
            with self.manager.dispatch(self.binding, 'child-task'):
                raise OSError('controlled-inflight-acquisition-failure')
        with self.assertRaisesRegex(ValueError, 'dispatch_resource_acquisition_unproven'):
            self.manager.retire(self.binding)
        self.assertEqual(self.events[-1], ('retire', self.binding))
        self.assertEqual(self.manager.rows['child-task']['state'], 'retained')
        self.assertFalse(any(row['event'] == 'retired' for row in self.manager.receipts))

    def test_real_socket_retirement_uses_shared_deadline_not_default_transport_timeout(self):
        import os
        from tool_broker import DispatcherProxy, ParentToolBroker
        entered, release = threading.Event(), threading.Event()
        class WorkerFixture:
            delegation_root_task_id = 'root'
            def native_child_event(self, event, binding, **kwargs):
                entered.set()
                if not release.wait(2):
                    raise RuntimeError('controlled-retirement-release-missing')
                return dict(event='retired', binding=binding, native_resources_retired=True)
            def close(self, **kwargs):
                release.set()
        broker = ParentToolBroker(WorkerFixture())
        broker.start()
        proxy = DispatcherProxy(os.dup(broker.child.fileno()), timeout=120)
        proxy.native_child_context = lambda: self.binding
        start = time.monotonic()
        try:
            with self.assertRaises(TimeoutError):
                proxy.native_child_event('retire', self.binding,
                                         cleanup_deadline=time.monotonic() + .03)
            self.assertTrue(entered.is_set())
            self.assertLess(time.monotonic() - start, .5)
            self.assertEqual(proxy.native_child_receipts, [])
            self.assertEqual(proxy.channel.gettimeout(), 120)
        finally:
            broker.close(deadline=time.monotonic() + 2)
            proxy.channel.close()
        self.assertFalse(broker.thread.is_alive())

    def test_expired_worker_cleanup_refuses_before_native_retire_admission(self):
        self.manager.acquire(self.binding)
        before = list(self.events)
        with self.assertRaisesRegex(ValueError, 'cleanup_deadline_exhausted'):
            self.manager.retire(self.binding, cleanup_deadline=time.monotonic() - 1)
        self.assertEqual(self.events, before)
        self.assertEqual(self.manager.rows['child-task']['state'], 'active')
        self.assertNotIn('retirement_worker', self.manager.rows['child-task'])

    def test_real_broker_socket_exact_lifecycle_and_default_refusal(self):
        import os
        from tool_broker import DispatcherProxy, ParentToolBroker
        manager = self.manager

        class WorkerFixture:
            delegation_root_task_id = 'root'
            def native_child_event(self, event, binding, **kwargs):
                return getattr(manager, event)(binding, **kwargs)
            def close(self, **kwargs):
                pass

        broker = ParentToolBroker(WorkerFixture())
        broker.start()
        proxy = DispatcherProxy(os.dup(broker.child.fileno()), timeout=2)
        try:
            with self.assertRaisesRegex(ValueError, 'not opted in'):
                proxy.native_child_event('acquire', self.binding)
            proxy.native_child_context = lambda: self.binding
            self.assertEqual(proxy.native_child_event('acquire', self.binding)['event'], 'acquired')
            self.assertEqual(proxy.native_child_event('retire', self.binding, cleanup_deadline=time.monotonic() + 1)['event'], 'retired')
            self.assertEqual(len(proxy.native_child_receipts), 2)
            self.assertEqual(proxy.sequence, 2)
        finally:
            proxy.channel.close()
            broker.close(deadline=time.monotonic() + 2)
        self.assertFalse(broker.thread.is_alive())

    def test_default_and_unbounded_opt_in_fail_closed(self):
        from owned_original_delegation import validate_opt_in
        self.assertFalse(validate_opt_in(False, owned=False, contained=False,
                                        mode='tools', max_calls=128, seconds=1800))
        valid = dict(owned=True, contained=True, mode='full-loop', max_calls=24, seconds=900)
        self.assertTrue(validate_opt_in(True, **valid))
        for key, value in (('owned', False), ('contained', False), ('mode', 'tools'),
                           ('max_calls', 25), ('seconds', 901), ('seconds', float('nan'))):
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                validate_opt_in(True, **dict(valid, **{key: value}))


if __name__ == '__main__':
    unittest.main(verbosity=2)
