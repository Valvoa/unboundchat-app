# SPDX-License-Identifier: MIT
"""Offline signal contracts for the stock fault matrix; no proof is started."""
import os
import signal
import subprocess
import unittest
from unittest.mock import MagicMock, call, patch

from stock_fault_matrix import stop_owned_proof


def running_child(pid):
    child = MagicMock(pid=pid)
    child.poll.return_value = None  # Still running, so the stop reaches the signal step.
    return child


class StopOwnedProofSignalTests(unittest.TestCase):
    def test_unusable_pid_is_never_signalled(self):
        for pid in (MagicMock(), 0, 1, -1, True):
            with self.subTest(pid=pid), patch.object(os, 'killpg') as killpg:
                child = running_child(pid)
                stop_owned_proof(child)
                killpg.assert_not_called()
                child.wait.assert_called_once_with(timeout=5)

    def test_real_pid_still_reaches_term_then_kill(self):
        child = running_child(4242)
        child.wait.side_effect = [subprocess.TimeoutExpired('proof', 10), 0]
        with patch.object(os, 'killpg') as killpg:
            stop_owned_proof(child)
        self.assertEqual(killpg.call_args_list,
                         [call(4242, signal.SIGTERM), call(4242, signal.SIGKILL)])


if __name__ == '__main__':
    unittest.main()
