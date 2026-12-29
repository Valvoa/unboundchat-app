# SPDX-License-Identifier: MIT
import os
import hashlib
import json
import tempfile
from pathlib import Path
import sys
import unittest
import threading
import errno
import time
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
import tool_broker as broker_module
from tool_broker import DispatcherProxy, ParentToolBroker
from filesystem_policy import EvaluationFilesystemPolicy
from local_source_observer import arguments_sha256, PDF_WITNESS_CONTRACT
import network_delivery_ack
from network_delivery_ack import content_digest, native_serialized_content


class Worker:
    def __init__(self):
        self.calls = []
        self.closed = False
        self.refusals = []

    def call(self, name, arguments, run_id, tool_call_id, **kwargs):
        self.calls.append((name, arguments, run_id, tool_call_id, kwargs))
        return '{"actual_transport_fixture": true}'

    def refuse(self, name, arguments, run_id, tool_call_id):
        self.refusals.append((name, tool_call_id))
        return json.dumps(dict(error='Evaluation filesystem scope refused this tool call',
            code='evaluation_filesystem_scope_denied'))

    def close(self):
        self.closed = True


class ToolBrokerTest(unittest.TestCase):
    def setUp(self):
        # Socket/identity controls use a deterministic serialization boundary.
        # Actual pinned upstream serialization is checked by native graph controls.
        def serialize_fixture(tool_name, output, tool_call_id):
            return output
        self.serializer = patch.object(network_delivery_ack,
            'native_serialized_content', serialize_fixture)
        self.local_serializer = patch(__name__ + '.native_serialized_content',
            serialize_fixture)
        self.serializer.start()
        self.local_serializer.start()
        self.addCleanup(self.serializer.stop)
        self.addCleanup(self.local_serializer.stop)

    @staticmethod
    def _batch_pdf_witnesses(name, arguments, tool_call_id, result, outputs):
        code_sha = hashlib.sha256(arguments['code'].encode()).hexdigest()
        outer_output = json.loads(result)['output']
        witnesses = []
        for index, output in enumerate(outputs, 1):
            digest = hashlib.sha256(output.encode()).hexdigest()
            witnesses.append(dict(contract_version=PDF_WITNESS_CONTRACT,
                actual_parent_tool_call_id=tool_call_id, parent_tool=name,
                parent_arguments_sha256=arguments_sha256(arguments),
                parent_code_sha256=code_sha, outer_tool=name,
                outer_arguments_sha256=arguments_sha256(arguments),
                outer_code_sha256=code_sha,
                native_terminal_arguments_sha256=hashlib.sha256(
                    f'page-{index}'.encode()).hexdigest(),
                source_path=f'/chat/page-{index}.pdf',
                first_page=index, last_page=index,
                outer_dispatch_successful=True,
                native_terminal_successful=True,
                native_output_delivered_in_outer_result=True,
                native_output_delivery_kind='exact_bounded_json_string_leaf',
                outer_result_output_sha256=hashlib.sha256(
                    outer_output.encode()).hexdigest(),
                outer_result_body_sha256=content_digest(result),
                complete_native_output_joined_to_outer_result=True,
                complete_native_output_sha256=digest,
                complete_native_output_bytes=len(output.encode())))
        return witnesses

    def test_pdf_witness_requires_exact_next_main_tool_body(self):
        worker = Worker()
        worker.receipts = []
        output = 'complete selected page text'
        result = json.dumps(dict(status='success', exit_code=0, output=output,
            stdout_truncated=False, stdout_bytes_omitted=0))
        def call(name, arguments, run_id, tool_call_id, **kwargs):
            worker.calls.append((name, arguments, run_id, tool_call_id, kwargs))
            digest = hashlib.sha256(output.encode()).hexdigest()
            code_sha = hashlib.sha256(arguments['code'].encode()).hexdigest()
            witness = dict(contract_version=PDF_WITNESS_CONTRACT,
                actual_parent_tool_call_id=tool_call_id, parent_tool=name,
                parent_arguments_sha256=arguments_sha256(arguments),
                parent_code_sha256=code_sha, outer_tool=name,
                outer_arguments_sha256=arguments_sha256(arguments),
                outer_code_sha256=code_sha,
                outer_dispatch_successful=True,
                native_terminal_successful=True,
                native_output_delivered_in_outer_result=True,
                native_output_delivery_kind='exact_raw_outer_output',
                outer_result_output_sha256=digest,
                outer_result_body_sha256=content_digest(result),
                complete_native_output_joined_to_outer_result=True,
                complete_native_output_sha256=digest,
                complete_native_output_bytes=len(output.encode()))
            worker.receipts.append(dict(
                fixed_terminal_pdf_witness_receipts=[witness]))
            return result
        worker.call = call
        broker = ParentToolBroker(worker)
        proxy = DispatcherProxy(os.dup(broker.child.fileno()), timeout=2)
        broker.start()
        args = dict(code='print exact page')
        try:
            actual = proxy('execute_code', args, 'run', 'pdf-outer')
            proxy.observe_guardrail_transform('execute_code', 'pdf-outer', actual, actual)
            message = dict(role='tool', tool_call_id='pdf-outer',
                content=native_serialized_content('execute_code', actual, 'pdf-outer'))
            proxy.acknowledge_messages([message], model_request_sequence=2,
                                       request_kind='compression')
            self.assertEqual(proxy.pdf_delivery_receipts, [])
            proxy.acknowledge_messages([message], model_request_sequence=3,
                                       request_kind='main')
            self.assertEqual(proxy.pdf_delivery_receipts[0]['tool_call_id'], 'pdf-outer')
            self.assertTrue(proxy.pdf_delivery_receipts[0][
                'actual_tool_result_delivered_to_main'])
        finally:
            proxy.channel.close()
            broker.close()

    def test_incomplete_pdf_witness_preserves_actual_native_result(self):
        worker = Worker()
        worker.receipts = []

        def call(name, arguments, run_id, tool_call_id, **kwargs):
            worker.calls.append((name, arguments, run_id, tool_call_id, kwargs))
            scenario = arguments['code']
            result = json.dumps(dict(status='success', exit_code=0,
                output='nonqualifying native result: ' + scenario,
                stdout_truncated=scenario == 'truncation',
                stdout_bytes_omitted=1 if scenario == 'truncation' else 0))
            worker.receipts.append(dict(fixed_terminal_pdf_witness_receipts=[{
                'contract_version': PDF_WITNESS_CONTRACT,
                'actual_parent_tool_call_id': tool_call_id,
                'native_terminal_successful': scenario == 'printed_hash',
                'outer_dispatch_successful': True,
                'native_output_delivered_in_outer_result': False,
                'source_stable': scenario != 'source_mutation',
                'fixed_utility_stable': scenario != 'utility_mismatch',
                'successful_exit_code': 1 if scenario == 'nonzero' else 0,
                'complete_native_output_joined_to_outer_result': False,
            }]))
            return result

        worker.call = call
        broker = ParentToolBroker(worker)
        proxy = DispatcherProxy(os.dup(broker.child.fileno()), timeout=2)
        broker.start()
        try:
            for scenario in ['printed_hash', 'source_mutation',
                             'utility_mismatch', 'nonzero', 'truncation']:
                actual = proxy('execute_code', {'code': scenario}, 'run',
                               'pdf-' + scenario)
                expected = json.dumps(dict(status='success', exit_code=0,
                    output='nonqualifying native result: ' + scenario,
                    stdout_truncated=scenario == 'truncation',
                    stdout_bytes_omitted=1 if scenario == 'truncation' else 0))
                self.assertEqual(actual, expected)
            self.assertIsNone(proxy.pdf_deliveries)
            self.assertEqual(proxy.pdf_delivery_receipts, [])
        finally:
            proxy.channel.close()
            broker.close()

    def test_batch_pdf_witnesses_share_one_outer_frame_and_main_publication(self):
        outputs = ['complete page one', 'complete page two',
                   'complete page three', 'complete page four']
        result = json.dumps(dict(status='success', exit_code=0,
            output=json.dumps(outputs), stdout_truncated=False,
            stdout_bytes_omitted=0))
        for count in [4, 3]:
            worker = Worker()
            worker.receipts = []
            def call(name, arguments, run_id, tool_call_id, **kwargs):
                worker.receipts.append(dict(
                    fixed_terminal_pdf_witness_receipts=self._batch_pdf_witnesses(
                        name, arguments, tool_call_id, result, outputs)[:count]))
                return result
            worker.call = call
            broker = ParentToolBroker(worker)
            proxy = DispatcherProxy(os.dup(broker.child.fileno()), timeout=2)
            broker.start()
            identity = f'pdf-batch-{count}'
            try:
                actual = proxy('execute_code', {'code': 'print page array'},
                               'run', identity)
                self.assertEqual(actual, result)
                message = dict(role='tool', tool_call_id=identity,
                    content=native_serialized_content(
                        'execute_code', actual, identity))
                proxy.acknowledge_messages([message], model_request_sequence=2,
                                           request_kind='main')
                receipt = proxy.pdf_delivery_receipts[0]
                self.assertEqual(len(receipt['complete_native_outputs']), count)
                self.assertTrue(receipt['actual_main_request_published'])
            finally:
                proxy.channel.close()
                broker.close()

    def test_batch_pdf_rejects_foreign_duplicate_child_and_duplicate_outer_frame(self):
        outputs = ['complete page one', 'complete page two',
                   'complete page three', 'complete page four']
        result = json.dumps(dict(status='success', exit_code=0,
            output=json.dumps(outputs), stdout_truncated=False,
            stdout_bytes_omitted=0))
        for scenario in ['foreign', 'duplicate-child']:
            worker = Worker()
            worker.receipts = []
            def call(name, arguments, run_id, tool_call_id, **kwargs):
                witnesses = self._batch_pdf_witnesses(
                    name, arguments, tool_call_id, result, outputs)
                if scenario == 'foreign':
                    witnesses[0]['actual_parent_tool_call_id'] = 'foreign-parent'
                else:
                    witnesses.append(dict(witnesses[0]))
                worker.receipts.append(dict(
                    fixed_terminal_pdf_witness_receipts=witnesses))
                return result
            worker.call = call
            broker = ParentToolBroker(worker)
            proxy = DispatcherProxy(os.dup(broker.child.fileno()), timeout=2)
            broker.start()
            try:
                with self.assertRaises(ValueError):
                    proxy('execute_code', {'code': 'print page array'}, 'run',
                          'pdf-batch-invalid')
            finally:
                proxy.channel.close()
                broker.close()

        worker = Worker()
        worker.receipts = []
        def call(name, arguments, run_id, tool_call_id, **kwargs):
            worker.receipts.append(dict(
                fixed_terminal_pdf_witness_receipts=self._batch_pdf_witnesses(
                    name, arguments, tool_call_id, result, outputs)))
            return result
        worker.call = call
        broker = ParentToolBroker(worker)
        proxy = DispatcherProxy(os.dup(broker.child.fileno()), timeout=2)
        broker.start()
        try:
            actual = proxy('execute_code', {'code': 'print page array'}, 'run',
                           'pdf-duplicate-frame')
            self.assertEqual(actual, result)
            with self.assertRaisesRegex(ValueError, 'Ambiguous native dispatch'):
                proxy('execute_code', {'code': 'print page array'}, 'run',
                      'pdf-duplicate-frame')
        finally:
            proxy.channel.close()
            broker.close()

    def test_forged_claimed_complete_pdf_witness_is_refused(self):
        worker = Worker()
        worker.receipts = []
        result = json.dumps(dict(status='success', exit_code=0,
            output='claimed complete', stdout_truncated=False,
            stdout_bytes_omitted=0))

        def call(name, arguments, run_id, tool_call_id, **kwargs):
            worker.receipts.append(dict(fixed_terminal_pdf_witness_receipts=[{
                'contract_version': PDF_WITNESS_CONTRACT,
                'actual_parent_tool_call_id': 'foreign-parent',
                'complete_native_output_joined_to_outer_result': True,
            }]))
            return result

        worker.call = call
        broker = ParentToolBroker(worker)
        proxy = DispatcherProxy(os.dup(broker.child.fileno()), timeout=2)
        broker.start()
        try:
            with self.assertRaisesRegex(ValueError, 'differs from outer dispatch'):
                proxy('execute_code', {'code': 'forged'}, 'run', 'pdf-forged')
        finally:
            proxy.channel.close()
            broker.close()

    def test_successful_shutdown_state_publication_cannot_race_send_error(self):
        dispatched, shutdown_done = threading.Event(), threading.Event()
        release_shutdown, send_failed = threading.Event(), threading.Event()
        worker = Worker()
        def call(*args, **kwargs):
            dispatched.set()
            self.assertTrue(shutdown_done.wait(2))
            return 'actual dispatch result'
        worker.call = call
        broker = ParentToolBroker(worker)
        actual_socket = broker.parent
        class HeldShutdown:
            def shutdown(self, how):
                actual_socket.shutdown(how)
                shutdown_done.set()
                if not release_shutdown.wait(2):
                    raise RuntimeError('fixture shutdown release missing')
            def __getattr__(self, name):
                return getattr(actual_socket, name)
        broker.parent = HeldShutdown()
        actual_send = broker_module.send
        def observed_send(channel, value):
            try:
                actual_send(channel, value)
            except OSError as error:
                self.assertEqual(error.errno, errno.EPIPE)
                send_failed.set()
                raise
        with patch.object(broker_module, 'send', observed_send):
            broker.start()
            actual_send(broker.child, dict(version=1,sequence=1,
                operation='dispatch',name='read_file',arguments={},run_id='run',
                tool_call_id='shutdown-publication'))
            self.assertTrue(dispatched.wait(1))
            closer = threading.Thread(target=broker.close)
            closer.start()
            try:
                self.assertTrue(send_failed.wait(1))
                broker.thread.join(.1)
                self.assertTrue(broker.thread.is_alive())
                self.assertIsNone(broker.failure)
            finally:
                release_shutdown.set()
                closer.join(2)
        self.assertFalse(closer.is_alive())
        self.assertFalse(broker.thread.is_alive())
        self.assertIsNone(broker.failure)

    def test_owned_close_during_receive_invalidates_fd_without_failure(self):
        entered, release = threading.Event(), threading.Event()
        worker = Worker()
        broker = ParentToolBroker(worker)
        real_receive = broker_module.receive
        def held_receive(channel):
            entered.set()
            self.assertTrue(release.wait(2))
            return real_receive(channel)
        failures = []
        def close():
            try:
                broker.close(deadline=time.monotonic()+2)
            except Exception as error:
                failures.append(error)
        # Worker fixture accepts the same bounded close API as the real client.
        worker.close = lambda **kwargs: setattr(worker, 'closed', True)
        with patch.object(broker_module, 'receive', held_receive):
            broker.start()
            self.assertTrue(entered.wait(1))
            closer = threading.Thread(target=close)
            closer.start()
            for _ in range(1000):
                if broker.parent.fileno() == -1:
                    break
                threading.Event().wait(.001)
            self.assertEqual(broker.parent.fileno(), -1)
            release.set()
            closer.join(2)
        self.assertFalse(closer.is_alive())
        self.assertEqual(failures, [])
        self.assertIsNone(broker.failure)
        broker.close()

    def test_worker_io_error_while_owned_close_remains_failure(self):
        entered, release = threading.Event(), threading.Event()
        worker = Worker()
        def call(*args, **kwargs):
            entered.set()
            self.assertTrue(release.wait(2))
            raise OSError(errno.EBADF, 'actual worker I/O failure')
        worker.call = call
        worker.close = lambda **kwargs: release.set()
        broker = ParentToolBroker(worker)
        broker.start()
        broker_module.send(broker.child, dict(version=1,sequence=1,
            operation='dispatch',name='read_file',arguments={},run_id='run',
            tool_call_id='worker-failure'))
        self.assertTrue(entered.wait(1))
        broker.close(deadline=time.monotonic()+2)
        self.assertEqual(broker.failure, 'OSError')

    def test_remote_abandon_during_dispatch_is_not_local_close(self):
        entered, release = threading.Event(), threading.Event()
        worker = Worker()
        def call(*args, **kwargs):
            entered.set()
            self.assertTrue(release.wait(2))
            return 'real dispatch completed after remote abandonment'
        worker.call = call
        broker = ParentToolBroker(worker)
        broker.start()
        broker_module.send(broker.child, dict(version=1,sequence=1,
            operation='dispatch',name='read_file',arguments={},run_id='run',
            tool_call_id='abandoned'))
        self.assertTrue(entered.wait(1))
        broker.child.close()
        release.set()
        broker.thread.join(2)
        self.assertFalse(broker.thread.is_alive())
        self.assertEqual(broker.failure, 'BrokenPipeError')
        broker.close()

    def test_retirement_timeout_retains_thread_then_same_owner_rejoins(self):
        entered, release = threading.Event(), threading.Event()
        worker = Worker()
        closes = []
        worker.close = lambda **kwargs: closes.append(True)
        broker = ParentToolBroker(worker)
        real_receive = broker_module.receive
        def held_receive(channel):
            entered.set()
            self.assertTrue(release.wait(2))
            return real_receive(channel)
        with patch.object(broker_module, 'receive', held_receive):
            broker.start()
            self.assertTrue(entered.wait(1))
            with self.assertRaisesRegex(RuntimeError, 'did not settle'):
                broker.close(deadline=time.monotonic()+.01)
            self.assertTrue(broker.thread.is_alive())
            release.set()
            broker.close(deadline=time.monotonic()+1)
        self.assertFalse(broker.thread.is_alive())
        self.assertEqual(closes, [True])
        self.assertIsNone(broker.failure)

    def test_concurrent_close_deadline_does_not_wait_for_other_owner(self):
        entered, release = threading.Event(), threading.Event()
        worker = Worker()
        closes = []
        def close(**kwargs):
            closes.append(True)
            entered.set()
            self.assertTrue(release.wait(2))
        worker.close = close
        broker = ParentToolBroker(worker)
        broker.start()
        first = threading.Thread(target=broker.close)
        first.start()
        self.assertTrue(entered.wait(1))
        try:
            started = time.monotonic()
            with self.assertRaisesRegex(RuntimeError, 'owner remains active'):
                broker.close(deadline=started+.01)
            self.assertLess(time.monotonic()-started, .5)
            self.assertTrue(first.is_alive())
        finally:
            release.set()
            first.join(2)
        broker.close()
        self.assertEqual(closes, [True])
        self.assertIsNone(broker.failure)

    def test_refusal_is_correlated_and_next_independent_call_dispatches(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workspace = root/'workspace'; workspace.mkdir()
            policy = EvaluationFilesystemPolicy(workspace, root/'corpus',
                contained_dispatch=True, workspace_namespace='virtual_chat_v2')
            worker = Worker()
            broker = ParentToolBroker(worker, filesystem_policy=policy)
            proxy = DispatcherProxy(os.dup(broker.child.fileno()), timeout=2)
            broker.start()
            try:
                result = json.loads(proxy('read_file', {'path':'/chat/../control'}, 'run', 'denied'))
                self.assertEqual(result['code'], 'evaluation_filesystem_scope_denied')
                self.assertEqual(worker.calls, [])
                proxy('read_file', {'path':'/chat/report.txt'}, 'run', 'retry')
                self.assertEqual(worker.calls[0][3], 'retry')
                self.assertEqual(broker.filesystem_refusal_receipts[0]['tool_call_id'], 'denied')
            finally:
                proxy.channel.close(); broker.close()
            self.assertIsNone(broker.failure)

    def test_exact_dispatch_context_and_correlated_result(self):
        worker = Worker()
        broker = ParentToolBroker(worker)
        proxy = DispatcherProxy(os.dup(broker.child.fileno()), timeout=2)
        broker.start()
        try:
            result = proxy('read_file', {'path': 'report.json'}, 'run', 'call-1',
                           skip_pre_tool_call_hook=True,
                           enabled_toolsets=['file'])
            self.assertEqual(result, '{"actual_transport_fixture": true}')
            self.assertEqual(worker.calls[0], ('read_file', {'path': 'report.json'},
                'run', 'call-1', {'dispatcher_context': {
                    'skip_pre_tool_call_hook': True, 'enabled_toolsets': ['file']}}))
        finally:
            proxy.channel.close()
            broker.close()
        self.assertTrue(worker.closed)
        self.assertIsNone(broker.failure)


if __name__ == '__main__':
    unittest.main()
