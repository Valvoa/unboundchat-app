# SPDX-License-Identifier: MIT
"""Admission math and real kernel ownership, without requiring a RAM mount."""
import importlib.util
import multiprocessing
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("scratch", Path(__file__).with_name("ram-scratch.py"))
scratch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scratch)


def capacity(slots=2, free=2, inodes=2):
    return SimpleNamespace(f_blocks=slots * scratch.BYTES, f_frsize=1,
                           f_bavail=free * scratch.BYTES,
                           f_files=slots * scratch.INODES, f_ffree=inodes * scratch.INODES)


def owner(base, ready):
    with patch.object(scratch.os, "statvfs", return_value=capacity()):
        with scratch.reserve(Path(base)):
            ready.send(True)
            ready.recv()


class AdmissionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)

    def test_reservations_cannot_overcommit_and_release_on_close(self):
        with patch.object(scratch.os, "statvfs", return_value=capacity()):
            with scratch.reserve(self.base), scratch.reserve(self.base):
                with self.assertRaisesRegex(RuntimeError, "admission_timed_out"):
                    scratch.reserve(self.base, timeout=0)
            with scratch.reserve(self.base):
                pass

    def test_existing_usage_and_inodes_both_limit_aggregate(self):
        for observed in [capacity(free=1), capacity(inodes=1)]:
            with patch.object(scratch.os, "statvfs", return_value=observed):
                with scratch.reserve(self.base):
                    with self.assertRaisesRegex(RuntimeError, "admission_timed_out"):
                        scratch.reserve(self.base, timeout=0)

    def test_impossible_mount_fails_before_work(self):
        with patch.object(scratch.os, "statvfs", return_value=capacity(slots=0)):
            with self.assertRaisesRegex(RuntimeError, "capacity_refused"):
                scratch.reserve(self.base)

    def test_other_process_reservation_and_kernel_crash_release(self):
        context = multiprocessing.get_context("fork")
        parent, child = context.Pipe()
        process = context.Process(target=owner, args=(str(self.base), child))
        process.start()
        try:
            self.assertTrue(parent.poll(5), "owner never reserved scratch")
            self.assertTrue(parent.recv())
            with patch.object(scratch.os, "statvfs", return_value=capacity()):
                with scratch.reserve(self.base):
                    with self.assertRaisesRegex(RuntimeError, "admission_timed_out"):
                        scratch.reserve(self.base, timeout=0)
            process.kill()
            process.join(5)
            self.assertFalse(process.is_alive())
            with patch.object(scratch.os, "statvfs", return_value=capacity()):
                with scratch.reserve(self.base), scratch.reserve(self.base):
                    pass
        finally:
            if process.is_alive():
                process.kill()
            process.join()
            parent.close()
            child.close()

    def test_pipe_eof_releases_reservation_and_capacity_failure_is_reported(self):
        program = """
import importlib.util, sys
from pathlib import Path
from types import SimpleNamespace
spec = importlib.util.spec_from_file_location('scratch', sys.argv[1])
scratch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scratch)
size = int(sys.argv[3])
scratch.os.statvfs = lambda base: SimpleNamespace(
    f_blocks=size*scratch.BYTES, f_frsize=1, f_bavail=size*scratch.BYTES,
    f_files=size*scratch.INODES, f_ffree=size*scratch.INODES)
sys.argv = [sys.argv[1], sys.argv[2]]
sys.exit(scratch.main())
"""
        arguments = [sys.executable, "-c", program,
                     str(Path(scratch.__file__).resolve()), str(self.base)]
        process = subprocess.Popen([*arguments, "2"], stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            self.assertEqual(process.stdout.readline(), "READY\n")
            with patch.object(scratch.os, "statvfs", return_value=capacity()):
                with scratch.reserve(self.base):
                    with self.assertRaisesRegex(RuntimeError, "admission_timed_out"):
                        scratch.reserve(self.base, timeout=0)
            output, errors = process.communicate(timeout=5)
            self.assertEqual((process.returncode, output, errors), (0, "", ""))
            with patch.object(scratch.os, "statvfs", return_value=capacity()):
                with scratch.reserve(self.base), scratch.reserve(self.base):
                    pass
        finally:
            if process.poll() is None:
                process.kill()
            process.communicate()
        refused = subprocess.run([*arguments, "0"], input="", capture_output=True, text=True, timeout=5)
        self.assertEqual(refused.returncode, 1)
        self.assertEqual(refused.stdout, "")
        self.assertEqual(refused.stderr, "relay_test_tmp_capacity_refused\n")

        # An original child inherits the writer: loss of the runner's own
        # descriptor must not release admission until that child also joins.
        process = subprocess.Popen([*arguments, "2"], stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        holder = None
        try:
            self.assertEqual(process.stdout.readline(), "READY\n")
            holder = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"],
                                      pass_fds=(process.stdin.fileno(),), stdin=subprocess.DEVNULL,
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            process.stdin.close()
            process.stdin = None
            with patch.object(scratch.os, "statvfs", return_value=capacity()):
                with scratch.reserve(self.base):
                    with self.assertRaisesRegex(RuntimeError, "admission_timed_out"):
                        scratch.reserve(self.base, timeout=0)
            self.assertIsNone(process.poll())
            holder.terminate()
            holder.wait(timeout=5)
            output, errors = process.communicate(timeout=5)
            self.assertEqual((process.returncode, output, errors), (0, "", ""))
        finally:
            if holder is not None and holder.poll() is None:
                holder.kill()
                holder.wait()
            if process.poll() is None:
                process.kill()
            process.communicate()

    def test_cancelled_wait_is_reported_without_acquiring(self):
        with patch.object(scratch.os, "statvfs", return_value=capacity()):
            with scratch.reserve(self.base), scratch.reserve(self.base):
                with patch.object(scratch.select, "select", return_value=([sys.stdin], [], [])):
                    with self.assertRaisesRegex(RuntimeError, "admission_cancelled"):
                        scratch.reserve(self.base)


if __name__ == "__main__":
    unittest.main()
