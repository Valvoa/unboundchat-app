# SPDX-License-Identifier: MIT
"""Bounded IPC and failed scoring evidence; no model or upstream dependencies."""
import copy
from contextlib import redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from score_hermes_task import score
import run_hermes_task
from tool_worker_client import OriginalToolWorker


class WorkerWriteRegressionTest(unittest.TestCase):
    def worker(self, owned=True, program='import time;time.sleep(10)'):
        worker = OriginalToolWorker.__new__(OriginalToolWorker)
        worker.owned_retirement = owned
        worker._owned_closed = threading.Event()
        worker._reader_done = threading.Event(); worker._reader_done.set()
        worker._reader_thread = None
        worker._retirement_lock = threading.Lock()
        worker._owned_retired = False
        worker._wakeup = os.pipe() if owned else None
        worker.timeout = .15
        worker.buffer = b''; worker.stderr_bytes = 0
        worker.process = subprocess.Popen([sys.executable, '-c', program],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        return worker

    def test_blocked_initialization_and_dispatch_writes_timeout(self):
        for owned in (False, True):
            for operation in ('initialize', 'tool_call'):
                with self.subTest(owned=owned, operation=operation):
                    worker = self.worker(owned)
                    outcomes = []
                    def write():
                        try: worker._write(dict(operation=operation, data='x' * 200_000))
                        except Exception as error: outcomes.append(type(error).__name__)
                    thread = threading.Thread(target=write)
                    thread.start()
                    try:
                        thread.join(.7)
                        self.assertFalse(thread.is_alive(), 'write exceeded configured deadline')
                        self.assertEqual(outcomes, ['TimeoutError'])
                    finally:
                        worker.close(); thread.join(1)
                    self.assertIsNotNone(worker.process.poll())
                    if owned: self.assertTrue(worker._owned_retired)

    def test_owned_close_wakes_writer_and_confirms_retirement(self):
        worker = self.worker()
        worker.timeout = 5
        started = threading.Event(); outcomes = []
        native_write = os.write
        def observed_write(fd, data):
            if fd == worker.process.stdin.fileno(): started.set()
            return native_write(fd, data)
        def write():
            try: worker._write(dict(data='x' * 200_000))
            except Exception as error: outcomes.append(type(error).__name__)
        with patch('tool_worker_client.os.write', side_effect=observed_write):
            thread = threading.Thread(target=write); thread.start()
            try:
                self.assertTrue(started.wait(.7), 'writer must use nonblocking os.write')
                worker.close(deadline=time.monotonic() + .7)
                thread.join(.2)
                self.assertFalse(thread.is_alive())
                self.assertEqual(outcomes, ['RuntimeError'])
                self.assertTrue(worker._owned_retired)
                self.assertIsNotNone(worker.process.poll())
            finally:
                worker.close(); thread.join(1)

    def test_write_and_read_share_deadline(self):
        worker = self.worker(program="import sys,time;time.sleep(.4);sys.stdin.buffer.readline();time.sleep(.4);print('{}',flush=True);time.sleep(1)")
        worker.timeout = .6
        try:
            worker._write(dict(data='x' * 200_000))
            with self.assertRaises(TimeoutError): worker._read()
        finally: worker.close()

    def test_large_request_is_complete_and_budget_is_preserved(self):
        worker = self.worker(program="import sys,json;v=json.loads(sys.stdin.buffer.readline());print(json.dumps({'length':len(v['data'])}),flush=True)")
        worker.timeout = 2
        try:
            worker._write(dict(data='x' * 200_000))
            self.assertEqual(worker._read(), dict(length=200_000))
            with self.assertRaisesRegex(ValueError, 'IPC budget'):
                worker._write(dict(data='x' * 2_000_001))
        finally: worker.close()


class ScoringRegressionTest(unittest.TestCase):
    def task(self, **oracles):
        return dict(id='synthetic', qualification=dict(scope='bounded_subquestion_not_whole_original',
            source_status='qualified', oracle_status='qualified'),
            oracles=dict(artifacts=[], readback_paths=[], **oracles))

    def scored(self, task, messages=None, mapping=None):
        return score(task, mapping or dict(artifact_paths={}),
            dict(result=dict(completed=True, failed=False, messages=messages or [])),
            dict(payload=dict(status='completed')))

    def test_malformed_arguments_fail_without_credit_or_transcript_mutation(self):
        for name in ('read_file', 'web_extract', 'terminal'):
            for arguments in ('{malformed', '[]', 'null', '1', '"text"',
                              '{"path":[]}', '{"urls":[{}]}', '{"value":NaN}'):
                with self.subTest(name=name, arguments=arguments):
                    task = self.task(required_tools=[name])
                    calls = [dict(id='bad', function=dict(name=name, arguments=arguments)),
                             dict(id='valid', function=dict(name='terminal', arguments='{}'))]
                    messages = [dict(role='assistant', tool_calls=calls),
                        dict(role='tool', tool_call_id='bad', content=json.dumps(dict(
                            content='sentinel', results=[dict(url='sentinel', content='sentinel')])))]
                    original = copy.deepcopy(messages)
                    # Invalid path/URL fields are relevant only to their respective tool.
                    if arguments == '{"path":[]}' and name != 'read_file': continue
                    if arguments == '{"urls":[{}]}' and name != 'web_extract': continue
                    scored = self.scored(task, messages)
                    self.assertEqual(scored['status'], 'failed')
                    self.assertIn('tool_arguments_invalid', scored['failures'])
                    self.assertEqual(messages, original)
                    self.assertEqual(scored['tool_call_count'], 1)
                    if name != 'terminal':
                        self.assertIn('required_tool_not_called:' + name, scored['failures'])

    def test_artifact_failures_and_binary_hash_only_oracles(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); path = root / 'report.json'
            mapping = dict(workspace_root=str(root), artifact_paths={'/chat/report.json': str(path)})
            task = self.task(); task['oracles']['artifacts'] = [dict(path='/chat/report.json', equals='expected')]
            path.write_bytes(b'\xff')
            scored = self.scored(task, mapping=mapping)
            self.assertIn('artifact_invalid_utf8:/chat/report.json', scored['failures'])
            task['oracles']['artifacts'][0] = dict(path='/chat/report.json', expected_sha256=hashlib.sha256(b'\xff').hexdigest())
            self.assertEqual(self.scored(task, mapping=mapping)['status'], 'passed')
            task['oracles']['artifacts'][0].update(contains_all=[], excludes_all=[])
            self.assertEqual(self.scored(task, mapping=mapping)['status'], 'passed')
            task['oracles']['artifacts'][0]['expected_sha256'] = '0' * 64
            self.assertIn('artifact_hash_mismatch:/chat/report.json', self.scored(task, mapping=mapping)['failures'])
            task['oracles']['artifacts'][0] = dict(path='/chat/report.json', exists=True)
            self.assertEqual(self.scored(task, mapping=mapping)['status'], 'passed')
            with path.open('wb') as stream: stream.truncate(16 * 1024 * 1024 + 1)
            self.assertIn('artifact_size_exceeds_budget:/chat/report.json', self.scored(task, mapping=mapping)['failures'])
            path.unlink(); os.mkfifo(path)
            self.assertIn('artifact_not_regular:/chat/report.json', self.scored(task, mapping=mapping)['failures'])
            path.unlink(); path.write_bytes(b'{}')
            with patch('score_hermes_task.os.open', side_effect=PermissionError('sentinel')):
                self.assertIn('artifact_io_error:/chat/report.json', self.scored(task, mapping=mapping)['failures'])

    def test_artifact_growth_is_bounded_and_mutation_is_not_scored(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); path = root / 'report.txt'
            mapping = dict(workspace_root=str(root), artifact_paths={'/chat/report.txt': str(path)})
            task = self.task(); task['oracles']['artifacts'] = [dict(path='/chat/report.txt', exists=True)]
            native_read = os.read
            for oversized in (False, True):
                path.write_bytes(b'1234'); requested = []
                def changing_read(fd, count):
                    data = native_read(fd, count)
                    requested.append((count, len(data)))
                    if len(requested) == 1:
                        with path.open('ab') as stream:
                            stream.write(b'567890' if oversized else b'5')
                    return data
                with patch('score_hermes_task.MAX_ARTIFACT_BYTES', 8), \
                        patch('score_hermes_task.os.read', side_effect=changing_read):
                    scored = self.scored(task, mapping=mapping)
                code = 'artifact_size_exceeds_budget' if oversized else 'artifact_changed_during_read'
                self.assertIn(code + ':/chat/report.txt', scored['failures'])
                self.assertEqual(scored['artifacts'], [])
                delivered = 0
                for count, size in requested:
                    self.assertLessEqual(count, 9 - delivered)
                    delivered += size
                self.assertLessEqual(delivered, 9)

    def test_raced_parent_symlink_cannot_escape_workspace(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); workspace = root / 'workspace'; workspace.mkdir()
            nested = workspace / 'nested'; nested.mkdir()
            path = nested / 'report.txt'; path.write_bytes(b'expected')
            outside = root / 'outside'; outside.mkdir()
            (outside / 'report.txt').write_bytes(b'private sentinel')
            task = self.task(); task['oracles']['artifacts'] = [dict(path='/chat/report.txt', equals='expected')]
            mapping = dict(workspace_root=str(workspace), artifact_paths={'/chat/report.txt': str(path)})
            native_open = os.open
            def racing_open(name, flags, **kwargs):
                if name == 'nested':
                    nested.rename(workspace / 'old'); nested.symlink_to(outside)
                return native_open(name, flags, **kwargs)
            with patch('score_hermes_task.os.open', side_effect=racing_open):
                scored = self.scored(task, mapping=mapping)
            self.assertIn('artifact_io_error:/chat/report.txt', scored['failures'])
            self.assertEqual(scored['artifacts'], [])

    def test_runner_publishes_both_failed_receipts_and_preserves_transcript(self):
        for invalid_artifact in (False, True):
            with self.subTest(invalid_artifact=invalid_artifact), tempfile.TemporaryDirectory() as directory:
                root = Path(directory); corpus = root / 'hermes-corpus'; corpus.mkdir()
                path = root / 'report.txt'; path.write_bytes(b'\xff' if invalid_artifact else b'expected')
                task = self.task(); task['budgets'] = dict(model_calls=1, seconds=1)
                task['oracles']['artifacts'] = [dict(path='/chat/report.txt', equals='expected')]
                mapping = dict(workspace_root=str(root), artifact_paths={'/chat/report.txt': str(path)})
                (corpus / 'task-mapping.json').write_text(json.dumps(mapping))
                (root / 'terminal.json').write_text(json.dumps(dict(payload=dict(status='completed'))))
                transcript = json.dumps(dict(result=dict(completed=True, failed=False, messages=[
                    dict(role='assistant', tool_calls=[dict(id='bad', function=dict(
                        name='read_file', arguments='{malformed'))])])))
                protected = root / 'protected-result.json'; protected.write_text(transcript)
                argv = ['run', '--manifest', str(root / 'task.json'), '--exchange', str(root),
                        '--run-id', 'synthetic', '--python', sys.executable, '--upstream', str(root)]
                with patch.object(sys, 'argv', argv), \
                        patch.object(run_hermes_task, 'load_fixture_manifest', return_value=task), \
                        patch.object(run_hermes_task, 'prepare'), \
                        patch.object(run_hermes_task.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)), \
                        redirect_stdout(io.StringIO()):
                    self.assertEqual(run_hermes_task.main(), 1)
                receipt = json.loads((root / 'score-receipt.json').read_text())
                self.assertEqual(receipt['status'], 'failed')
                self.assertIn('tool_arguments_invalid', receipt['failures'])
                if invalid_artifact:
                    self.assertIn('artifact_invalid_utf8:/chat/report.txt', receipt['failures'])
                normalized = json.loads((root / 'evaluation-receipt.json').read_text())
                self.assertEqual(normalized['payload']['factual_quality']['status'], 'failed')
                self.assertEqual(protected.read_text(), transcript)


if __name__ == '__main__': unittest.main()
