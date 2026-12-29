# SPDX-License-Identifier: MIT
import os
from pathlib import Path
import sys
ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / "tool/research_evaluation"))
import signal
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch
import owned_spill_publication as publication
import native_parent_owner as native


class HandleTests(unittest.TestCase):
    def test_root_fd_fstat_failure_attempts_all_acquired_fds(self):
        with tempfile.TemporaryDirectory() as temp:
            closed = []
            real_close = os.close
            def close(fd):
                closed.append(fd)
                real_close(fd)
            with patch.object(publication.os, 'fstat', side_effect=OSError('sample failed')), \
                 patch.object(publication.os, 'close', side_effect=close):
                with self.assertRaisesRegex(OSError, 'sample failed'):
                    publication.OwnedSpillPublication(Path(temp)/'root', Path(temp)/'anchor')
            self.assertEqual(len(closed), 2)
            for fd in closed:
                with self.assertRaises(OSError): os.fstat(fd)

    def test_retire_fd_failure_does_not_claim_complete_retirement(self):
        with tempfile.TemporaryDirectory() as temp:
            p = publication.OwnedSpillPublication(Path(temp)/'root', Path(temp)/'anchor')
            real_close = os.close
            seen = []
            def close(fd):
                seen.append(fd); real_close(fd)
                if len(seen) == 1: raise OSError('uncertain')
            with patch.object(publication.os, 'close', side_effect=close):
                with self.assertRaises(ExceptionGroup): p.retire()
            self.assertFalse(p.retired)
            self.assertTrue(p.closed)
            self.assertEqual(len(seen), 2)

    def test_one_close_failure_does_not_skip_or_retry_other_handles(self):
        with tempfile.TemporaryDirectory() as temp:
            p = publication.OwnedSpillPublication(Path(temp)/'root', Path(temp)/'anchor')
            closed = []
            real_close = os.close
            def close(fd):
                closed.append(fd)
                real_close(fd)
                if len(closed) == 1: raise OSError('close outcome uncertain')
            with patch.object(publication.os, 'close', side_effect=close):
                with self.assertRaises(ExceptionGroup): p.close_handles()
                p.close_handles()
            self.assertEqual(len(closed), 2)
            self.assertIsNone(p.root_fd)
            self.assertIsNone(p.parent_fd)


class FakeProcess:
    pid = 12345
    def __init__(self, events, first_timeout=False):
        self.events = events
        self.first_timeout = first_timeout
        self.reaped = False
    def poll(self): return 0 if self.reaped else None
    def wait(self, timeout):
        self.events.append(('wait', timeout))
        if self.first_timeout:
            self.first_timeout = False
            raise subprocess.TimeoutExpired('controlled', timeout)
        self.reaped = True
        return -15


class NativeOwnerTests(unittest.TestCase):
    def capture(self): return dict(pid=12345, start=6789, pgrp=12345, session=12345)
    def test_actual_reaper_code_wait_interrupt_then_verified_term_and_reap(self):
        events=[]; p=FakeProcess(events)
        def kill(pg, sig):
            events.append(('signal', pg, sig))
            if sig == 0: raise ProcessLookupError()
        with patch.object(native, 'identity', return_value=self.capture()), patch.object(native.os, 'killpg', side_effect=kill):
            result=native.retire_native_parent(p,self.capture(),deadline=time.monotonic()+5)
        self.assertTrue(result['reaped']); self.assertTrue(result['group_absent'])
        self.assertEqual(events[0], ('signal', p.pid, signal.SIGTERM))
    def test_bound_escalation_to_kill_rechecks_identity(self):
        events=[];p=FakeProcess(events,first_timeout=True)
        def kill(pg,sig):
            events.append(('signal',pg,sig))
            if sig==0:raise ProcessLookupError()
        with patch.object(native,'identity',return_value=self.capture()),patch.object(native.os,'killpg',side_effect=kill):
            native.retire_native_parent(p,self.capture(),deadline=time.monotonic()+5)
        self.assertIn(('signal',p.pid,signal.SIGKILL),events)
    def test_changed_owner_never_signaled(self):
        events=[];p=FakeProcess(events)
        with patch.object(native,'identity',return_value=dict(self.capture(),start=6790)),patch.object(native.os,'killpg') as kill:
            with self.assertRaisesRegex(RuntimeError,'identity_unproven'):
                native.retire_native_parent(p,self.capture(),deadline=time.monotonic()+5)
            kill.assert_not_called()
    def test_extant_leaderless_group_never_signaled_as_old_owner(self):
        events=[];p=FakeProcess(events);p.reaped=True
        with patch.object(native.os,'killpg') as kill:
            with self.assertRaisesRegex(RuntimeError,'group_retirement_unproven'):
                native.retire_native_parent(p,self.capture(),deadline=time.monotonic()+5)
            kill.assert_called_once_with(p.pid,0)
