# SPDX-License-Identifier: MIT
"""Real blocked worker IPC owner wakeup/reap; no original model/tool claim."""
from pathlib import Path
import os
import subprocess
import sys
import threading
import time
import unittest
from unittest.mock import patch
sys.path.insert(0,str(Path(__file__).resolve().parents[4]/'tool/research_evaluation'))
from tool_worker_client import OriginalToolWorker


class OwnedWorkerShutdownTest(unittest.TestCase):
    def test_close_wakes_actual_blocked_selector_before_native_reply(self):
        worker=OriginalToolWorker.__new__(OriginalToolWorker)
        worker.owned_retirement=True
        worker._owned_closed=threading.Event()
        worker._reader_done=threading.Event();worker._reader_done.set()
        worker._reader_thread=None
        worker._retirement_lock=threading.Lock()
        worker._owned_retired=False
        worker._wakeup=os.pipe()
        worker.timeout=3;worker.buffer=b'';worker.stderr_bytes=0
        worker.process=subprocess.Popen([sys.executable,'-c','import time;time.sleep(5)'],
            stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        outcomes=[]
        def read():
            try: outcomes.append(worker._read())
            except RuntimeError as error: outcomes.append(type(error).__name__)
        reader=threading.Thread(target=read)
        reader.start()
        until=time.monotonic()+1
        while worker._reader_thread is None and time.monotonic()<until: time.sleep(.001)
        before=time.monotonic()
        try:
            worker.close()
            reader.join(timeout=.5)
            self.assertFalse(reader.is_alive())
            self.assertLess(time.monotonic()-before,.5)
            self.assertEqual(outcomes,['RuntimeError'])
            self.assertIsNotNone(worker.process.poll())
            self.assertTrue(worker._owned_retired)
            worker.close() # Proven idempotence; no second process/descriptor close.
        finally:
            if worker.process.poll() is None:
                worker.process.kill();worker.process.wait()

    def test_oversize_reader_fault_settles_during_actual_owner_close(self):
        worker=OriginalToolWorker.__new__(OriginalToolWorker)
        worker.owned_retirement=True
        worker._owned_closed=threading.Event()
        worker._reader_done=threading.Event();worker._reader_done.set()
        worker._reader_thread=None;worker._retirement_lock=threading.Lock()
        worker._owned_retired=False;worker._wakeup=os.pipe()
        worker.timeout=3;worker.buffer=b'';worker.stderr_bytes=0
        worker.process=subprocess.Popen([sys.executable,'-c',
            "import sys,time;sys.stdout.buffer.write(b'x'*2000001);sys.stdout.flush();time.sleep(5)"],
            stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        gate=threading.Event();outcomes=[];total=0
        native_read=os.read;source_fd=worker.process.stdout.fileno()
        def observed_read(descriptor,count):
            nonlocal total
            data=native_read(descriptor,count)
            if descriptor==source_fd:
                total+=len(data)
                if total>2000000:
                    gate.set()
                    if not worker._owned_closed.wait(1):
                        raise AssertionError('Fixture owner did not enter concurrent close')
            return data
        def read():
            try: outcomes.append(worker._read())
            except Exception as error: outcomes.append(type(error).__name__)
        with patch('tool_worker_client.os.read',side_effect=observed_read):
            reader=threading.Thread(target=read);reader.start()
            self.assertTrue(gate.wait(2))
            before=time.monotonic()
            try:
                worker.close(deadline=before+.5)
                reader.join(timeout=.5)
                self.assertFalse(reader.is_alive())
                self.assertEqual(outcomes,['ValueError'])
                self.assertTrue(worker._owned_retired)
                self.assertIsNotNone(worker.process.poll())
            finally:
                if worker.process.poll() is None:
                    worker.process.kill();worker.process.wait()
