# SPDX-License-Identifier: MIT
"""Bounded owner controls; these are not original native-loop qualification."""
import tempfile
import subprocess
import sys
import json
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch

import owned_original_model_exchange as exchange
from owned_original_model_exchange import (
    OwnedOriginalModelExchange, OriginalOwnedRetirementUnproven, _Operation,
    _read_snapshot, _NATIVE_CLIENT,
)


class OwnerBoundsTest(unittest.TestCase):
    def owner(self, directory):
        return OwnedOriginalModelExchange(directory, 'bounded-control',
            phases=['main'], deadline=time.monotonic() + 1,
            timeout=.05, retirement_timeout=.03)

    def operation(self):
        class Client:
            closed = threading.Event()
            scope = type('Scope', (), {'reason': None})()
            def cancelled(self):
                return False
        return _Operation(1, 'a' * 64, Client(), 'main')

    def test_unhashable_phase_is_rejected_as_declaration(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(ValueError):
                OwnedOriginalModelExchange(directory, 'control', phases=['main', []],
                                           deadline=time.monotonic() + 1)
            for deadline in (float('nan'),float('inf'),True):
                with self.assertRaises(ValueError):
                    OwnedOriginalModelExchange(directory,'control',phases=['main'],deadline=deadline)

    def test_existing_ack_after_deadline_cannot_mark_request_timely(self):
        with tempfile.TemporaryDirectory() as directory:
            owner, operation = self.owner(directory), self.operation()
            Path(directory, 'model-000001.retired.json').write_text('{}')
            with patch.object(owner, '_validate_canonical'):
                owner._await_ack(operation, time.monotonic() - .1)
            self.assertTrue(operation.deadline_expired)
            self.assertTrue(operation.cancelled)
            self.assertTrue(Path(directory, 'model-000001.cancel.json').exists())

    def test_retirement_uses_given_deadline_without_second_grace(self):
        cases = (
            ('ordinary', 0.0, .01, 0.0, [call(.01)]),
            ('overshoot', 0.0, .01, .1, [call(.01)]),
            ('expired', 1.0, 1.0, 0.0, []),
        )
        for name, start, retirement_deadline, overshoot, expected_sleeps in cases:
            with self.subTest(case=name), tempfile.TemporaryDirectory() as directory:
                owner, operation = self.owner(directory), self.operation()
                now = start
                reads_without_advance = 0

                def monotonic():
                    nonlocal reads_without_advance
                    reads_without_advance += 1
                    self.assertLessEqual(reads_without_advance, 4,
                                         'Retirement polled without advancing its clock')
                    return now

                def advance(delay):
                    nonlocal now, reads_without_advance
                    previous = now
                    now += delay
                    if clock.sleep.call_count == 1:
                        now += overshoot
                    if now > previous:
                        reads_without_advance = 0

                clock = Mock(spec_set=['monotonic', 'sleep'])
                clock.monotonic.side_effect = monotonic
                clock.sleep.side_effect = advance
                off_clock_wait = Mock(side_effect=AssertionError('Off-clock retirement wait'))
                # Cover direct imports of real sleep as well as calls via the time module.
                sleep_aliases = {
                    alias: off_clock_wait
                    for alias, value in vars(exchange).items()
                    if value is time.sleep
                }
                with (
                    patch.object(exchange, 'time', clock),
                    patch.dict(vars(exchange), sleep_aliases),
                    patch.object(time, 'sleep', off_clock_wait),
                    patch.object(threading.Event, 'wait', off_clock_wait),
                    self.assertRaises(OriginalOwnedRetirementUnproven) as raised,
                ):
                    owner._await_ack(operation, start, retirement_deadline=retirement_deadline)

                self.assertEqual(raised.exception.cause, 'ack_missing')
                self.assertEqual(clock.sleep.call_args_list, expected_sleeps)
                self.assertTrue(operation.cancelled)
                # Check the total after the trace so extra grace shows every requested wait.
                self.assertLessEqual(clock.monotonic.call_count, 4)

    def test_response_projection_does_not_reset_request_deadline(self):
        with tempfile.TemporaryDirectory() as directory:
            owner, operation = self.owner(directory), self.operation()
            operation.request_deadline = time.monotonic() - .1
            Path(directory, 'model-000001.response.json').write_text('{}')
            with self.assertRaises(TimeoutError):
                owner._response(operation)

    def test_concurrent_cancel_publishers_share_exact_atomic_write_owner(self):
        with tempfile.TemporaryDirectory() as directory:
            owner, operation = self.owner(directory), self.operation()
            first=threading.Event();release=threading.Event();entries=[]
            from owned_original_model_exchange import _publish_cancel as write
            def observed_write(path,value):
                entries.append(threading.get_ident())
                if len(entries)==1:
                    first.set()
                    if not release.wait(1): raise AssertionError('Fixture release missing')
                return write(path,value)
            with patch('owned_original_model_exchange._publish_cancel',side_effect=observed_write):
                one=threading.Thread(target=owner._cancel,args=(operation,));one.start()
                self.assertTrue(first.wait(1))
                two=threading.Thread(target=owner._cancel,args=(operation,));two.start()
                time.sleep(.01)
                self.assertEqual(len(entries),1)
                release.set();one.join(1);two.join(1)
                self.assertFalse(one.is_alive() or two.is_alive())
            self.assertEqual(json.loads(Path(directory,'model-000001.cancel.json').read_text())['request_sha256'],operation.digest)
            self.assertFalse(Path(directory,'model-000001.cancel.json.tmp').exists())

    def test_distinct_cancel_actors_replace_unique_temporary_files(self):
        with tempfile.TemporaryDirectory() as directory:
            owners=[self.owner(directory),self.owner(directory)]
            barrier=threading.Barrier(2);errors=[];temporary_names=[]
            from owned_original_model_exchange import os as actual_os
            replace=actual_os.replace
            def concurrent_replace(source,target):
                temporary_names.append(str(source))
                barrier.wait(timeout=1)
                return replace(source,target)
            def cancel(owner):
                try: owner._cancel(self.operation())
                except BaseException as error: errors.append(type(error).__name__)
            with patch('owned_original_model_exchange.os.replace',side_effect=concurrent_replace):
                threads=[threading.Thread(target=cancel,args=(owner,)) for owner in owners]
                for thread in threads: thread.start()
                for thread in threads: thread.join(2)
            self.assertFalse(any(thread.is_alive() for thread in threads))
            self.assertEqual(errors,[])
            self.assertEqual(len(set(temporary_names)),2)
            self.assertEqual(list(Path(directory).glob('*.tmp')),[])
            self.assertEqual(json.loads(Path(directory,'model-000001.cancel.json').read_text())['request_sha256'],'a'*64)

    def test_snapshot_rejects_oversize_and_symlink(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory, 'source.json')
            path.write_bytes(b'{}' + b' ' * 20)
            with self.assertRaises(ValueError):
                _read_snapshot(path, 8)
            link = Path(directory, 'link.json')
            link.symlink_to(path)
            with self.assertRaises(OSError):
                _read_snapshot(link, 100)


class PhysicalCounterpartyTest(unittest.TestCase):
    def test_actual_child_reaped_and_malformed_arguments_preserved(self):
        from owned_original_model_exchange import OwnedNativeRequestClient
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cli = root / 'synthetic-cli'
            cli.write_text('#!' + sys.executable + '\n' + """import json,sys
sys.stdin.read()
reply={'content':'controlled', 'complete':False,'tool_calls':[{'name':'read_file','arguments_json':'{malformed'}]}
print(json.dumps({'type':'item.completed','item':{'type':'agent_message','text':json.dumps(reply)}}))
print(json.dumps({'type':'turn.completed','usage':{'input_tokens':11,'cached_input_tokens':0,'output_tokens':3}}))
""")
            cli.chmod(0o700)
            counterparty = Path(__file__).resolve().parents[1] / 'research_reasoner/owned_request_test_counterparty.py'
            driver = subprocess.Popen([sys.executable, str(counterparty), directory,
                '--cli', str(cli), '--phases', 'main', '--seconds', '30'],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            owner = OwnedOriginalModelExchange(root, 'physical-control', phases=['main'],
                deadline=time.monotonic()+30, timeout=30)
            agent = type('FixtureAgent', (), {'is_interrupted':False})()
            client = OwnedNativeRequestClient(owner, None, agent)
            client.scope = type('FixtureScope', (), {'reason':None})()
            token = _NATIVE_CLIENT.set(client)
            try:
                # Private fixture binding tests transport only, not native provenance.
                try:
                    result = owner.request([{'role':'user','content':'controlled'}], [{'type':'function','function':{'name':'read_file','parameters':{'type':'object','properties':{}}}}], request_kind='main')
                except RuntimeError as error:
                    self.fail(str(error) + ':' + str(owner.retirement_receipts[0]['failure']))
                self.assertEqual(result['tool_calls'][0]['arguments_json'], '{malformed')
                ack = owner.retirement_receipts[0]
                self.assertTrue(ack['direct_child_reaped'])
                self.assertFalse(Path('/proc', str(ack['owned_pid'])).exists())
                self.assertEqual(owner.receipts[0]['canonical_ledger_sha256'],
                    __import__('hashlib').sha256((root/'reasoner-ledger.json').read_bytes()).hexdigest())
                owner.retire()
            finally:
                _NATIVE_CLIENT.reset(token)
                (root/'terminal.json').write_text(json.dumps({'version':1,'run_id':'physical-control','operation':'terminal','payload':{'status':'completed'}}))
                try:
                    output, error = driver.communicate(timeout=30)
                except subprocess.TimeoutExpired:
                    driver.kill()
                    output, error = driver.communicate()
                self.assertEqual(driver.returncode, 0, error.decode()[:200])


if __name__ == '__main__':
    unittest.main()
