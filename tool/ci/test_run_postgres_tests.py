# SPDX-License-Identifier: MIT
"""Offline contracts: no PG installation, network or shared cluster required."""
import copy
import json
import contextlib
import errno
import hashlib
import io
import os
from pathlib import Path
import queue
import re
import signal
import stat
import subprocess
import sys
import tempfile
import unittest
from types import ModuleType, SimpleNamespace
from unittest.mock import MagicMock, patch

import run_postgres_tests as gate
import run_supabase_tasks as tasks


class PostgresGateTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="pg-contract.")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        (self.root / "test/postgres").mkdir(parents=True)

    def test_inventory_covers_every_socket_only_cli(self):
        repo = Path(__file__).resolve().parents[2]
        discovered = {path.name for path in (repo / "test/postgres").glob("*_test.py")
                      if 'add_argument("--pg-bin"' in path.read_text()
                      or "add_argument('--pg-bin'" in path.read_text()}
        # This drill needs real, pinned GoTrue/PostgREST and injected secrets.
        self.assertEqual(discovered - {"cloud_ssh_authenticated_deletion_test.py"},
                         set(gate.TESTS))

    def test_budget_scales_with_the_selected_files_and_covers_single_file_cleanup(self):
        self.assertEqual(gate.FILE_ALLOWANCE_SECONDS, 70)
        self.assertEqual(gate.TEST_SECONDS, 180)
        self.assertEqual(gate.suite_seconds(gate.TESTS),
                         len(gate.TESTS) * gate.FILE_ALLOWANCE_SECONDS)
        self.assertEqual(gate.suite_seconds((gate.TESTS[0],)),
                         180 + 10 + 8 * gate.MAX_OWNED_CLUSTERS)
        self.assertEqual(gate.suite_seconds(()), 0)

    def test_probes_require_every_binary_and_exact_pg16(self):
        env = {"UNBOUND_PG_BIN": "/fixture/bin", "UNBOUND_PSQL": "/fixture/psql"}
        for failure in range(5):
            results = [subprocess.CompletedProcess([], 0, b"postgres (PostgreSQL) 16.4\n")
                       for _ in range(4)]
            if failure < 4:
                results[failure] = subprocess.CompletedProcess([], 0, b"(PostgreSQL) 15.9\n")
            with patch.object(gate.subprocess, "run", side_effect=results) as run:
                tools = gate.pg16_tools(env)
            self.assertEqual(tools is not None, failure == 4)
            self.assertTrue(all(call.kwargs["timeout"] == 5 for call in run.call_args_list))
            self.assertTrue(all(call.kwargs["env"] is env for call in run.call_args_list))
        for error in (FileNotFoundError(), subprocess.TimeoutExpired("probe", 5)):
            with patch.object(gate.subprocess, "run", side_effect=error):
                self.assertIsNone(gate.pg16_tools(env))

    def test_missing_pg16_skips_only_local_optional_invocations(self):
        cases = [([], {}, 0, "SKIP"), (["--require-pg16"], {}, 1, "FAIL"),
                 (["--check-host"], {}, 1, "FAIL"), ([], {"CI": "true"}, 1, "FAIL"),
                 ([], {"GITHUB_ACTIONS": "true"}, 1, "FAIL")]
        for args, env, code, status in cases:
            output = io.StringIO()
            with patch.object(gate, "pg16_tools", return_value=None), \
                    patch.dict(os.environ, env, clear=True), contextlib.redirect_stdout(output):
                self.assertEqual(gate.main(args), code)
            self.assertEqual(output.getvalue(),
                             f"PostgreSQL gate: {status} (reason=pg16_tools_unavailable)\n")

    def test_check_host_prints_the_exact_prerequisite_verdict(self):
        output = io.StringIO()
        with patch.object(gate, "pg16_tools", return_value=(self.root, "psql")), \
                patch.object(gate, "run_suite", side_effect=UnexpectedDispatch("host launched suite")), \
                contextlib.redirect_stdout(output):
            self.assertEqual(gate.main(["--check-host"]), 0)
        self.assertEqual(output.getvalue(), "PostgreSQL host: PASS (server=16 client=16 initdb=16 pg_ctl=16)\n")

    def test_pg16_bundled_client_is_not_hidden_by_another_path_version(self):
        env = {"UNBOUND_PG_BIN": "/fixture/bin", "PATH": "/foreign/bin"}
        result = subprocess.CompletedProcess([], 0, b"tool (PostgreSQL) 16.4\n")
        with patch.object(gate.Path, "is_file", return_value=True), \
                patch.object(gate.shutil, "which", return_value="/foreign/bin/psql"), \
                patch.object(gate.subprocess, "run", return_value=result) as run:
            tools = gate.pg16_tools(env)
        self.assertEqual(tools, (Path("/fixture/bin"), "/fixture/bin/psql"))
        self.assertEqual(run.call_args.args[0], ["/fixture/bin/psql", "--version"])

    def test_cli_selector_and_listing_preserve_default_suite(self):
        summary = self.root / 'private-summary'
        summary.write_bytes(b'existing summary')
        environment = {'GITHUB_ACTIONS': 'true', 'GITHUB_STEP_SUMMARY': str(summary)}
        with patch.object(gate, 'pg16_tools', return_value=(self.root, 'psql')), \
                patch.object(gate, 'run_suite', return_value=0) as run, \
                patch.dict(os.environ, environment, clear=True), \
                patch.object(sys, 'platform', 'linux'), \
                patch('_thread.start_new_thread') as start_receipt, \
                patch.object(gate.signal, 'signal'):
            self.assertEqual(gate.main(['--require-pg16', '--test', gate.TESTS[0]]), 0)
            self.assertEqual(run.call_args.kwargs['tests'], (gate.TESTS[0],))
            start_receipt.assert_not_called()
            self.assertEqual(gate.main(['--require-pg16']), 0)
            self.assertIsNone(run.call_args.kwargs['tests'])
            start_receipt.assert_called_once()
            self.assertEqual(start_receipt.call_args.args[1][0], str(summary))
        self.assertEqual(summary.read_bytes(), b'existing summary')
        output = io.StringIO()
        with contextlib.redirect_stdout(output), patch.object(gate, 'pg16_tools') as probe:
            self.assertEqual(gate.main(['--list']), 0)
        probe.assert_not_called()
        self.assertEqual(output.getvalue().splitlines(), list(gate.TESTS))


    def test_cleanup_failure_is_red_and_retains_private_evidence(self):
        # Independent from the frozen file-verdict comparison.
        import pg_stage1_owner as ownership

        trace = ProcessTrace(False, status=23)
        output = io.StringIO()

        def unresolved(directory, *_args):
            self.assertEqual(output.getvalue(), "")
            (directory / "scratch-marker").write_bytes(b"fixture")
            return False

        with trace.adapter(), patch.object(ownership, "recover", side_effect=unresolved):
            code = gate.run_suite(self.root, (self.root, "psql"), {}, output, tests=("owned.py",))
        self.assertEqual(code, 1)
        self.assertIn("reason=test_exit test=owned.py", output.getvalue())
        self.assertIn("exit_status=23", output.getvalue())
        self.assertIn("FAIL postgres reason=owned_cluster_cleanup", output.getvalue())
        self.assertIn("passed=0 failed=2", output.getvalue())
        scratch, = (self.root / "build").iterdir()
        self.assertEqual((scratch / "scratch-marker").read_bytes(), b"fixture")

    def test_cancellation_keeps_primary_and_budget_and_stops_next_admission(self):
        import pg_stage1_owner as ownership

        for timeout, repeat in ((False, False), (True, False), (True, True)):
            with self.subTest(timeout=timeout, repeat=repeat):
                trace = ProcessTrace(False, hung=True, ignore_term=True)
                output = io.StringIO()
                cancel = gate.Cancellation()
                cancel.active = True
                root = Path(tempfile.mkdtemp(dir=self.root))

                def interrupt():
                    cancel(signal.SIGTERM, None)

                if timeout:
                    trace.after_term = interrupt
                else:
                    trace.launch_effect = lambda _env: interrupt()

                recover = ownership.recover

                def during_read(*args):
                    self.assertEqual(output.getvalue(), "")
                    if repeat:
                        interrupt()
                        raise gate.Cancelled()
                    return recover(*args)

                with trace.adapter(), patch.object(gate, "TEST_SECONDS", 2), \
                        patch.object(ownership, "recover", side_effect=during_read):
                    rc = gate.run_suite(root, (root, "psql"), {}, output,
                                        tests=("owned.py", "unopened.py"), cancel=cancel)
                self.assertEqual(rc, 143)
                expected = "TIMED_OUT reason=test_deadline" if timeout else "CANCELLED reason=signal"
                self.assertIn(expected + " test=owned.py", output.getvalue())
                self.assertEqual(output.getvalue().count(" test=owned.py"), 1)
                self.assertNotIn("unopened", output.getvalue())
                self.assertIn("PostgreSQL gate: CANCELLED", output.getvalue())
                self.assertEqual("FAIL postgres reason=runner_error" in output.getvalue(), repeat)
                self.assertEqual(bool(list((root / "build").iterdir())), repeat)
                self.assertLessEqual(trace.clock.now - 10, 7.001)
                self.assertEqual([event for event in trace.events if event[0].startswith("SIG")],
                                 [("SIGTERM", False), ("SIGKILL", False)])

    def test_deadlines_reserve_before_admission_and_keep_selector_order(self):
        trace = ProcessTrace(False, hung=True)
        output = io.StringIO()
        with trace.adapter(), patch.object(gate, "FILE_ALLOWANCE_SECONDS", 25):
            rc = gate.run_suite(self.root, (self.root, "psql"), {}, output, tests=("one.py", "two.py"))
        self.assertEqual(rc, 124)
        self.assertFalse(trace.launched)
        self.assertIn("reason=suite_deadline", output.getvalue())

        trace = ProcessTrace(False, hung=True)
        output = io.StringIO()
        with trace.adapter(), patch.object(gate, "FILE_ALLOWANCE_SECONDS", 26):
            rc = gate.run_suite(self.root, (self.root, "psql"), {}, output, tests=("one.py", "two.py"))
        self.assertEqual(rc, 124)
        self.assertEqual(trace.events[0], ("launch", "one.py"))
        self.assertIn("TIMED_OUT reason=suite_deadline test=one.py", output.getvalue())
        self.assertEqual(trace.send_times, [12.0])
        self.assertLessEqual(trace.clock.now - 10, 2.021)
        self.assertNotIn("two.py", output.getvalue())

        output = io.StringIO()
        launched = []
        import pg_stage1_owner as ownership

        def launch(kind, argv, cwd, env, deadline, **_kwargs):
            self.assertEqual((kind, cwd), ("cli", self.root))
            self.assertLessEqual(deadline - clock.now, 180)
            self.assertEqual(argv[2:], ["--pg-bin", str(self.root), "--psql", "psql"])
            self.assertTrue(Path(env["TMPDIR"]).resolve().is_relative_to(self.root / "build"))
            launched.append(argv[1])
            return SimpleNamespace(launch_report=lambda: b"C", observe=lambda: 0,
                                   status=0, close_report=lambda: None)

        clock = Clock()
        relative = "../external.py"
        with patch.object(ownership, "launch", side_effect=launch), \
                patch.object(ownership, "retire_group", return_value=0), \
                patch.object(gate.time, "monotonic", clock.read):
            rc = gate.run_suite(self.root, (self.root, "psql"), {}, output, tests=(*gate.TESTS, relative))
        self.assertEqual(rc, 0)
        self.assertEqual([Path(path).name for path in launched], [*gate.TESTS, "external.py"])
        self.assertEqual(output.getvalue().count("PASS test="), len(gate.TESTS) + 1)

    def test_unsettled_tokens_survive_mutation_and_sibling_path_loss(self):
        import pg_stage1_owner as ownership

        for fault in ("none", "pending", "retained", "missing", "torn", "symlink", "markerless", "denied"):
            with self.subTest(fault=fault):
                trace = ProcessTrace(False)
                outer = Path(tempfile.mkdtemp(dir=self.root))
                output = io.StringIO()

                def mutations(env):
                    journal = Path(env[ownership.JOURNAL_ENV])
                    self.assertEqual(journal.read_bytes(), ownership.JOURNAL_HEADER)
                    with patch.dict(os.environ, env):
                        record = ownership.FixtureRecord()
                    self.assertIn(b'"pending"', journal.read_bytes())
                    sibling = outer / "cli-owned"
                    data = sibling / "data"
                    sibling.mkdir()
                    record.bind(sibling, data)
                    data.mkdir()
                    if fault != "retained":
                        data.rmdir()
                        sibling.rmdir()
                    if fault != "pending":
                        record.finish(0)
                    if fault == "torn":
                        with journal.open("ab") as stream:
                            stream.write(b'[truncated')
                    elif fault == "missing":
                        journal.unlink()
                    elif fault == "symlink":
                        (journal.parent / "alias").symlink_to(outer, target_is_directory=True)
                    elif fault == "markerless":
                        (journal.parent / "data").mkdir()

                trace.launch_effect = mutations
                root = Path(tempfile.mkdtemp(dir=self.root))
                with contextlib.ExitStack() as stack:
                    stack.enter_context(trace.adapter())
                    if fault == "denied":
                        stack.enter_context(patch.object(os, "scandir", side_effect=PermissionError(errno.EACCES)))
                    rc = gate.run_suite(root, (root, "psql"), {}, output, tests=("owned.py",))
                self.assertEqual(rc, 0 if fault == "none" else 1)
                self.assertEqual("PASS test=" in output.getvalue(), fault == "none")
                self.assertEqual(bool(list((root / "build").iterdir())), fault != "none")
                self.assertFalse(any(event[0].startswith("SIG") for event in trace.events))

    def test_pinned_launcher_passes_only_the_original_fds(self):
        import pg_stage1_owner as ownership

        target = self.root / "postgres"
        target.write_bytes(b"\x7fELF synthetic")
        traces = []

        def intercept(argv, *, executable, pass_fds, start_new_session, **_kwargs):
            self.assertTrue(start_new_session)
            self.assertEqual(Path(argv[4]).resolve(), Path(ownership.__file__))
            parent, sig, interpreter, target_fd, writer = map(int, argv[6:11])
            self.assertEqual(parent, os.getpid())
            self.assertEqual(pass_fds, (interpreter, target_fd, writer))
            self.assertEqual(executable, f"/proc/self/fd/{interpreter}")
            self.assertEqual(Path(f"/proc/self/fd/{interpreter}").resolve(),
                             Path("/proc/self/exe").resolve())
            if argv[5] == "postgres":
                self.assertEqual(sig, signal.SIGINT)
                self.assertEqual(Path(f"/proc/self/fd/{target_fd}").resolve(), target)
                # Replacing the path leaves exec's original descriptor pinned.
                target.rename(target.with_name("old"))
                target.write_bytes(b"replacement")
                self.assertEqual(os.pread(target_fd, 4, 0), b"\x7fELF")
            else:
                self.assertEqual(sig, signal.SIGKILL)
                self.assertEqual(os.fstat(interpreter).st_ino, os.fstat(target_fd).st_ino)
            traces.append(argv[5])
            return FakeProcess(lambda **_kwargs: None)

        with patch.object(subprocess, "Popen", side_effect=intercept):
            for kind, argv in (("cli", [sys.executable, "/synthetic.py"]),
                               ("postgres", [str(target), "-D", "fixture"])):
                child = ownership.launch(kind, argv, self.root, {}, ownership.time.monotonic() + 10,
                                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                self.assertEqual(child.pid, 4242)
                child.close_report()
                ownership._held.remove(child.process)
        self.assertEqual(traces, ["cli", "postgres"])
        target.write_bytes(b"\x7fELF synthetic")
        target.chmod(0o4755)
        with patch.object(subprocess, "Popen", side_effect=UnexpectedDispatch("privileged exec")):
            with self.assertRaises(ownership.LaunchRefused):
                ownership.launch("postgres", [str(target)], self.root, {}, ownership.time.monotonic() + 10,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def test_cli_exec_confirmation_precedes_the_prepared_entry(self):
        import pg_stage1_owner as ownership

        payload = self.root / "entered"
        script = self.root / "selected.py"
        script.write_text(
            "import sys\n"
            "assert __name__ == '__main__' and __file__ == sys.argv[0]\n"
            "assert sys.argv[1:] == ['one', 'two']\n"
            f"open({str(payload)!r}, 'w').close()\n"
        )
        events = []

        def report(fd, data):
            self.assertFalse(payload.exists())
            events.append((fd, data))
            return len(data)

        with patch.object(sys, "argv", ["-c", "42", str(ownership.time.monotonic() + 10),
                                        str(script), "one", "two"]), \
                patch.object(sys, "path", list(sys.path)), patch.dict(sys.modules, {}), \
                patch.object(os, "write", side_effect=report), patch.object(os, "close") as close:
            exec(ownership._CLI_ENTRY, {})
        self.assertEqual(events, [(42, b"C")])
        close.assert_called_once_with(42)
        self.assertTrue(payload.exists())

    def test_cancelled_zero_exit_counts_unresolved_cleanup_once(self):
        for status in (0, -signal.SIGTERM):
            for cleanup_error in ("runner_error", "owned_cluster_cleanup"):
                with self.subTest(status=status, cleanup_error=cleanup_error):
                    def fake_run(attempt, root, command, env, journal, inode):
                        attempt.cancel.requested = True
                        attempt.reason = "cancelled"
                        attempt.status = status
                        if cleanup_error == "runner_error":
                            attempt.ownership_failed("recovery")
                        else:
                            attempt.cleanup_error = "owned_cluster_cleanup"

                    output = io.StringIO()
                    with patch.object(gate.Attempt, "run", fake_run):
                        cancel = gate.Cancellation()
                        cancel.active = True
                        rc = gate.run_suite(self.root, (self.root, "psql"), {}, output,
                                            tests=("owned.py",), cancel=cancel)
                    report = output.getvalue()
                    self.assertEqual(rc, 143)
                    self.assertIn("CANCELLED reason=signal test=owned.py", report)
                    self.assertEqual(sum(line.startswith("FAIL postgres reason=")
                                         for line in report.splitlines()), 1)
                    self.assertIn("PostgreSQL gate: CANCELLED (passed=0 failed=1 timed_out=0", report)


class UnexpectedDispatch(BaseException):
    """Unmapped dispatch must escape production's Exception handlers."""


class Clock:
    def __init__(self):
        self.now = 10.0

    def read(self):
        return self.now

    def sleep(self, seconds):
        if not 0 <= seconds <= 0.02:
            raise UnexpectedDispatch(f"unbounded sleep: {seconds}")
        self.now += seconds


class FakeProcess:
    def __init__(self, wait):
        self.pid = 4242
        self.returncode = None
        self.wait = wait


class ProcessTrace:
    """One direct child. Both adapters share the causal scenario."""
    def __init__(self, base, *, status=0, hung=False, survivor=False,
                 ignore_term=False, foreign=False, lost=False, report=b"C"):
        self.base = base
        self.clock = Clock()
        self.process = FakeProcess(self.wait)
        self.status = status
        self.hung = hung
        self.survivor = survivor
        self.ignore_term = ignore_term
        self.foreign = foreign
        self.lost = lost
        self.report = report
        self.events = []
        self.send_times = []
        self.reaped = False
        self.launched = False
        self.launch_effect = None
        self.after_term = None
        self.identity_fault = False
        self.reap_mismatch = False
        self.members_unknown = False
        self.report_fault = False

    def launch(self, command, env):
        if self.launched:
            raise UnexpectedDispatch("second child launch")
        self.launched = True
        self.events.append(("launch", Path(command[1]).name))
        if self.launch_effect is not None:
            self.launch_effect(env)

    def launch_base(self, command, *, env, start_new_session, **_kwargs):
        if not self.base or not start_new_session:
            raise UnexpectedDispatch("BASE launch adapter")
        self.launch(command, env)
        return self.process

    def launch_candidate(self, kind, command, _cwd, env, deadline, **_kwargs):
        if self.base or kind != "cli" or deadline <= self.clock.now:
            raise UnexpectedDispatch("candidate launch adapter")
        self.launch(command, env)
        return self.child()

    def child(self):
        import pg_stage1_owner as ownership

        reader, writer = os.pipe()
        try:
            if self.report:
                os.write(writer, self.report)
        finally:
            os.close(writer)
        return ownership.Child(self.process, reader, os.getpid(), (34, 56))

    def wait(self, *, timeout):
        if not self.base or not self.launched or timeout <= 0:
            raise UnexpectedDispatch("unexpected consuming Popen wait")
        if self.reaped:
            self.events.append(("cached", self.status))
            return self.status
        if self.hung:
            self.clock.now += timeout
            self.events.append(("wait_timeout", timeout))
            raise subprocess.TimeoutExpired("synthetic", timeout)
        self.reaped = True
        self.process.returncode = self.status
        self.events.append(("reap", self.status))
        return self.status

    def observe(self, target, pid, flags):
        if (self.base or not self.launched or target != os.P_PID or pid != self.process.pid
                or flags != os.WEXITED | os.WNOWAIT | os.WNOHANG or self.reaped):
            raise UnexpectedDispatch("unexpected WNOWAIT")
        if self.lost:
            self.events.append(("lost", pid))
            raise ChildProcessError(errno.ECHILD, "synthetic")
        if self.hung:
            return None
        if not any(event[0] == "observe" for event in self.events):
            self.events.append(("observe", self.status))
        return SimpleNamespace(si_pid=pid, si_status=abs(self.status),
                               si_code=os.CLD_EXITED if self.status >= 0 else os.CLD_KILLED)

    def reap(self, pid, flags):
        if (self.base or not self.launched or pid != self.process.pid or flags != os.WNOHANG
                or self.reaped or self.hung or self.lost):
            raise UnexpectedDispatch("unexpected sole reap")
        self.reaped = True
        self.events.append(("reap", self.status))
        encoded = (self.status << 8) if self.status >= 0 else -self.status
        return pid, encoded + 256 if self.reap_mismatch else encoded

    def identity(self, pid):
        if self.base or self.reaped or pid != self.process.pid:
            raise UnexpectedDispatch("unexpected identity read")
        if self.identity_fault:
            return None
        return os.getpid(), pid, pid, 22, b"R" if self.hung else b"Z"

    def send(self, pid, sig):
        if not self.launched or pid != self.process.pid or sig not in (signal.SIGTERM, signal.SIGKILL):
            raise UnexpectedDispatch("unexpected signal request")
        self.events.append((signal.Signals(sig).name, self.reaped))
        self.send_times.append(self.clock.now)
        if sig == signal.SIGKILL or (sig == signal.SIGTERM and not self.ignore_term):
            if self.hung:
                self.status = -sig
                self.hung = False
        if sig == signal.SIGKILL:
            self.survivor = False
        if sig == signal.SIGTERM and self.after_term is not None:
            self.after_term()

    def members(self, pid, deadline):
        if self.base or self.hung or self.reaped or pid != self.process.pid or deadline <= self.clock.now:
            raise UnexpectedDispatch("unexpected pre-reap group scan")
        return None if self.members_unknown else self.survivor

    def priority(self, kind, pid):
        if self.base or not self.reaped or kind != os.PRIO_PGRP or pid != self.process.pid:
            raise UnexpectedDispatch("unexpected final group read")
        self.events.append(("final", self.foreign or self.survivor))
        if self.foreign or self.survivor:
            return 0
        raise ProcessLookupError(errno.ESRCH, "synthetic")

    @contextlib.contextmanager
    def adapter(self):
        with contextlib.ExitStack() as stack:
            stack.enter_context(patch.object(gate.time, "monotonic", self.clock.read))
            stack.enter_context(patch.object(gate.time, "sleep", self.clock.sleep))
            stack.enter_context(patch.object(os, "killpg", self.send))
            if self.base:
                stack.enter_context(patch.object(subprocess, "Popen", self.launch_base))
            else:
                import pg_stage1_owner as ownership

                if self.report_fault:
                    def denied(*_args):
                        raise OSError(errno.EIO, "content-canary")

                    stack.enter_context(patch.object(os, "read", denied))
                for namespace, name, model in (
                    (ownership, "launch", self.launch_candidate),
                    (ownership, "group_members", self.members),
                    (ownership.owned_process, "identity", self.identity),
                    (os, "waitid", self.observe), (os, "waitpid", self.reap),
                    (os, "getpriority", self.priority),
                ):
                    stack.enter_context(patch.object(namespace, name, model))
            yield


class MockProcessTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="pg-ownership.")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.serial = 0

        def forbid(*_args, **_kwargs):
            raise UnexpectedDispatch("unmapped process, wait or signal dispatch")

        for namespace, name in ((subprocess, "Popen"), (subprocess, "run"),
                                (os, "kill"), (os, "killpg"), (os, "waitid"),
                                (os, "waitpid"), (os, "getpriority"), (os, "execve"),
                                (os, "fork"), (os, "posix_spawn"),
                                (signal, "pidfd_send_signal")):
            guard = patch.object(namespace, name, side_effect=forbid)
            guard.start()
            self.addCleanup(guard.stop)


class PostgresAddressTest(MockProcessTest):
    def test_server_paths_survive_runner_alias_loss(self):
        import pg_stage1_owner as ownership

        with contextlib.ExitStack() as alias_lifetime:
            # Keep the long prefix behind the alias, as in the suite runner.
            scratch = self.root / ("checkout-" * 15)
            scratch.mkdir()
            fd = os.open(scratch, os.O_RDONLY | os.O_DIRECTORY)
            alias_lifetime.callback(os.close, fd)
            alias = Path(f"/proc/{os.getpid()}/fd/{fd}")
            root = scratch / "fixture"
            data, socket = root / "data", root / "socket"
            client_root = alias / root.name
            client_data, client_socket = client_root / data.name, client_root / socket.name
            control = data / "global/pg_control"
            control.parent.mkdir(parents=True)
            control.write_bytes(b"fixture control")
            socket.mkdir()
            wrong_socket = root / "other-socket"
            wrong_socket.mkdir()
            socket_name = ".s.PGSQL.5432"
            sock = socket / socket_name
            lock = socket / (socket_name + ".lock")
            marker = data / "postmaster.pid"
            self.assertLess(len(os.fsencode(client_socket / socket_name)), 108)
            self.assertGreaterEqual(len(os.fsencode(sock)), 108)

            native = os.stat("/proc/self/exe")
            child = SimpleNamespace(pid=os.getpid(), executable=(native.st_dev, native.st_ino),
                                    launch_report=lambda: b"", observe=lambda: None)
            original_lstat = Path.lstat

            def lstat(path):
                entry = original_lstat(path)
                return SimpleNamespace(st_mode=stat.S_IFSOCK) if path == sock else entry

            def fake_launch(kind, command, _cwd, _env, _deadline, **_kwargs):
                self.assertEqual(kind, "postgres")
                server_data = Path(command[command.index("-D") + 1])
                setting, = [arg.split("=", 1)[1] for arg in command
                            if arg.startswith("unix_socket_directories=")]
                bind_path = Path(setting) / socket_name
                runtime_control = server_data / "global/pg_control"
                self.assertTrue(server_data.is_absolute())
                self.assertTrue(runtime_control.samefile(control))
                self.assertTrue((server_data / setting).samefile(socket))
                self.assertTrue(client_socket.samefile(socket))

                alias_lifetime.close()
                self.assertFalse(alias.exists())
                try:
                    contents = runtime_control.read_bytes()
                except FileNotFoundError as error:
                    self.assertEqual(error.errno, errno.ENOENT)
                    self.assertEqual(runtime_control, client_data / "global/pg_control")
                    self.assertEqual(control.read_bytes(), b"fixture control")
                    self.fail("server data path lost with runner alias")
                self.assertEqual(contents, control.read_bytes())
                self.assertTrue(runtime_control.samefile(control))
                self.assertLess(len(os.fsencode(bind_path)), 108)
                self.assertTrue((server_data / setting).samefile(socket))
                (server_data / bind_path).write_bytes(b"fixture socket")
                (server_data / bind_path.with_name(lock.name)).write_bytes(b"fixture lock")
                self.assertEqual(sock.read_bytes(), b"fixture socket")
                self.assertEqual(lock.read_bytes(), b"fixture lock")
                lines = [str(child.pid), str(server_data), "10", "5432", setting, "", "0", "ready"]
                (server_data / marker.name).write_text("\n".join(lines))
                return child

            clock = Clock()
            with patch.dict(os.environ, {ownership.JOURNAL_ENV: "", ownership.DEADLINE_ENV: "100"}), \
                    patch.object(ownership.time, "monotonic", clock.read), \
                    patch.object(ownership.time, "sleep", clock.sleep), \
                    patch.object(ownership, "launch", side_effect=fake_launch) as launch, \
                    patch.object(Path, "lstat", autospec=True, side_effect=lstat):
                db = ownership.Postgres(ownership.FixtureRecord())
                db.start(self.root, client_root, client_data, client_socket)
                launch.assert_called_once()
                self.assertTrue(db.ready)
                lines = marker.read_text().splitlines()
                self.assertFalse(Path(lines[4]).is_absolute())
                runtime_socket = data / lines[4]
                lines[4] = str(socket)
                marker.write_text("\n".join(lines))
                self.assertTrue(db._ready(data, socket))
                lines[4] = "../other-socket"
                marker.write_text("\n".join(lines))
                self.assertFalse(db._ready(data, socket))
                (runtime_socket / sock.name).unlink()
                (runtime_socket / lock.name).unlink()
                self.assertFalse(sock.exists())
                self.assertFalse(lock.exists())

                for missing_data, missing_socket in ((client_data, socket), (data, client_socket)):
                    refused = ownership.Postgres(ownership.FixtureRecord())
                    with self.assertRaisesRegex(ownership.LaunchRefused, "^postgres_paths$"):
                        refused.start(self.root, root, missing_data, missing_socket)
                    self.assertIsNone(refused.child)
                    self.assertFalse(refused.launch_uncertain)
                launch.assert_called_once()


class ProcVisibilityTest(MockProcessTest):
    def test_visible_proc_mount_controls_group_scan(self):
        import pg_stage1_owner as ownership

        proc = self.root / "proc"
        caller = proc / "123"
        (caller / "fdinfo").mkdir(parents=True)
        (caller / "stat").write_bytes(b"123 (caller) S 1 123 " + b"0 " * 17)
        (proc / "self").symlink_to("123")
        leader = proc / "4242"
        leader.mkdir()  # The exited leader's stat must not be read.
        member = proc / "4243"
        member.mkdir()
        stat_file = member / "stat"
        covered = "17 1 0:17 / /proc rw - proc proc rw\n"
        visible = "42 17 0:42 / /proc rw - proc proc rw\n"
        valid_fdinfo = "pos:\t0\nflags:\t02300000\nmnt_id:\t42\nino:\t1\n"
        pinned = self.root / "pinned"

        def scan(rows, *, fdinfo=valid_fdinfo, pgrp=4242, expired_at=None,
                 legacy_probe=False, self_pid=123):
            (caller / "mountinfo").write_text(rows, encoding="ascii")
            stat_file.write_bytes(f"4243 (worker ) name) S 123 {pgrp} ".encode() + b"0 " * 17)
            clock = Clock()
            deadline = 11
            fds = []
            reads = []
            open_fd, readlink, scandir = os.open, os.readlink, os.scandir

            def open_proc(path, flags, *, dir_fd=None):
                if clock.now >= deadline:
                    raise UnexpectedDispatch("proc open after deadline")
                if path == "/proc" and dir_fd is None and not fds and flags & os.O_DIRECTORY:
                    fd = open_fd(proc, flags)
                    fds.append(fd)
                    fdinfo_file = caller / "fdinfo" / str(fd)
                    if fdinfo is None:
                        fdinfo_file.unlink(missing_ok=True)
                    else:
                        fdinfo_file.write_text(fdinfo, encoding="ascii")
                    if legacy_probe:
                        proc.rename(pinned)
                    return fd
                if not fds or dir_fd != fds[0] or path not in (
                        f"self/fdinfo/{dir_fd}", "self/mountinfo", "123/stat", "4243/stat"):
                    raise UnexpectedDispatch(f"unmapped proc open: {path!r}")
                reads.append(path)
                fd = open_fd(path, flags, dir_fd=dir_fd)
                fds.append(fd)
                if expired_at == path or (expired_at == "fdinfo" and "/fdinfo/" in path):
                    clock.now = deadline
                return fd

            def read_self(path, *, dir_fd=None):
                if path == "self" and fds and dir_fd == fds[0]:
                    return readlink(path, dir_fd=dir_fd)
                if legacy_probe and not fds and path == "/proc/self" and dir_fd is None:
                    return readlink(proc / "self")
                raise UnexpectedDispatch(f"unmapped proc readlink: {path!r}")

            def open_view(path, *args, **kwargs):
                if legacy_probe and not fds and path == "/proc/self/mountinfo":
                    return open(caller / "mountinfo", *args, **kwargs)
                if "opener" not in kwargs:
                    raise UnexpectedDispatch(f"unmapped proc stream: {path!r}")
                return open(path, *args, **kwargs)

            def scan_dir(fd):
                if not fds or fd != fds[0]:
                    raise UnexpectedDispatch(f"unmapped proc scan: {fd!r}")
                if expired_at == "scandir":
                    clock.now = deadline
                return scandir(fd)

            if expired_at == "entry":
                clock.now = deadline
            with patch.object(os, "open", open_proc), patch.object(os, "readlink", read_self), \
                    patch.object(os, "scandir", scan_dir), patch.object(os, "getpid", return_value=self_pid), \
                    patch.object(ownership, "open", open_view, create=True), \
                    patch.object(ownership.time, "monotonic", clock.read):
                try:
                    result = ownership.group_members(4242, deadline)
                finally:
                    if pinned.exists():
                        pinned.rename(proc)
                    for fd in set(fds):
                        with self.assertRaises(OSError) as closed:
                            os.fstat(fd)
                        self.assertEqual(closed.exception.errno, errno.EBADF)
            self.assertEqual(reads[:2], [f"self/fdinfo/{fds[0]}", "self/mountinfo"])
            self.assertIn("4243/stat", reads[2:])
            return result

        try:
            self.assertIs(scan(covered + visible, legacy_probe=True), True)
        except ownership.RunnerError as error:
            if str(error) != "proc_visibility":
                raise
            self.fail("visible proc mount rejected")

        self.assertIs(scan(visible + covered), True)
        self.assertIs(scan(visible + covered, pgrp=9000), False)
        for option in ("hidepid=off", "hidepid=0"):
            self.assertIs(scan(covered + visible.replace("proc rw\n", f"proc rw,{option}\n")), True)

        for option in ("hidepid=1", "hidepid=2", "hidepid=invisible", "hidepid=unknown",
                       "hidepid=off,hidepid=2", "hidepid", "subset=pid"):
            with self.subTest(option=option), self.assertRaisesRegex(ownership.RunnerError, "^proc_visibility$"):
                scan(covered + visible.replace("proc rw\n", f"proc rw,{option}\n"))
        for rows, fdinfo in (
                (covered + visible.replace("rw -", "rw,hidepid=2 -").replace("proc rw\n", "proc rw,hidepid=0\n"),
                 valid_fdinfo),
                (covered + visible.replace(" - proc ", " - tmpfs "), valid_fdinfo),
                (covered + visible.replace(" / /proc ", " /123 /proc "), valid_fdinfo),
                (covered + visible.replace(" /proc ", " /elsewhere "), valid_fdinfo),
                (covered + visible.replace("42 17", "43 17"), valid_fdinfo),
                (covered + visible + visible, valid_fdinfo),
                (covered + "42 17 0:42 / /proc rw - proc proc\n", valid_fdinfo),
                (covered + visible, None),
                (covered + visible, "pos:\t0\n"),
                (covered + visible, "mnt_id:\t0\n"),
                (covered + visible, "mnt_id:\tbogus\n"),
                (covered + visible, "mnt_id:\t42 extra\n"),
                (covered + visible, valid_fdinfo + "mnt_id:\t42\n"),
                (covered + visible, valid_fdinfo + "mnt_id 42\n"),
        ):
            with self.subTest(rows=rows, fdinfo=fdinfo), \
                    self.assertRaisesRegex(ownership.RunnerError, "^proc_visibility$"):
                scan(rows, fdinfo=fdinfo)

        with self.assertRaisesRegex(ownership.RunnerError, "^proc_namespace$"):
            scan(visible, self_pid=124)
        for point in ("entry", "fdinfo", "self/mountinfo", "scandir", "4243/stat"):
            with self.subTest(point=point), self.assertRaisesRegex(ownership.RunnerError, "^group_scan_deadline$"):
                scan(visible, expired_at=point)


class Stage1OwnershipTest(MockProcessTest):
    def setUp(self):
        super().setUp()
        mode = os.environ.get("WSV5M_ADAPTER", "candidate")
        if mode not in ("BASE", "candidate"):
            raise UnexpectedDispatch("invalid adapter")
        self.base = mode == "BASE"

    def run_suite(self, trace, *, tests=("owned.py",), cancel=None):
        self.serial += 1
        root = self.root / str(self.serial)
        root.mkdir()
        output = io.StringIO()
        with trace.adapter():
            if cancel is None:
                rc = gate.run_suite(root, (root, "psql"), {}, output, tests=tests)
            else:
                rc = gate.run_suite(root, (root, "psql"), {}, output, tests=tests, cancel=cancel)
        self.assertNotIn("content-canary", output.getvalue())
        return SimpleNamespace(rc=rc, output=output.getvalue(), events=trace.events,
                               scratch=list((root / "build").iterdir()),
                               elapsed=trace.clock.now - 10)

    def receipt(self, result):
        print(self._testMethodName, result.rc, round(result.elapsed, 3),
              "retained" if result.scratch else "removed", result.events, result.output.strip())

    def test_authority_after_leader_exit(self):
        result = self.run_suite(ProcessTrace(self.base, survivor=True, ignore_term=True))
        self.receipt(result)
        if self.base:
            self.assertEqual(result.rc, 0)
            self.assertEqual(result.events[1:], [("reap", 0), ("SIGTERM", True), ("cached", 0)])
            self.fail("P1: group delivery followed consuming wait")
        self.assertEqual(result.rc, 0)
        self.assertEqual(result.events[1:], [
            ("observe", 0), ("SIGTERM", False), ("SIGKILL", False), ("reap", 0), ("final", False),
        ])
        for kwargs, expected in (({"lost": True}, ("lost", 4242)),
                                 ({"foreign": True}, ("final", True))):
            refused = self.run_suite(ProcessTrace(False, **kwargs))
            self.assertEqual(refused.rc, 1)
            self.assertEqual(refused.events.count(expected), 1)
            self.assertIn("reason=runner_error", refused.output)
            self.assertNotIn("PASS", refused.output)
            self.assertTrue(refused.scratch)
            self.assertFalse(any(event[0].startswith("SIG") for event in refused.events))
        trace = ProcessTrace(False, survivor=True)
        trace.identity_fault = True
        refused = self.run_suite(trace)
        self.assertEqual(refused.events[1:], [("observe", 0), ("reap", 0)])
        self.assertTrue(refused.scratch)
        trace = ProcessTrace(False)
        trace.reap_mismatch = True
        refused = self.run_suite(trace)
        self.assertEqual(refused.rc, 1)
        self.assertEqual(refused.events[1:], [("observe", 0), ("reap", 0)])
        self.assertTrue(refused.scratch)

        trace = ProcessTrace(False, survivor=True, ignore_term=True)
        trace.after_term = lambda: setattr(trace, "members_unknown", True)
        refused = self.run_suite(trace)
        self.assertEqual(refused.events[1:], [("observe", 0), ("SIGTERM", False), ("reap", 0)])
        self.assertIn("reason=runner_error", refused.output)
        self.assertTrue(refused.scratch)

        trace = ProcessTrace(False, survivor=True)
        trace.report_fault = True
        refused = self.run_suite(trace)
        self.assertEqual(refused.events[1:], [("observe", 0), ("reap", 0), ("final", True)])
        self.assertIn("reason=runner_error", refused.output)
        self.assertTrue(refused.scratch)

    def test_timeout_and_cached_exit(self):
        with patch.object(gate, "TEST_SECONDS", 2):
            timed = self.run_suite(ProcessTrace(self.base, hung=True, survivor=True, ignore_term=True))
            cached = ProcessTrace(self.base, survivor=True, ignore_term=True)
            observed = self.run_suite(cached)
        self.receipt(timed)
        self.receipt(observed)
        self.assertEqual(timed.rc, 124)
        self.assertIn("TIMED_OUT reason=test_deadline", timed.output)
        self.assertIn(("SIGKILL", False), timed.events)
        self.assertLessEqual(timed.elapsed, 12.001)
        self.assertEqual(observed.rc, 0)
        self.assertIn(("reap", 0), observed.events)
        if self.base:
            self.assertTrue(cached.survivor)
            self.assertIn(("cached", 0), observed.events)
            self.assertNotIn(("SIGKILL", False), observed.events)
            self.fail("P2: cached leader status hid a surviving group member")
        self.assertFalse(cached.survivor)
        self.assertLess(observed.events.index(("SIGKILL", False)), observed.events.index(("reap", 0)))
        self.assertIn(("reap", -signal.SIGKILL), timed.events)
        self.assertEqual(timed.events[-1], ("final", False))

    def test_publish_after_cleanup(self):
        trace = ProcessTrace(self.base)
        trace.launch_effect = lambda env: (Path(env["TMPDIR"]) / "scratch-marker").write_bytes(b"fixture")
        if self.base:
            with patch.object(gate, "stop_clusters", return_value=False) as recover:
                result = self.run_suite(trace)
        else:
            import pg_stage1_owner as ownership

            with patch.object(ownership, "recover", return_value=False) as recover:
                result = self.run_suite(trace)
        recover.assert_called_once()
        self.assertEqual(result.rc, 1)
        self.assertIn("reason=owned_cluster_cleanup", result.output)
        self.assertEqual((result.scratch[0] / "scratch-marker").read_bytes(), b"fixture")
        self.receipt(result)
        if self.base:
            self.assertIn("PASS test=owned.py", result.output)
            self.assertIn("passed=1 failed=1", result.output)
            self.fail("file verdict: zero with unresolved cleanup reported PASS")
        self.assertIn("passed=0 failed=1", result.output)
        self.assertNotIn("PASS", result.output)
        for status in (0, 23, -signal.SIGTERM):
            result = self.run_suite(ProcessTrace(False, status=status))
            self.assertEqual(result.rc, int(bool(status)))
            self.assertIn("reason=test_exit" if status else "PASS test=owned.py", result.output)
            self.assertIn(("reap", status), result.events)
            self.assertFalse(result.scratch)

    def test_no_marker_directed_recovery(self):
        trace = ProcessTrace(self.base)
        survivor = ProcessTrace(self.base)
        survivor.process.pid = 4243
        trace.clock = survivor.clock
        marker = b"foreign PID is never a delivery target"
        overlap = []
        retained = []

        def create(env):
            data = Path(env["TMPDIR"]) / "nested" / "data"
            data.mkdir(parents=True)
            (data / "postmaster.pid").write_bytes(marker)
            if overlap:
                outer = overlap[0]
                self.assertTrue(outer.is_dir())
                self.assertNotEqual(data.resolve().parents[1], outer)

        trace.launch_effect = create

        def historical_stop(command, *, timeout, env, **_kwargs):
            data = Path(command[2])
            self.assertEqual(command[3:], ["stop", "-m", "immediate", "-w", "-t", "5"])
            self.assertEqual(Path(command[0]).name, "pg_ctl")
            self.assertEqual(timeout, 8)
            self.assertEqual((data / "postmaster.pid").read_bytes(), marker)
            self.assertTrue(data.is_relative_to(Path(env["TMPDIR"]).resolve()))
            self.assertTrue(overlap[0].is_dir())
            trace.events.append(("marker_stop", True))
            return subprocess.CompletedProcess(command, 0)

        def interleave(env):
            outer = Path(env["TMPDIR"]).resolve(strict=True)
            overlap.append(outer)
            with patch.object(subprocess, "run", historical_stop if self.base else subprocess.run):
                result = self.run_suite(trace)
            self.receipt(result)
            self.assertTrue(outer.is_dir())
            self.assertEqual(result.rc, 0 if self.base else 1)
            self.assertEqual(("marker_stop", True) in result.events, self.base)
            self.assertEqual(bool(result.scratch), not self.base)
            if result.scratch:
                self.assertNotIn("PASS", result.output)
                self.assertLessEqual(result.elapsed, 5.001)
                retained.append(result.scratch[0] / "nested/data/postmaster.pid")
                self.assertEqual(retained[0].read_bytes(), marker)

        survivor.launch_effect = interleave
        clean = self.run_suite(survivor)
        self.assertEqual(len(overlap), 1)
        self.assertFalse(overlap[0].exists())
        self.assertEqual(clean.rc, 0)
        self.assertFalse(clean.scratch)
        if self.base:
            self.fail("recovery: marker selected native stop")
        self.assertEqual(retained[0].read_bytes(), marker)
        overlap.clear()
        trace = ProcessTrace(False, lost=True)
        trace.launch_effect = create
        refused = self.run_suite(trace)
        self.assertEqual(refused.rc, 1)
        self.assertIn("reason=runner_error", refused.output)
        self.assertTrue(refused.scratch)

    def test_fixture_owns_foreground_pg(self):
        self.fixture_contract(audit=False)

    def test_audit_owns_foreground_pg(self):
        self.fixture_contract(audit=True)

    def fixture_contract(self, *, audit):
        for keep in (False, True):
            model = FixtureTrace(self, audit=audit, keep=keep)
            model.run()
            self.assertEqual(model.events[-1], "pg_ctl_stop" if self.base else "reap")
            self.assertEqual(model.root.exists(), keep)
            if audit:
                self.assertEqual(model.events.count("commit_write"), 2)
                self.assertEqual(model.events.count(("held_wait", 5)), 2)
                self.assertEqual(model.events.count("commit_consumed"), 2)
                self.assertLess(model.events.index("contended"), model.events.index("commit_ack"))
                self.assertLess(model.events.index("commit_ack"), model.events.index("commit_consumed"))
                self.assertLess(model.events.index("commit_consumed"),
                                model.events.index("retry_after_commit"))
            print(self._testMethodName, "keep=", keep, model.events)
        model = FixtureTrace(self, audit=audit, fault="sql" if not audit else "saga")
        primary = AssertionError if audit else subprocess.CalledProcessError
        with self.assertRaises(primary):
            model.run()
        self.assertIn("sql_insert" if audit else "platform.sql", model.events)
        self.assertFalse(model.root.exists())
        self.assertEqual(model.events[-1], "pg_ctl_stop" if self.base else "reap")

        model = FixtureTrace(self, audit=audit, fault="stop_status")
        with self.assertRaises(subprocess.CalledProcessError if self.base else gate.RunnerError) as raised:
            model.run()
        self.assertIsInstance(raised.exception.__context__, primary)
        self.assertTrue(model.root.exists())
        self.assertEqual(model.events.count("pg_ctl_stop" if self.base else "fast_stop"), 1)
        if not self.base:
            self.assertIn(("reap", 23), model.trace.events)

        model = FixtureTrace(self, audit=audit, fault="readiness")
        with self.assertRaises(subprocess.TimeoutExpired if self.base else gate.RunnerError) as raised:
            model.run()
        self.assertEqual(model.root.exists(), not self.base)
        self.assertNotIn("platform.sql", model.events)
        self.assertAlmostEqual(model.clock.now, 30)
        if not self.base:
            self.assertIsInstance(raised.exception.__context__, gate.LaunchRefused)
            self.assertIn(("reap", 0), model.trace.events)

        model = FixtureTrace(self, audit=audit, fault="stop_deadline")
        with self.assertRaises(subprocess.TimeoutExpired if self.base else gate.RunnerError) as raised:
            model.run()
        self.assertTrue(model.root.exists())
        self.assertAlmostEqual(model.clock.now, 30)
        if not self.base:
            self.assertEqual(str(raised.exception), "reap_deadline")
            self.assertFalse(model.trace.reaped)
        if audit:
            model = FixtureTrace(self, audit=True, fault="abort")
            with self.assertRaises(AssertionError):
                model.run()
            self.assertEqual(model.events.count("held_abort"), 1)
            self.assertEqual(model.events.count(("held_wait", 3)), 1)
            self.assertNotIn("commit_write", model.events)
            self.assertLess(model.events.index("contended"), model.events.index("held_abort"))
            self.assertFalse(model.root.exists())
            self.assertEqual(model.events[-1], "pg_ctl_stop" if self.base else "reap")
        if self.base:
            self.fail("F2: audit delegated PostgreSQL custody to pg_ctl" if audit else
                      "F1: fixture delegated PostgreSQL custody to pg_ctl")
        model = FixtureTrace(self, audit=audit, keep=False, foreign=True)
        with self.assertRaises(gate.RunnerError):
            model.run()
        self.assertEqual((model.root / "data/postmaster.pid").read_bytes(), b"foreign")
        self.assertEqual(model.events.count("fast_stop"), 1)
        model = FixtureTrace(self, audit=audit, keep=False, missing=True)
        model.run()
        self.assertFalse(model.root.exists())
        self.assertEqual(model.events[-2:], ["fast_stop", "reap"])

    def test_withdrawal_before_and_after_exec(self):
        if self.base:
            cli = self.run_suite(ProcessTrace(True))
            pg = FixtureTrace(self, audit=False, keep=False)
            pg.run()
            self.assertEqual(cli.events[0], ("launch", "owned.py"))
            self.assertIn("pg_ctl_start", pg.events)
            self.receipt(cli)
            self.fail("bootstrap: launch lacked parent-death binding")

        import pg_stage1_owner as ownership

        for kind, death_signal in (("cli", signal.SIGKILL), ("postgres", signal.SIGINT)):
            self.bootstrap_contract(ownership, kind, death_signal)
        for report, status in ((b"", 0), (b"S", 125), (b"E", 126), (b"", -signal.SIGKILL),
                               (b"E", 0), (b"C", -signal.SIGKILL)):
            result = self.run_suite(ProcessTrace(False, report=report, status=status))
            self.assertEqual(result.rc, 1)
            self.assertIn(("reap", status), result.events)
            self.assertIn("test_exit" if report == b"C" else "test_launch", result.output)
            self.assertNotIn("PASS", result.output)
            self.assertFalse(any(event[0].startswith("SIG") for event in result.events))
            self.assertEqual(bool(result.scratch), not report or (report == b"E" and status == 0))
            if status == 0:
                self.assertIn("passed=0 failed=1", result.output)
            self.receipt(result)

    def bootstrap_contract(self, ownership, kind, death_signal):
        class ExecHandoff(BaseException):
            pass

        for fault in (None, "parent", "arm", "mode", "exec"):
            events = []

            def prctl(option, value):
                events.append(("prctl", option, value))
                if fault == "arm" and option == 1:
                    raise OSError(errno.EINVAL, "synthetic")

            def ppid():
                events.append(("parent",))
                return 0 if fault == "parent" else 42

            def check(fd):
                events.append(("pin", fd))
                if fault == "mode":
                    raise ownership.LaunchRefused("executable_mode")

            def execve(fd, argv, _env):
                events.append(("exec", fd))
                self.assertEqual(fd, executable)
                self.assertEqual(argv[0], "/fixture/workload")
                if fault == "exec":
                    raise OSError(errno.ENOENT, "synthetic")
                raise ExecHandoff()

            reader, writer = os.pipe()
            executable = os.dup(reader)
            with contextlib.ExitStack() as stack:
                for fd in (reader, writer, executable):
                    stack.callback(os.close, fd)
                for namespace, name, callback in (
                    (ownership, "_prctl", prctl), (ownership, "_ordinary_executable", check),
                    (os, "getppid", ppid), (os, "execve", execve),
                    (signal, "signal", lambda sig, action: events.append(("reset", sig, action))),
                    (signal, "pthread_sigmask", lambda how, mask: events.append(("mask", how, mask))),
                ):
                    stack.enter_context(patch.object(namespace, name, callback))
                args = (kind, 42, death_signal, executable, writer, ownership.time.monotonic() + 10,
                        ["/fixture/workload", "/fixture/script"])
                if fault is None:
                    with self.assertRaises(ExecHandoff):
                        ownership.bootstrap(*args)
                    self.assertEqual(events[-1], ("exec", executable))
                else:
                    code = ownership.bootstrap(*args)
                    self.assertEqual(code, 125 if fault in ("parent", "arm") else 126)
                    self.assertEqual(os.read(reader, 2), b"S" if code == 125 else b"E")
            needle = ("prctl", 1, death_signal)
            arm = events.index(needle)
            self.assertEqual(events[arm - 1], ("prctl", 38, 1))
            self.assertTrue(any(event[0] == "reset" and event[1:] == (signal.SIGINT, signal.SIG_DFL)
                                for event in events[:arm]))
            self.assertEqual(events[arm - 2], ("mask", signal.SIG_SETMASK, set()))
            if fault != "arm":
                self.assertEqual(events[arm + 1], ("parent",))
            if fault in ("parent", "arm", "mode"):
                self.assertFalse(any(event[0] == "exec" for event in events))
            print(kind, fault, [event[0] for event in events[arm - 2:]],
                  "reset_count=", arm - 2)

    def test_audit_commit_wait_requires_consumed_ack(self):
        model = FixtureTrace(self, audit=True, mutate=True)
        with self.assertRaises(UnexpectedDispatch) as raised:
            model.run()
        self.assertEqual(str(raised.exception), "unexpected transaction wait")
        self.assertNotIn("commit_consumed", model.events)
        self.assertIn("commit_write", model.events)


class TransactionTrace:
    """Feed the real Held reader only after its corresponding write."""

    def __init__(self, events):
        self.events = events
        self.returncode = None
        self.inbox = []
        self.stdin = SimpleNamespace(write=self.write, close=self.close, flush=lambda: None)
        # Each reader invocation needs a fresh iterator over available lines.
        self.stdout = self
        self.stderr = io.StringIO()
        self.reader = None

    def __iter__(self):
        while self.inbox:
            yield self.inbox.pop(0)

    def write(self, text):
        if "BEGIN;" in text and text.endswith("SELECT 'HELD';\n"):
            self.events.append("held_write")
            self.inbox.append("HELD\n")
            self.reader()
        elif text == "COMMIT;SELECT 'COMMITTED';\n" and self.returncode is None:
            self.events.append("commit_write")
        else:
            raise UnexpectedDispatch("unknown transaction write")

    def close(self):
        if self.events[-1] != "commit_write":
            raise UnexpectedDispatch("commit fence out of order")
        self.inbox.append("COMMITTED\n")
        self.events.append("commit_ack")
        self.reader()

    def poll(self):
        return self.returncode

    def wait(self, *, timeout):
        expected = 3 if self.returncode == -signal.SIGTERM else 5
        if timeout != expected or self.events[-1] != ("held_abort" if expected == 3 else "commit_consumed"):
            raise UnexpectedDispatch("unexpected transaction wait")
        self.events.append(("held_wait", timeout))
        if expected == 5:
            self.returncode = 0

    def terminate(self):
        if self.returncode is not None:
            raise UnexpectedDispatch("transaction already settled")
        self.events.append("held_abort")
        self.returncode = -signal.SIGTERM


class FixtureTrace:
    """Run fixture entry, real audit SQL control flow and owned close."""

    def __init__(self, test, *, audit, keep=False, fault=None, foreign=False, missing=False,
                 mutate=False):
        self.test = test
        self.audit = audit
        self.mutate = mutate
        self.keep = keep
        self.fault = fault
        self.foreign = foreign
        self.missing = missing
        self.root = None
        self.events = []
        self.clock = Clock()
        self.trace = ProcessTrace(False, hung=True, report=b"")
        self.trace.clock = self.clock
        self.transactions = []
        self.claims = 0
        self.cleanup_attempts = 0
        self.repo = Path(tempfile.mkdtemp(dir=test.root, prefix="repo."))
        for path, content in (
            ("supabase/functions/delete-user/blob_cleanup_allowlist_test.ts", "const platform = `sql`;"),
            ("supabase/functions/_shared/audit_cloud_admission_test.ts", "const PLATFORM = `sql`;"),
            ("supabase/functions/_shared/pglite_migration_test_helper.ts",
             "const PGLITE_PLATFORM_EXTENSION_SHIM = `sql`;"),
            ("supabase/migrations/000.sql", "SELECT 1;"),
        ):
            target = self.repo / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(content)

    def command(self, args, **kwargs):
        binary = Path(args[0]).name
        if binary == "initdb":
            self.test.assertEqual(kwargs["timeout"], 20)
            self.test.assertTrue(kwargs["check"])
            self.data = Path(args[2])
            self.root = self.data.parent
            self.data.mkdir()
            self.events.append("initdb")
        elif binary == "pg_ctl" and self.test.base:
            self.historical_control(args, kwargs)
        elif binary == "fixture-psql" and "-f" in args:
            self.file_sql(args, kwargs)
        elif binary == "fixture-psql" and self.audit and "input" in kwargs:
            return self.audit_sql(args, kwargs)
        else:
            raise UnexpectedDispatch("unexpected fixture command")

    def historical_control(self, args, kwargs):
        self.test.assertEqual(kwargs["timeout"], 20)
        self.test.assertTrue(kwargs["check"])
        self.test.assertEqual(Path(args[2]), self.data)
        if args[-1] == "start":
            self.events.append("pg_ctl_start")
            (self.data / "postmaster.pid").write_text("4242")
            if self.fault == "readiness":
                self.clock.now += 20
                raise subprocess.TimeoutExpired("synthetic start", 20)
        elif args[3:] == ["stop", "-m", "fast"]:
            self.events.append("pg_ctl_stop")
            if self.fault == "stop_deadline":
                self.clock.now += 20
                raise subprocess.TimeoutExpired("synthetic stop", 20)
            if self.fault == "stop_status":
                raise subprocess.CalledProcessError(23, "synthetic stop")
            (self.data / "postmaster.pid").unlink()
        else:
            raise UnexpectedDispatch("unexpected historical PG control")

    def file_sql(self, args, kwargs):
        self.test.assertIn("pg_ctl_start" if self.test.base else "readiness", self.events)
        self.test.assertEqual(kwargs["timeout"], 20)
        self.test.assertTrue(kwargs["check"])
        name = Path(args[-1]).name
        self.events.append(name)
        marker = self.data / "postmaster.pid"
        if self.foreign:
            marker.write_bytes(b"foreign")
        elif self.missing:
            marker.unlink(missing_ok=True)
        if name == "platform.sql" and (self.fault == "sql" or
                                       (not self.audit and self.fault == "stop_status")):
            raise subprocess.CalledProcessError(3, "synthetic platform")

    def audit_sql(self, args, kwargs):
        sql = kwargs["input"]
        self.test.assertTrue(kwargs["text"] and kwargs["capture_output"])
        self.test.assertIn("000.sql", self.events)
        if sql.startswith("SET statement_timeout"):
            self.test.assertEqual(kwargs["timeout"], 5)
            self.test.assertIsNone(self.transactions[-1].poll())
            self.events.append("contended")
            rc, err = (3, "57014") if self.fault == "abort" else (3, "55P03 sync_owner_busy")
            return subprocess.CompletedProcess(args, rc, "", err)
        if kwargs["timeout"] == 5:
            self.test.assertEqual(self.transactions[-1].poll(), 0)
            if "reserve_own_sync_blob_upload" in sql:
                return subprocess.CompletedProcess(args, 3, "", "42501")
            if "assert_account_deletion_catalog_allowlist" in sql:
                return subprocess.CompletedProcess(
                    args, 3, "", "unallowlisted_auth_user_table fixture_unknown_fk_only")
            raise UnexpectedDispatch("unknown bounded audit call")
        self.test.assertEqual(kwargs["timeout"], 8)
        out, rc, err = self.audit_result(sql)
        return subprocess.CompletedProcess(args, rc, out, err)

    def audit_result(self, sql):
        if "INSERT INTO auth.users" in sql:
            self.events.append("sql_insert")
            if self.fault in ("saga", "stop_status"):
                return "", 3, "synthetic SQL refusal"
        elif "reserve_own_sync_blob_upload" in sql:
            match = re.search(r"reserve_own_sync_blob_upload\('([^']+)'", sql)
            return json.dumps({"storageKey": match[1]}), 0, ""
        elif "begin_account_deletion" in sql:
            return "operation", 0, ""
        elif "delete_account_relational_data" in sql:
            if self.transactions:
                self.test.assertEqual(self.transactions[-1].poll(), 0)
                self.events.append("retry_after_commit")
            return '{"complete": true}', 0, ""
        elif "account_deletion_relational_residuals" in sql:
            return '{"synthetic": 0}', 0, ""
        elif sql.startswith("SELECT count("):
            if "000000000701" in sql:
                return "0", 0, ""
            if self.transactions and "sync_blob_" in sql:
                return str(int(self.transactions[-1].poll() == 0)), 0, ""
            return "1", 0, ""
        elif "finalize_own_sync_blob_upload" in sql:
            return "", 3, "42501"
        elif "claim_sync_blob_cleanup_jobs" in sql:
            self.claims += 1
            return json.dumps({"user_id": "11111111-1111-4111-8111-000000000501",
                               "lease": f"synthetic-{self.claims}"}), 0, ""
        elif "record_sync_blob_cleanup_attempt" in sql:
            self.cleanup_attempts += 1
            return "t", 0, ""
        elif sql.startswith("SELECT attempt_count FROM public.sync_blob_cleanup_jobs"):
            return str(self.cleanup_attempts), 0, ""
        elif "assert_account_deletion_catalog_allowlist" in sql:
            return "", 3, "unallowlisted_user_table fixture_unknown_owner"
        elif not any(token in sql for token in (
            "INSERT INTO public.user_subscriptions", "public.initialize_own_sync_encryption_v3(",
            "acquire_account_deletion_lease", "checkpoint_account_deletion",
            "DELETE FROM auth.sessions", "UPDATE public.sync_blob_upload_reservations",
            "UPDATE public.sync_blob_cleanup_jobs",
            "CREATE TABLE public.fixture_unknown", "DROP TABLE public.fixture_unknown",
        )):
            raise UnexpectedDispatch("unknown audit SQL")
        return "", 0, ""

    def psql(self, args, **kwargs):
        self.test.assertEqual(args[0], "fixture-psql")
        self.test.assertEqual(kwargs, {"stdin": subprocess.PIPE, "stdout": subprocess.PIPE,
                                       "stderr": subprocess.PIPE, "text": True, "bufsize": 1})
        model = TransactionTrace(self.events)
        self.transactions.append(model)
        return model

    def thread(self, *, target, daemon):
        self.test.assertTrue(daemon)
        self.transactions[-1].reader = target
        return SimpleNamespace(start=target)

    def launch(self, kind, args, _cwd, _env, deadline, **_kwargs):
        self.test.assertEqual(kind, "postgres")
        self.test.assertEqual(args[1:4], ["-D", str(self.data.resolve()), "-c"])
        self.test.assertIn("listen_addresses=", args)
        self.test.assertEqual(deadline - self.clock.now, 20)
        self.events.append("foreground")
        socket_dir = self.root / "socket"
        socket_setting, = [arg.split("=", 1)[1] for arg in args
                           if arg.startswith("unix_socket_directories=")]
        self.test.assertEqual(socket_setting, "../socket")
        marker = [str(self.trace.process.pid), args[2], "10", "5432",
                  socket_setting, "", "0", "starting" if self.fault == "readiness" else "ready   "]
        (self.data / "postmaster.pid").write_text("\n".join(marker))
        self.sock = socket_dir.resolve() / ".s.PGSQL.5432"
        self.sock.touch()
        self.trace.launched = True
        return self.trace.child()

    def lstat(self, path):
        if path == getattr(self, "sock", None):
            self.events.append("readiness")
            return SimpleNamespace(st_mode=stat.S_IFSOCK)
        return self.original_lstat(path)

    def stat(self, path, *args, **kwargs):
        if path == f"/proc/{self.trace.process.pid}/exe":
            return SimpleNamespace(st_dev=34, st_ino=56)
        return self.original_stat(path, *args, **kwargs)

    def stop(self, pid, sig):
        self.test.assertEqual((pid, sig), (self.trace.process.pid, signal.SIGINT))
        self.test.assertFalse(self.trace.reaped)
        self.events.append("fast_stop")
        if self.fault == "stop_deadline":
            return
        self.trace.hung = False
        self.trace.status = 23 if self.fault == "stop_status" else 0
        if not self.foreign and self.trace.status == 0:
            (self.data / "postmaster.pid").unlink(missing_ok=True)

    def reap(self, pid, flags):
        self.events.append("reap")
        return self.trace.reap(pid, flags)

    def run(self):
        import threading

        # The BASE adapter can load this driver from outside the runner checkout.
        fixture_dir = Path(gate.__file__).resolve().parents[2] / "test/postgres"
        with patch.object(sys, "path", [str(fixture_dir), *sys.path]):
            import postgres_migration_fixture as fixture
            import audit_blob_deletion_catalog_test as audit

        if self.mutate:
            # In-memory negative control: the owner never consumes its COMMITTED line.
            source = Path(audit.__file__).read_text()
            self.test.assertEqual(source.count("self.boundary('COMMITTED');"), 1)
            mutant = ModuleType("audit_blob_deletion_catalog_test")
            mutant.__file__ = audit.__file__
            exec(source.replace("self.boundary('COMMITTED');", ""), mutant.__dict__)
            audit = mutant
        for product in (fixture, audit):
            self.test.assertEqual(Path(product.__file__).resolve().parents[2], Path.cwd().resolve())
        original_mkdtemp = tempfile.mkdtemp
        self.original_lstat = Path.lstat
        self.original_stat = os.stat
        with contextlib.ExitStack() as stack:
            def use(namespace, name, **kwargs):
                return stack.enter_context(patch.object(namespace, name, **kwargs))

            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            use(tempfile, "mkdtemp", side_effect=lambda *, prefix: original_mkdtemp(prefix=prefix, dir=self.repo))
            use(subprocess, "run", side_effect=self.command)
            use(gate.time, "monotonic", side_effect=self.clock.read)
            use(gate.time, "sleep", side_effect=self.clock.sleep)
            use(sys, "argv", new=["audit", "--pg-bin", "/fiction", "--psql", "fixture-psql"]
                + (["--keep"] if self.keep else []))
            if not self.test.base:
                import pg_stage1_owner as ownership

                use(ownership, "launch", side_effect=self.launch)
                use(ownership.owned_process, "identity", side_effect=self.trace.identity)
                use(os, "kill", side_effect=self.stop)
                use(os, "waitid", side_effect=self.trace.observe)
                use(os, "waitpid", side_effect=self.reap)
                use(os, "stat", side_effect=self.stat)
                use(Path, "lstat", autospec=True, side_effect=self.lstat)
            if self.audit:
                events = self.events

                class Witness(queue.Queue):
                    def get(self, *args, **kwargs):
                        item = super().get(*args, **kwargs)
                        if item == "COMMITTED":
                            events.append("commit_consumed")
                        return item

                use(audit, "__file__", new=str(self.repo / "test/postgres/audit.py"))
                use(subprocess, "Popen", side_effect=self.psql)
                use(threading, "Thread", side_effect=self.thread)
                use(queue, "Queue", side_effect=Witness)
                audit.main()
            else:
                use(fixture, "__file__", new=str(self.repo / "test/postgres/fixture.py"))
                db = fixture.PostgresMigrationFixture("/fiction", "fixture-psql", keep=self.keep)
                with db:
                    self.test.assertEqual(db.root, self.root)


class PopenTrace:
    """Intercept the pinned launcher at birth and drive only inert handles."""

    def __init__(self, *children, on_birth=None, on_exit=None, fault=None):
        self.children = children
        self.clock = Clock()
        self.calls = []
        self.on_birth = on_birth
        self.on_exit = on_exit
        self.fault = fault
        self.close_fault = False
        self.fault_fd = None
        self.by_pid = {}
        for index, child in enumerate(children, 4242):
            child.clock = self.clock
            child.process.pid = index
            self.by_pid[index] = child

    def popen(self, argv, *, env, pass_fds, start_new_session, stdout, stderr, **_kwargs):
        index = len(self.calls)
        if index >= len(self.children) or not start_new_session:
            raise UnexpectedDispatch("unexpected birth")
        kind, command = argv[5], argv[12:]
        if kind == "cli" and (stdout, stderr) != (subprocess.DEVNULL, subprocess.DEVNULL):
            raise UnexpectedDispatch("CLI output must remain private")
        self.calls.append((kind, command, env))
        if self.fault == "prebirth":
            raise OSError(errno.EIO, "content-canary /synthetic/launch")
        child = self.children[index]
        child.launch(command, env)
        if child.report:
            os.write(pass_fds[2], child.report)
        if self.fault == "handoff":
            self.fault_fd = pass_fds[2]
        if self.on_birth:
            self.on_birth(index, env)
        return child.process

    def close(self, fd):
        self.original_close(fd)
        if fd == self.fault_fd:
            self.fault_fd = None
            self.close_fault = True
            raise OSError(errno.EIO, "content-canary /synthetic/close")

    def observe(self, target, pid, flags):
        child = self.original(pid)
        event = child.observe(target, pid, flags)
        if event is not None and self.on_exit:
            self.on_exit(child)
        return event

    def stop_pg(self, pid, sig):
        child = self.original(pid)
        if sig != signal.SIGINT or child.reaped or not child.hung:
            raise UnexpectedDispatch("unexpected PG stop")
        child.events.append(("SIGINT", False))
        if self.pg_stop:
            self.pg_stop(child)

    def original(self, pid):
        if type(pid) is not int or pid not in self.by_pid or self.by_pid[pid].process.pid != pid:
            raise UnexpectedDispatch("unknown or invalid address")
        return self.by_pid[pid]

    @contextlib.contextmanager
    def adapter(self, *, pg_stop=None):
        import pg_stage1_owner as ownership

        self.pg_stop = pg_stop
        self.original_close = os.close
        original_held = ownership._held.copy()
        with contextlib.ExitStack() as stack:
            for space, name, model in (
                (subprocess, "Popen", self.popen),
                (os, "close", self.close),
                (os, "waitid", self.observe),
                (os, "waitpid", lambda pid, flags: self.original(pid).reap(pid, flags)),
                (os, "killpg", lambda pid, sig: self.original(pid).send(pid, sig)),
                (os, "kill", self.stop_pg),
                (os, "getpriority", lambda kind, pid: self.original(pid).priority(kind, pid)),
                (ownership, "group_members", lambda pid, end: self.original(pid).members(pid, end)),
                (ownership.owned_process, "identity", lambda pid: self.original(pid).identity(pid)),
                (gate.time, "monotonic", self.clock.read),
                (gate.time, "sleep", self.clock.sleep),
            ):
                stack.enter_context(patch.object(space, name, model))
            try:
                yield
            finally:
                ownership._held.intersection_update(original_held)


class ReviewTest(MockProcessTest):
    def suite(self, *, tests=("owned.py",), output=None, cancel=None, root=None):
        root = root or self.root
        output = output if output is not None else io.StringIO()
        rc = gate.run_suite(root, (root / "bin", "fixture-psql"), {}, output, tests, cancel=cancel)
        report = output.getvalue()
        self.assertNotIn("content-canary", report)
        self.assertNotIn("/synthetic/", report)
        return rc, report, list((root / "build").iterdir())

    def cancellation(self):
        cancel = gate.Cancellation()
        cancel.active = True
        return cancel

    def fixture(self, root=None):
        import pg_stage1_owner as ownership

        root = root or self.root / "fixture"
        data, socket = root / "data", root / "socket"
        for path in (data, socket):
            path.mkdir(parents=True, exist_ok=True)
        executable = self.root / "postgres"
        executable.write_bytes(b"\x7fELF synthetic")
        db = ownership.Postgres(ownership.FixtureRecord())
        db.record.bind(root, data)
        return db, root, data, socket


class GateFailureEvidenceTest(ReviewTest):
    def test_disappearing_stat_continues_same_group_scan(self):
        import pg_stage1_owner as ownership

        trace = ProcessTrace(False)
        trace.launched = True
        child = ownership.Child(trace.process, None, 123, (34, 56))
        child.report = b"C"
        scan_group = ownership.group_members
        scans, results = [], []
        fault = "open"
        fields = b" (worker) S 123 9000 " + b"0 " * 17

        def scan(pid, deadline):
            scans.append([])
            result = scan_group(pid, deadline)
            results.append(result)
            return result

        def open_stat(path, *_args, **_kwargs):
            scans[-1].append(path)
            if path == "4243/stat" and fault == "open":
                # One such open fits the grace. Repeating the listing would
                # run out of time before reaching the last entry.
                trace.clock.now += 0.06
                raise FileNotFoundError(errno.ENOENT, "synthetic")
            if path == "4243/stat" and fault == "read":
                stream = MagicMock()
                stream.__enter__.return_value.read.side_effect = ProcessLookupError(errno.ESRCH, "synthetic")
                return stream
            if path == "4243/stat" and fault == "permission":
                raise PermissionError(errno.EACCES, "synthetic")
            return io.BytesIO(b"malformed" if fault == "malformed" else path.partition("/")[0].encode() + fields)

        entries = [SimpleNamespace(name=str(pid)) for pid in (4244, 4243, 4245)]
        with trace.adapter(), patch.object(ownership, "group_members", scan), \
                patch.object(ownership, "_require_proc_visibility") as visibility, \
                patch.object(os, "open", return_value=91), patch.object(os, "close"), \
                patch.object(os, "readlink", return_value=str(os.getpid())), \
                patch.object(os, "scandir", side_effect=lambda _fd: contextlib.nullcontext(iter(entries))), \
                patch.object(ownership, "open", open_stat, create=True):
            status = ownership.retire_group(child, 11, 0.1, withdraw=True)
            self.assertEqual(status, 0)
            self.assertEqual(results, [False])
            self.assertEqual(scans, [["4244/stat", "4243/stat", "4245/stat"]])
            self.assertEqual(visibility.call_count, 1)
            self.assertAlmostEqual(trace.clock.now, 10.06)
            self.assertEqual(trace.send_times, [])
            self.assertEqual(trace.events, [("observe", 0), ("reap", 0), ("final", False)])
            for fault in ("read", None):
                self.assertIs(scan(4242, 11), False)
                self.assertEqual(scans[-1], ["4244/stat", "4243/stat", "4245/stat"])
            for fault in ("permission", "malformed"):
                with self.assertRaisesRegex(ownership.RunnerError, "^group_scan$"):
                    scan(4242, 11)

    def test_runner_error_reports_only_first_categorical_detail(self):
        import pg_stage1_owner as ownership

        class PrivateCanaryError(Exception):
            pass

        for expected in ("wait_observation", "proc_scan", "signal_collect",
                         "post_reap_group", "close_report", "recovery", "unknown"):
            root = self.root / expected
            root.mkdir()
            trace = ProcessTrace(False, lost=expected == "wait_observation",
                                 foreign=expected == "post_reap_group")
            trace.reap_mismatch = expected == "signal_collect"
            faults = []
            report_fd = None
            make_child, close_fd = trace.child, os.close

            def child():
                nonlocal report_fd
                owner = make_child()
                if expected == "close_report":
                    report_fd = owner.channel
                return owner

            def close(fd):
                nonlocal report_fd
                close_fd(fd)
                if fd == report_fd:
                    report_fd = None
                    faults.append(expected)
                    raise OSError(errno.EIO, "content-canary /synthetic/close")

            def fault(*_args):
                faults.append(expected)
                if expected == "proc_scan":
                    raise ownership.RunnerError("proc_visibility")
                raise PrivateCanaryError("content-canary /synthetic/fault\nPASS test=forged.py")

            def recover(directory, *_args):
                (directory / "scratch-marker").write_bytes(b"fixture")
                if expected == "recovery":
                    fault()
                # This distinct cleanup failure must not replace the first detail.
                raise PrivateCanaryError("content-canary /synthetic/recovery")

            if expected == "proc_scan":
                trace.members = fault
                trace.reap_mismatch = True
            elif expected == "unknown":
                trace.observe = fault
            trace.child = child
            with trace.adapter(), patch.object(ownership, "recover", recover), patch.object(os, "close", close):
                rc, report, scratch = self.suite(root=root, tests=("owned.py", "unopened.py"),
                                                 cancel=self.cancellation())
            injections = {"proc_scan": 1, "close_report": 1, "recovery": 1, "unknown": 2}
            self.assertEqual(faults, [expected] * injections.get(expected, 0))
            self.assertEqual((rc, len(scratch)), (1, 1))
            self.assertEqual((scratch[0] / "scratch-marker").read_bytes(), b"fixture")
            self.assertEqual(trace.send_times, [])
            self.assertNotIn("PrivateCanaryError", report)
            self.assertNotIn("unopened", report)
            self.assertNotIn("PASS", report)
            primary, diagnostic, summary = report.splitlines()
            reason = "test_launch" if expected == "close_report" else "runner_error"
            self.assertRegex(primary, rf"^FAIL reason={reason} test=owned\.py elapsed_ms=\d+(?: exit_status=0)?$")
            self.assertRegex(summary, r"^PostgreSQL gate: FAIL \(passed=0 failed=1 timed_out=0 elapsed_ms=\d+\)$")
            evidence = " proc_issue=mount_rejected" if expected == "proc_scan" else ""
            self.assertEqual(diagnostic, f"FAIL postgres reason=runner_error detail={expected}{evidence}")

    def test_malformed_launch_report_keeps_category_when_close_fails(self):
        import pg_stage1_owner as ownership

        primaries = set()
        for close_fails in (False, True):
            with self.subTest(close_fails=close_fails):
                root = self.root / f"close-fails-{close_fails}"
                root.mkdir()
                trace = ProcessTrace(False, report=b"X")
                faults = []
                report_fd = None
                make_child, close_fd = trace.child, os.close

                def child():
                    nonlocal report_fd
                    owner = make_child()
                    if close_fails:
                        report_fd = owner.channel
                    return owner

                def close(fd):
                    nonlocal report_fd
                    close_fd(fd)
                    if fd == report_fd:
                        report_fd = None
                        faults.append("close_report")
                        raise OSError(errno.EIO, "content-canary /synthetic/close")

                trace.child = child
                with trace.adapter(), patch.object(ownership, "recover", return_value=True), \
                        patch.object(os, "close", close):
                    rc, report, scratch = self.suite(root=root, tests=("owned.py", "unopened.py"),
                                                     cancel=self.cancellation())
                self.assertEqual(faults, ["close_report"] if close_fails else [])
                self.assertEqual((rc, len(scratch)), (1, 1))
                self.assertEqual(trace.send_times, [])
                self.assertNotIn("unopened", report)
                self.assertNotIn("PASS", report)
                primary, diagnostic, summary = report.splitlines()
                self.assertEqual(diagnostic, "FAIL postgres reason=runner_error detail=launch_report")
                self.assertRegex(primary, r"^FAIL reason=runner_error test=owned\.py elapsed_ms=\d+(?: exit_status=0)?$")
                self.assertRegex(summary, r"^PostgreSQL gate: FAIL \(passed=0 failed=1 timed_out=0 elapsed_ms=\d+\)$")
                primaries.add(re.sub(r"elapsed_ms=\d+", "elapsed_ms=N", primary))
        self.assertEqual(len(primaries), 1)


class ProcScanDiagnosticTest(ReviewTest):
    private = "content-canary /synthetic/stat 4243 worker\nPASS test=forged.py"

    def run_scan(self, *samples, exhaust=False, reap_mismatch=False, term_after_scan=None,
                 foreign=False, tests=("owned.py", "unopened.py")):
        ownership = gate.ownership
        trace = ProcessTrace(False, foreign=foreign)
        trace.reap_mismatch = reap_mismatch
        actual_scan, actual_retire = ownership.group_members, ownership.retire_group
        open_fd, close_fd, is_dir = os.open, os.close, Path.is_dir
        errors, stats, scans = [], [], []
        proc_fd = 91_001

        def child():
            owner = ownership.Child(trace.process, None, os.getpid(), (34, 56))
            owner.report = b"C"
            return owner

        def scan(pid, deadline):
            sample = samples[len(scans)]
            scans.append(sample)
            if sample.get("unknown"):
                return None

            def open_proc(path, flags, **kwargs):
                if path == "/proc":
                    if "proc_open" in sample:
                        raise sample["proc_open"]
                    return proc_fd
                return open_fd(path, flags, **kwargs)

            def open_stream(path, *_args, **_kwargs):
                if path == f"self/fdinfo/{proc_fd}":
                    return io.StringIO("mnt_id:\t42\n")
                if path == "self/mountinfo":
                    if "mount_error" in sample:
                        raise sample["mount_error"]
                    option = ",hidepid=2" if sample.get("mount_rejected") else ""
                    return io.StringIO(f"42 17 0:42 / /proc rw{option} - proc proc rw\n")
                if path not in ("4243/stat", "4244/stat"):
                    raise UnexpectedDispatch("unmapped proc stream")
                stats.append(path)
                entry = sample if path == "4243/stat" else sample.get("later", {})
                if "stat_open" in entry:
                    if entry.get("expire"):
                        trace.clock.now = deadline
                    raise entry["stat_open"]
                stream = MagicMock()
                def close(*_exc):
                    if entry.get("expire_on_close"):
                        trace.clock.now = deadline
                    if "stat_exit" in entry:
                        raise entry["stat_exit"]
                    return False

                stream.__exit__.side_effect = close

                def read():
                    if entry.get("expire"):
                        trace.clock.now = deadline
                    if "stat_read" in entry:
                        raise entry["stat_read"]
                    if path == "4244/stat" and sample.get("malformed"):
                        return b"content-canary"
                    group = "4242" if entry.get("member") else "9000"
                    if entry.get("unknown_group"):
                        group = "unknown"
                    return f"{path.partition('/')[0]} (worker ) with spaces) S 123 {group} ".encode() + b"0 " * 17

                stream.__enter__.return_value.read.side_effect = read
                return stream

            def entries():
                if "list_next" in sample:
                    raise sample["list_next"]
                yield SimpleNamespace(name="4243")
                if "on_next" in sample:
                    sample["on_next"]()
                if sample.get("malformed") or "later" in sample:
                    yield SimpleNamespace(name="4244")

            def scandir(fd):
                if fd != proc_fd:
                    raise UnexpectedDispatch("unmapped proc listing")
                if "list_open" in sample:
                    raise sample["list_open"]
                return contextlib.nullcontext(entries())

            with patch.object(os, "open", open_proc), \
                    patch.object(os, "close", lambda fd: None if fd == proc_fd else close_fd(fd)), \
                    patch.object(os, "readlink", return_value="456" if sample.get("namespace") else "123"), \
                    patch.object(os, "getpid", return_value=123), \
                    patch.object(os, "scandir", scandir), \
                    patch.object(ownership, "open", open_stream, create=True):
                return actual_scan(pid, deadline)

        def retire(*args, **kwargs):
            try:
                return actual_retire(*args, **kwargs)
            except Exception as error:
                errors.append(error)
                raise

        def pause(seconds):
            trace.clock.sleep(seconds)
            if exhaust:
                trace.clock.now = 15.0

        trace.child = child
        term_scans = []
        trace.after_term = lambda: term_scans.append(len(scans))
        self.serial += 1
        root = self.root / str(self.serial)
        root.mkdir()
        with trace.adapter(), patch.object(ownership, "group_members", scan), \
                patch.object(ownership, "retire_group", retire), \
                patch.object(ownership, "recover", return_value=True), \
                patch.object(ownership.time, "sleep", pause), \
                patch.object(Path, "is_dir", lambda path: False if str(path).startswith("/proc/") else is_dir(path)):
            result = self.suite(root=root, tests=tests, cancel=self.cancellation())
        self.assertEqual(term_scans, [] if term_after_scan is None else [term_after_scan])
        self.assertEqual([event for event in trace.events if event[0].startswith("SIG")],
                         [] if term_after_scan is None else [("SIGTERM", False)])
        self.assertEqual(len(scans), len(samples))
        return result, errors, stats, trace.events

    def assert_scan_failure(self, run, evidence="", *, detail="proc_scan"):
        (rc, report, scratch), errors, _, events = run
        self.assertEqual((rc, len(scratch), len(errors)), (1, 1, 1))
        self.assertEqual([event for event in events if event[0] == "launch"], [("launch", "owned.py")])
        self.assertEqual((scratch[0] / "fixture.0").read_bytes(), gate.ownership.JOURNAL_HEADER)
        primary, diagnostic, summary = report.splitlines()
        self.assertRegex(primary, r"^FAIL reason=runner_error test=owned\.py elapsed_ms=\d+ exit_status=0$")
        self.assertRegex(summary, r"^PostgreSQL gate: FAIL \(passed=0 failed=1 timed_out=0 elapsed_ms=\d+\)$")
        suffix = f" {evidence}" if evidence else ""
        self.assertEqual(diagnostic, f"FAIL postgres reason=runner_error detail={detail}{suffix}")
        return errors[0]

    def assert_vanished_pass(self, sample):
        (rc, report, scratch), errors, stats, events = self.run_scan(dict(sample, later={}), tests=("owned.py",))
        self.assertEqual((rc, scratch, errors, stats), (0, [], [], ["4243/stat", "4244/stat"]))
        self.assertEqual(events, [("launch", "owned.py"), ("observe", 0), ("reap", 0), ("final", False)])
        self.assertEqual(len(report.splitlines()), 2)
        self.assertIn("PASS test=owned.py", report)
        self.assertNotIn("proc_", report)

    def test_namespace_rejection(self):
        self.assert_scan_failure(self.run_scan({"namespace": True}), "proc_issue=namespace_rejected")

    def test_proc_mount_rejection(self):
        self.assert_scan_failure(self.run_scan({"mount_rejected": True}), "proc_issue=mount_rejected")

    def test_unreadable_proc_mount_preserves_cause(self):
        fault = PermissionError(errno.EACCES, self.private)
        error = self.assert_scan_failure(self.run_scan({"mount_error": fault}),
                                         "proc_issue=mount_unreadable proc_errno=EACCES")
        self.assertIs(error.__cause__, fault)

    def test_fallback_wait_preserves_original_exception_chain(self):
        fault = PermissionError(errno.EACCES, self.private)
        error = self.assert_scan_failure(self.run_scan({"mount_error": fault}, reap_mismatch=True),
                                         "proc_issue=mount_unreadable proc_errno=EACCES")
        self.assertIsInstance(error.__cause__, gate.ownership.RunnerError)
        self.assertEqual(error.__cause__.args, ("reap_status",))

    def test_proc_directory_open_failure(self):
        fault = FileNotFoundError(errno.ENOENT, self.private)
        error = self.assert_scan_failure(self.run_scan({"proc_open": fault}),
                                         "proc_issue=mount_unreadable proc_op=proc_open proc_errno=ENOENT")
        self.assertIs(error, fault)

    def test_listing_open_failure(self):
        fault = OSError(errno.EIO, self.private)
        error = self.assert_scan_failure(self.run_scan({"list_open": fault}),
                                         "proc_issue=listing proc_op=list_open proc_exception=OSError")
        self.assertIs(error, fault)

    def test_listing_iterator_failure(self):
        fault = OSError(errno.EIO, self.private)
        error = self.assert_scan_failure(self.run_scan({"list_next": fault}),
                                         "proc_issue=listing proc_op=list_next proc_exception=OSError")
        self.assertIs(error, fault)

    def test_listing_disappearance_errno_is_a_refusal(self):
        for operation, code in (("list_open", errno.ENOENT), ("list_next", errno.ESRCH)):
            with self.subTest(operation=operation):
                fault = OSError(code, self.private)
                run = self.run_scan({operation: fault})
                error = self.assert_scan_failure(run, f"proc_issue=listing proc_op={operation} "
                                                 f"proc_errno={errno.errorcode[code]}")
                self.assertIs(error, fault)
                self.assertEqual(run[2], [])

    def test_stat_open_enoent_continues_listing(self):
        self.assert_vanished_pass({"stat_open": FileNotFoundError(errno.ENOENT, self.private)})

    def test_stat_read_esrch_continues_listing(self):
        self.assert_vanished_pass({"stat_read": ProcessLookupError(errno.ESRCH, self.private)})

    def test_stat_open_esrch_continues_listing(self):
        self.assert_vanished_pass({"stat_open": ProcessLookupError(errno.ESRCH, self.private)})

    def test_stat_read_enoent_continues_listing(self):
        self.assert_vanished_pass({"stat_read": FileNotFoundError(errno.ENOENT, self.private)})

    def test_unknown_membership_remains_unresolved(self):
        error = self.assert_scan_failure(self.run_scan({"unknown": True}, exhaust=True),
                                         "proc_issue=unresolved")
        self.assertIsNone(error.__cause__)

    def test_group_presence_after_reap_vetoes_success_after_vanished_entry(self):
        fault = FileNotFoundError(errno.ENOENT, self.private)
        run = self.run_scan({"stat_open": fault, "later": {}}, foreign=True)
        error = self.assert_scan_failure(run, detail="post_reap_group")
        self.assertEqual(error.args, ("group_present_or_unknown",))
        self.assertEqual(run[2], ["4243/stat", "4244/stat"])
        self.assertEqual(run[3], [("launch", "owned.py"), ("observe", 0), ("reap", 0), ("final", True)])

    def test_stat_context_exit_with_disappearance_errno_is_a_refusal(self):
        for code in (errno.ENOENT, errno.ESRCH):
            for vanished_read in (False, True):
                with self.subTest(code=code, vanished_read=vanished_read):
                    fault = OSError(code, self.private)
                    sample = {"stat_exit": fault, "later": {}}
                    if vanished_read:
                        sample["stat_read"] = fault
                    run = self.run_scan(sample)
                    error = self.assert_scan_failure(run, "proc_issue=exception proc_exception=Exception")
                    self.assertIs(error.__cause__, fault)
                    self.assertEqual(run[2], ["4243/stat"])

    def test_stat_read_error_kind_alone_does_not_establish_disappearance(self):
        fault = FileNotFoundError(errno.EIO, self.private)
        error = self.assert_scan_failure(self.run_scan({"stat_read": fault, "later": {}}),
                                         "proc_issue=exception proc_op=stat_read proc_exception=FileNotFoundError")
        self.assertIs(error.__cause__, fault)

    def test_undecodable_group_id_is_a_refusal(self):
        run = self.run_scan({"unknown_group": True, "later": {}})
        error = self.assert_scan_failure(run, "proc_issue=malformed_stat proc_op=stat_parse")
        self.assertIsInstance(error.__cause__, ValueError)
        self.assertEqual(run[2], ["4243/stat"])

    def test_stat_open_eacces_refusal(self):
        fault = PermissionError(errno.EACCES, self.private)
        error = self.assert_scan_failure(self.run_scan({"stat_open": fault}),
                                         "proc_issue=permission proc_op=stat_open proc_errno=EACCES")
        self.assertIs(error.__cause__, fault)

    def test_stat_read_eperm_refusal(self):
        fault = PermissionError(errno.EPERM, self.private)
        error = self.assert_scan_failure(self.run_scan({"stat_read": fault}),
                                         "proc_issue=permission proc_op=stat_read proc_errno=EPERM")
        self.assertIs(error.__cause__, fault)

    def test_malformed_stat_after_valid_comm_with_spaces_and_right_parenthesis(self):
        run = self.run_scan({"malformed": True})
        self.assertEqual(run[2], ["4243/stat", "4244/stat"])
        error = self.assert_scan_failure(run, "proc_issue=malformed_stat proc_op=stat_parse")
        self.assertIsInstance(error.__cause__, IndexError)

    def test_scan_deadline(self):
        self.assert_scan_failure(self.run_scan({"expire": True}), "proc_issue=deadline")

    def test_scan_deadline_with_incomplete_stat_sample(self):
        for operation, code in (("stat_open", errno.ENOENT), ("stat_read", errno.ESRCH)):
            with self.subTest(operation=operation):
                fault = OSError(code, self.private)
                run = self.run_scan({operation: fault, "expire": True, "later": {}})
                error = self.assert_scan_failure(run, f"proc_issue=deadline proc_prior_op={operation} "
                                                 f"proc_prior_errno={errno.errorcode[code]}")
                self.assertEqual(run[2], ["4243/stat"])
                self.assertIsNone(error.__cause__)

    def test_later_entry_deadline_does_not_blame_recovered_disappearance(self):
        fault = FileNotFoundError(errno.ENOENT, self.private)
        run = self.run_scan({"stat_open": fault, "later": {"expire": True}})
        error = self.assert_scan_failure(run, "proc_issue=deadline")
        self.assertEqual(run[2], ["4243/stat", "4244/stat"])
        self.assertIsNone(error.__cause__)

    def test_disappearance_close_deadline_precedes_iterator_advance(self):
        on_next = MagicMock()
        fault = ProcessLookupError(errno.ESRCH, self.private)
        run = self.run_scan({"stat_read": fault, "expire_on_close": True, "on_next": on_next, "later": {}})
        self.assertEqual(on_next.call_count, 0, "iterator advanced after close reached the deadline")
        self.assert_scan_failure(run, "proc_issue=deadline proc_prior_op=stat_read proc_prior_errno=ESRCH")
        self.assertEqual(run[2], ["4243/stat"])

    def test_recovered_disappearance_does_not_mask_unrelated_exception(self):
        fault = RuntimeError(self.private)
        error = self.assert_scan_failure(
            self.run_scan({"stat_open": FileNotFoundError(errno.ENOENT, self.private), "later": {"stat_read": fault}}),
            "proc_issue=exception proc_op=stat_read proc_exception=RuntimeError")
        self.assertIs(error, fault)

    def test_recovered_disappearance_handles_read_only_traceback(self):
        class ReadOnlyTraceback(FileNotFoundError):
            def __setattr__(self, name, value):
                if name == "__traceback__":
                    raise RuntimeError("traceback is read-only")
                super().__setattr__(name, value)

        fault = ReadOnlyTraceback(errno.ENOENT, self.private)
        self.assert_vanished_pass({"stat_open": fault})

    def test_recovered_transient_stays_silent_and_does_not_escape_to_later_run(self):
        fault = FileNotFoundError(errno.ENOENT, self.private)
        self.assert_vanished_pass({"stat_open": fault})
        self.assert_scan_failure(self.run_scan({"expire": True}), "proc_issue=deadline")

    def test_later_member_and_reused_pid_are_observed_without_leaking_prior(self):
        fault = FileNotFoundError(errno.ENOENT, self.private)
        run = self.run_scan({"stat_open": fault, "later": {"member": True}},
                            {"member": True, "malformed": True}, {"expire": True}, term_after_scan=1)
        error = self.assert_scan_failure(run, "proc_issue=deadline")
        # Reused 4243 is now a member, so the second listing stops at it.
        self.assertEqual(run[2], ["4243/stat", "4244/stat", "4243/stat", "4243/stat"])
        self.assertEqual(run[3], [("launch", "owned.py"), ("observe", 0), ("SIGTERM", False), ("reap", 0)])
        self.assertIsNone(error.__cause__)

    def test_private_multiline_class_name_and_payload_are_omitted(self):
        fault = type(self.private, (RuntimeError,), {})(self.private)
        error = self.assert_scan_failure(self.run_scan({"stat_read": fault}),
                                         "proc_issue=exception proc_op=stat_read proc_exception=Exception")
        self.assertIs(error, fault)

    def test_private_class_cannot_impersonate_allowlisted_builtin(self):
        fault = type("RuntimeError", (Exception,), {"__module__": "builtins"})(self.private)
        error = self.assert_scan_failure(self.run_scan({"stat_read": fault}),
                                         "proc_issue=exception proc_op=stat_read proc_exception=Exception")
        self.assertIs(error, fault)


class CustodyLossTest(ReviewTest):
    def test_wait_loss_retains_postgres_data(self):
        import pg_stage1_owner as ownership

        for keep, earlier_fault in ((False, None), (True, None), (False, "postgres_stop_log")):
            case = self.root / str((keep, earlier_fault))
            case.mkdir()
            journal = case / "journal"
            journal.write_bytes(ownership.JOURNAL_HEADER)
            trace = ProcessTrace(False, hung=True, report=b"", lost=True)
            model = PopenTrace(trace)
            env = {ownership.JOURNAL_ENV: str(journal), ownership.DEADLINE_ENV: "100"}
            with patch.dict(os.environ, env), model.adapter():
                db, root, data, socket = self.fixture(case / "fixture")
                marker = data / "postmaster.pid"
                payload = data / "fixture-data"
                payload.write_bytes(b"synthetic PostgreSQL data")
                pending = journal.read_bytes()
                self.assertFalse(marker.exists())
                with self.assertRaisesRegex(ownership.RunnerError, "^wait_observation$") as startup:
                    db.start(self.root, root, data, socket)
                self.assertEqual(startup.exception.__cause__.errno, errno.ECHILD)
                self.assertIs(db.child.process, trace.process)
                self.assertTrue(db.child.wait_lost)
                self.assertFalse(db.launch_uncertain)
                db.close_fault = earlier_fault

                outcomes = []
                for attempt in range(3):
                    reason = None
                    try:
                        db.close(root, data, keep)
                    except ownership.RunnerError as error:
                        reason = str(error)
                    outcomes.append((reason, db.close_deadline, root.exists(),
                                     payload.read_bytes() if payload.exists() else None,
                                     journal.read_bytes()))
                    if attempt == 0 and data.exists():
                        marker.write_text("4243\n")
                    model.clock.now += 3

            self.assertEqual([kind for kind, *_ in model.calls], ["postgres"])
            self.assertEqual(trace.events, [("launch", "-D"), ("lost", trace.process.pid)])
            self.assertFalse(trace.reaped)
            removed = pending + json.dumps([db.record.token, "removed", None]).encode("ascii") + b"\n"
            if not keep and earlier_fault is None and outcomes == [(None, 30, False, None, removed)] * 3:
                self.fail("wait loss allowed fixture disposition")
            reason = earlier_fault or "postgres_close_unresolved"
            self.assertEqual(outcomes, [(reason, 30, True, b"synthetic PostgreSQL data", pending)] * 3)
            self.assertEqual(db.close_fault, reason)
            self.assertEqual(marker.read_text(), "4243\n")
            self.assertFalse((root / "stop.log").exists())


class Stage1ReviewRegressionTest(ReviewTest):
    def test_cancel_during_exit_observation(self):
        admitted_after_cancel = False
        for interrupt in (False, True):
            with self.subTest(interrupt=interrupt):
                root = self.root / str(interrupt)
                root.mkdir()
                cancel = self.cancellation()
                trace = ProcessTrace(False, hung=True)
                observed = []

                def tick(seconds):
                    model_clock_sleep(seconds)
                    trace.hung = False

                def during_exit(_child):
                    if not observed:
                        observed.append("WNOWAIT")
                        if interrupt:
                            cancel(signal.SIGTERM, None)

                model = PopenTrace(trace, on_exit=during_exit)
                model_clock_sleep = model.clock.sleep
                with model.adapter(), patch.object(gate.time, "sleep", tick):
                    rc, report, scratch = self.suite(root=root, cancel=cancel)
                self.assertEqual(observed, ["WNOWAIT"])
                self.assertIn(("reap", 0), trace.events)
                self.assertFalse(scratch)
                self.assertEqual(rc, 143 if interrupt else 0)
                if interrupt and "PASS test=owned.py" in report:
                    self.assertIn("passed=1 failed=0 timed_out=0", report)
                    admitted_after_cancel = True
                    continue
                self.assertIn("CANCELLED reason=signal test=owned.py" if interrupt
                              else "PASS test=owned.py", report)
                if interrupt:
                    self.assertIn("exit_status=0", report)
                    self.assertIn("CANCELLED (passed=0 failed=0 timed_out=0", report)
        if admitted_after_cancel:
            self.fail("cancel: latched cancellation admitted file PASS")

    def test_exit_read_crosses_work_deadline(self):
        accepted_late = []
        for boundary in ("cleanup", "buffered", "read", "buffered-report"):
            with self.subTest(boundary=boundary):
                root = self.root / boundary
                root.mkdir()
                trace = ProcessTrace(False)
                observations = []

                def advance(source):
                    if not observations:
                        observations.append(source)
                        model.clock.now = 12.0

                def during_exit(_child):
                    if boundary == "read":
                        advance("read")

                model = PopenTrace(trace, on_exit=during_exit)
                import pg_stage1_owner as ownership

                read = os.read

                def in_cleanup(pid, deadline):
                    if boundary == "cleanup":
                        advance("cleanup")
                    return trace.members(pid, deadline)

                reads = []

                def report(fd, size):
                    if boundary in ("buffered", "buffered-report"):
                        reads.append(size)
                        if len(reads) == 1:
                            raise BlockingIOError()
                        if boundary == "buffered-report":
                            advance(boundary)
                    return read(fd, size)

                with model.adapter(), patch.object(gate, "TEST_SECONDS", 2), \
                        patch.object(ownership, "group_members", in_cleanup), \
                        patch.object(os, "read", report):
                    rc, output, scratch = self.suite(root=root)
                self.assertEqual(observations, [] if boundary == "buffered" else [boundary])
                if boundary in ("buffered", "buffered-report"):
                    self.assertEqual(reads, [2, 2])
                self.assertIn(("reap", 0), trace.events)
                self.assertFalse(scratch)
                late = boundary in ("read", "buffered-report")
                if late and "PASS test=owned.py" in output:
                    self.assertEqual(rc, 0)
                    accepted_late.append(boundary)
                    continue
                self.assertEqual(rc, 124 if late else 0)
                self.assertIn("TIMED_OUT reason=test_deadline test=owned.py" if late
                              else "PASS test=owned.py", output)
                if late:
                    self.assertIn("exit_status=0", output)
        if accepted_late:
            self.assertEqual(accepted_late, ["read", "buffered-report"])
            self.fail("deadline: a late sample admitted the exit")

    def contradictory_exit_sample(self, cutoff):
        """Report E with exit 0; the cutoff lands inside the same WNOWAIT sample."""
        root = self.root / cutoff
        root.mkdir()
        cancel = self.cancellation()
        trace = ProcessTrace(False, report=b"E", status=0)
        observed = []

        def during_exit(_child):
            if not observed:
                observed.append("WNOWAIT")
                if cutoff == "deadline":
                    model.clock.now = 12.0
                else:
                    cancel(signal.SIGTERM, None)

        model = PopenTrace(trace, on_exit=during_exit)
        with model.adapter(), patch.object(gate, "TEST_SECONDS", 2):
            rc, report, scratch = self.suite(root=root, cancel=cancel)
        self.assertEqual(observed, ["WNOWAIT"])
        self.assertEqual(trace.events[1:], [("observe", 0), ("reap", 0), ("final", False)])
        self.assertEqual(trace.send_times, [])
        self.assertEqual(len(scratch), 1)
        return rc, report.splitlines()

    def test_contradictory_report_at_work_deadline(self):
        rc, lines = self.contradictory_exit_sample("deadline")
        self.assertRegex(lines[0], r"^TIMED_OUT reason=test_deadline test=owned\.py "
                                   r"elapsed_ms=\d+ exit_status=0$")
        self.assertEqual(rc, 124)
        self.assertEqual(lines[1], "FAIL postgres reason=runner_error detail=launch_report")
        self.assertRegex(lines[2], r"^PostgreSQL gate: TIMED_OUT \(passed=0 failed=1 "
                                   r"timed_out=1 elapsed_ms=\d+\)$")
        self.assertEqual(len(lines), 3)

    def test_cancel_during_contradictory_exit_observation(self):
        rc, lines = self.contradictory_exit_sample("cancel")
        self.assertRegex(lines[0], r"^CANCELLED reason=signal test=owned\.py "
                                   r"elapsed_ms=\d+ exit_status=0$")
        self.assertEqual(rc, 143)
        self.assertEqual(lines[1:3], ["FAIL postgres reason=runner_error detail=launch_report",
                                      "CANCELLED postgres reason=signal"])
        self.assertRegex(lines[3], r"^PostgreSQL gate: CANCELLED \(passed=0 failed=1 "
                                   r"timed_out=0 elapsed_ms=\d+\)$")
        self.assertEqual(len(lines), 4)

    def test_cancel_during_summary_write(self):
        for interrupt in (False, True):
            root = self.root / str(interrupt)
            root.mkdir()
            cancel = self.cancellation()
            writes = []

            class Output(io.StringIO):
                def write(self, text):
                    if text.startswith("PostgreSQL gate:"):
                        writes.append("summary")
                        if interrupt:
                            cancel(signal.SIGTERM, None)
                    return super().write(text)

            with PopenTrace(ProcessTrace(False)).adapter():
                rc, report, scratch = self.suite(root=root, cancel=cancel, output=Output())
            self.assertEqual(writes, ["summary"])
            self.assertEqual(cancel.requested, interrupt)
            self.assertIn("PASS test=owned.py", report)
            self.assertIn("PostgreSQL gate: PASS (passed=1 failed=0 timed_out=0", report)
            self.assertFalse(scratch)
            if interrupt and rc == 143:
                self.fail("summary: verdict and rc used different cancellation snapshots")
            self.assertEqual(rc, 0)

    def test_stop_log_failure_still_retires_pg(self):
        self.stop_log_case("none")
        if self.stop_log_case("open"):
            self.fail("close: stop-log failure stranded the original postmaster")
        self.stop_log_case("retry")
        self.stop_log_suite()

    def stop_log_suite(self):
        import pg_stage1_owner as ownership

        cli = ProcessTrace(False, status=23)
        pg = ProcessTrace(False, hung=True, report=b"")
        original_open = Path.open
        faults = []

        def open_path(path, *args, **kwargs):
            if path.name == "stop.log":
                faults.append("stop.log")
                raise OSError(errno.EIO, "content-canary")
            return original_open(path, *args, **kwargs)

        def run_fixture(_index, env):
            parent = Path(env[ownership.JOURNAL_ENV]).parent
            with patch.dict(os.environ, env):
                db, root, data, socket = self.fixture(parent / "fixture")
                with PopenTrace(pg).adapter(pg_stop=lambda child: setattr(child, "hung", False)), \
                        patch.object(ownership.Postgres, "_ready", return_value=True), \
                        patch.object(Path, "open", open_path):
                    db.start(self.root, root, data, socket)
                    with self.assertRaisesRegex(gate.RunnerError, "^postgres_stop_log$"):
                        db.close(root, data, False)

        with PopenTrace(cli, on_birth=run_fixture).adapter():
            rc, report, scratch = self.suite(tests=("owned.py", "absent.py"))
        self.assertEqual((rc, faults, len(scratch)), (1, ["stop.log"], 1))
        self.assertTrue((scratch[0] / "fixture").is_dir())
        self.assertIn(b'"paths"', (scratch[0] / "fixture.0").read_bytes())
        self.assertNotIn(b'"removed"', (scratch[0] / "fixture.0").read_bytes())
        self.assertEqual(pg.events[1:], [("SIGINT", False), ("observe", 0), ("reap", 0)])
        self.assertIn("reason=test_exit test=owned.py", report)
        self.assertIn("FAIL postgres reason=owned_cluster_cleanup", report)
        self.assertIn("passed=0 failed=2 timed_out=0", report)
        self.assertNotIn("absent", report)

    def stop_log_case(self, fault):
        import pg_stage1_owner as ownership

        db, root, data, socket = self.fixture()
        trace = ProcessTrace(False, hung=True, report=b"")
        model = PopenTrace(trace)
        original_open = Path.open
        opens = []

        def open_path(path, *args, **kwargs):
            if path.name == "stop.log":
                opens.append("stop.log")
                if fault == "open":
                    raise OSError(errno.EIO, "content-canary")
            return original_open(path, *args, **kwargs)

        def stop(child):
            if fault != "retry":
                child.hung = False

        def interrupted(_seconds):
            raise InterruptedError(errno.EINTR, "content-canary")

        with model.adapter(pg_stop=stop), patch.object(ownership.Postgres, "_ready", return_value=True), \
                patch.object(Path, "open", open_path):
            db.start(self.root, root, data, socket)
            if fault == "none":
                db.close(root, data, False)
                self.assertFalse(root.exists())
            elif fault == "open":
                with self.assertRaises((OSError, gate.RunnerError)) as caught:
                    db.close(root, data, False)
                self.assertTrue(root.exists())
                self.assertEqual(opens, ["stop.log"])
                if trace.events == [("launch", "-D")] and isinstance(caught.exception, OSError):
                    return True
                self.assertEqual(str(caught.exception), "postgres_stop_log")
                with self.assertRaisesRegex(gate.RunnerError, "^postgres_stop_log$"):
                    db.close(root, data, False)
            else:
                with patch.object(gate.time, "sleep", interrupted), self.assertRaises(InterruptedError):
                    db.close(root, data, False)
                self.assertTrue(root.exists())
                self.assertFalse(trace.reaped)
                deadline = db.close_deadline
                trace.hung = False
                model.clock.now += 3
                with self.assertRaisesRegex(gate.RunnerError, "^postgres_stop$"):
                    db.close(root, data, False)
                self.assertEqual(db.close_deadline, deadline)
                self.assertTrue(root.exists())
        self.assertEqual(trace.events.count(("SIGINT", False)), 1)
        self.assertEqual(trace.events.count(("reap", 0)), 1)

    def test_cli_handoff_after_popen(self):
        for fault in (None, "handoff"):
            root = self.root / str(fault)
            root.mkdir()
            first, second = ProcessTrace(False), ProcessTrace(False)
            model = PopenTrace(first, second, fault=fault)
            with model.adapter():
                rc, report, scratch = self.suite(root=root, tests=("one.py", "two.py"))
            self.assertTrue(first.launched)
            self.assertEqual(model.close_fault, fault == "handoff")
            if fault is None:
                self.assertEqual((rc, len(model.calls), len(scratch)), (0, 2, 0))
                continue
            if (not first.reaped and second.launched and not scratch
                    and "FAIL reason=test_launch test=one.py" in report):
                self.assertEqual(rc, 1)
                self.fail("handoff: runner lost a created child and admitted cleanup or more work")
            self.assertEqual((rc, len(model.calls), len(scratch)), (1, 1, 1))
            self.assertEqual(first.events[1:], [("observe", 0), ("reap", 0), ("final", False)])
            self.assertIn("FAIL reason=runner_error test=one.py", report)
            self.assertIn("exit_status=0", report)
            self.assertIn("passed=0 failed=1 timed_out=0", report)
            self.assertNotIn("PASS", report)

    def test_pg_handoff_after_popen(self):
        import pg_stage1_owner as ownership

        for fault in (None, "handoff", "prebirth"):
            db, root, data, socket = self.fixture()
            trace = ProcessTrace(False, hung=True, report=b"")
            model = PopenTrace(trace, fault=fault)
            with model.adapter(pg_stop=lambda child: setattr(child, "hung", False)), \
                    patch.object(ownership.Postgres, "_ready", return_value=True) as ready:
                if fault is None:
                    db.start(self.root, root, data, socket)
                    self.assertIs(db.child.process, trace.process)
                    self.assertTrue(db.ready)
                    db.close(root, data, False)
                    self.assertFalse(root.exists())
                else:
                    with self.assertRaises((OSError, gate.RunnerError)) as caught:
                        db.start(self.root, root, data, socket)
                    ready.assert_not_called()
                    if fault == "prebirth":
                        self.assertFalse(trace.launched)
                        self.assertFalse(db.launch_uncertain)
                        db.close(root, data, False)
                        self.assertFalse(root.exists())
                        continue
                    self.assertTrue(model.close_fault and trace.launched)
                    if isinstance(caught.exception, OSError) and db.child is None and not db.launch_uncertain:
                        db.close(root, data, False)
                        self.assertFalse(root.exists())
                        self.fail("handoff: PostgreSQL birth became a pre-launch refusal")
                    self.assertTrue(db.launch_uncertain)
                    self.assertIs(db.child.process, trace.process)
                    with self.assertRaises(gate.RunnerError):
                        db.close(root, data, False)
                    self.assertTrue(root.exists())
                    self.assertTrue(db.launch_uncertain)
            self.assertEqual(trace.events.count(("SIGINT", False)), 1)
            self.assertEqual(trace.events.count(("reap", 0)), 1)

    def test_disposition_retry_keeps_original_category(self):
        import pg_stage1_owner as ownership

        for started in (True, False):
            with self.subTest(started=started):
                db, root, data, socket = self.fixture(self.root / str(started))
                trace = ProcessTrace(False, hung=True, report=b"")
                with PopenTrace(trace).adapter(pg_stop=lambda child: setattr(child, "hung", False)), \
                        patch.object(ownership.Postgres, "_ready", return_value=True), \
                        patch.object(ownership.Postgres, "_dispose", autospec=True,
                                     side_effect=ownership.Postgres._dispose) as dispose:
                    if started:
                        db.start(self.root, root, data, socket)
                    (data / "postmaster.pid").write_text("4242")
                    for _attempt in range(2):
                        with self.assertRaisesRegex(ownership.RunnerError, "^postgres_remaining_marker$"):
                            db.close(root, data, False)
                self.assertTrue(root.exists())
                self.assertFalse(db.closed)
                self.assertEqual(dispose.call_count, 1)
                self.assertEqual(trace.events, [("launch", "-D"), ("SIGINT", False), ("observe", 0),
                                                ("reap", 0)] if started else [])


class Stage1ReviewControlsTest(ReviewTest):
    def test_invalid_child_handle_and_recovery(self):
        import pg_stage1_owner as ownership

        for index, pid in enumerate((0, 1, -1, MagicMock(), True, 4242.0, "4242")):
            for outcome in ("settled", "false", "error"):
                root = self.root / f"{index}-{outcome}"
                root.mkdir()
                trace = ProcessTrace(False)
                model = PopenTrace(trace)
                trace.process.pid = pid
                recovered = []

                def recover(directory, journal, inode, deadline):
                    self.assertEqual(directory.parent, root / "build")
                    self.assertEqual(journal, directory / "fixture.0")
                    st = journal.stat()
                    self.assertEqual(inode, (st.st_dev, st.st_ino))
                    self.assertEqual(journal.read_bytes(), ownership.JOURNAL_HEADER)
                    self.assertEqual(deadline - model.clock.now, 5)
                    recovered.append(directory)
                    if outcome == "error":
                        raise RuntimeError("content-canary")
                    return outcome == "settled"

                with model.adapter(), patch.object(ownership, "recover", recover):
                    rc, report, scratch = self.suite(root=root)
                self.assertEqual(len(model.calls), 1)
                self.assertEqual(trace.events, [("launch", "owned.py")])
                self.assertEqual(scratch, recovered)
                self.assertEqual(len(scratch), 1)
                self.assertEqual(rc, 1)
                self.assertIn("FAIL reason=runner_error test=owned.py", report)
                self.assertIn("passed=0 failed=1 timed_out=0", report)
                self.assertNotIn("PASS", report)

    def test_serial_after_nonzero(self):
        import pg_stage1_owner as ownership

        names = ("first.py", "middle.py", "last.py")
        for mode in ("continue", "unresolved", "cancel"):
            root = self.root / mode
            root.mkdir()
            traces = [ProcessTrace(False, status=status) for status in (0, 23, 0)]
            model = PopenTrace(*traces)
            cancel = self.cancellation()
            real_recover = ownership.recover
            output = io.StringIO()
            recovered = []

            def recover(directory, journal, inode, deadline):
                index = len(recovered)
                self.assertTrue(traces[index].reaped)
                self.assertNotIn(f"test={names[index]}", output.getvalue())
                self.assertEqual(journal, directory / f"fixture.{index}")
                self.assertTrue(real_recover(directory, journal, inode, deadline))
                recovered.append(index)
                if index == 1 and mode == "cancel":
                    cancel(signal.SIGTERM, None)
                if index == 1 and mode == "unresolved":
                    journal.with_name("scratch-marker").write_bytes(b"fixture")
                    return False
                return True

            with model.adapter(), patch.object(ownership, "recover", recover):
                rc, report, scratch = self.suite(root=root, tests=names, output=output, cancel=cancel)
            count = 3 if mode == "continue" else 2
            self.assertEqual(recovered, list(range(count)))
            self.assertEqual([(kind, command) for kind, command, _ in model.calls], [
                ("cli", [sys.executable, str(root / "test/postgres" / name),
                         "--pg-bin", str(root / "bin"), "--psql", "fixture-psql"])
                for name in names[:count]
            ])
            lines = [line for line in report.splitlines() if " test=" in line]
            expected = ["PASS test=first.py elapsed_ms=0",
                        "FAIL reason=test_exit test=middle.py elapsed_ms=0 exit_status=23",
                        "PASS test=last.py elapsed_ms=0"]
            self.assertEqual(lines, expected[:count])
            self.assertIn(("reap", 23), traces[1].events)
            self.assertEqual(rc, 143 if mode == "cancel" else 1)
            totals = {"continue": (2, 1), "unresolved": (1, 2), "cancel": (1, 1)}
            passed, failed = totals[mode]
            self.assertIn(f"passed={passed} failed={failed} timed_out=0", report)
            self.assertEqual(bool(scratch), mode == "unresolved")
            if scratch:
                self.assertEqual((scratch[0] / "scratch-marker").read_bytes(), b"fixture")

    def test_long_socket_alias_lifetime(self):
        import pg_stage1_owner as ownership

        for settle in (True, False):
            root = self.root / ("segment-" * 20 + str(settle))
            root.mkdir()
            trace = ProcessTrace(False)
            seen = []

            def check_alias(alias):
                self.assertEqual(alias.resolve(strict=True), private)
                st = os.fstat(descriptor)
                self.assertTrue(os.path.samestat(st, private.stat()))

            def birth(_index, env):
                nonlocal private, descriptor
                alias = Path(env["TMPDIR"])
                private = Path(env[ownership.JOURNAL_ENV]).parent
                descriptor = int(alias.name)
                check_alias(alias)
                representative = alias / "unboundchat-cloud-admission-test-00000000/socket/.s.PGSQL.5432"
                self.assertLessEqual(len(os.fsencode(representative)) + 1, 108)
                self.assertGreater(len(os.fsencode(private / representative.relative_to(alias))) + 1, 108)
                representative.parent.mkdir(parents=True)
                self.assertTrue(representative.parent.resolve().is_relative_to(private))
                seen.append(alias)

            def retiring(_trace):
                check_alias(seen[0])

            real_recover = ownership.recover

            def recover(directory, journal, inode, deadline):
                self.assertTrue(trace.reaped)
                self.assertEqual(directory, private)
                check_alias(seen[0])
                return real_recover(directory, journal, inode, deadline) and settle

            private = descriptor = None
            model = PopenTrace(trace, on_birth=birth, on_exit=retiring)
            with model.adapter(), patch.object(ownership, "recover", recover):
                rc, report, scratch = self.suite(root=root)
            with self.assertRaises(OSError) as closed:
                os.fstat(descriptor)
            self.assertEqual(closed.exception.errno, errno.EBADF)
            self.assertEqual((rc, private.exists(), scratch), (0, False, []) if settle else (1, True, [private]))
            self.assertEqual("PASS test=owned.py" in report, settle)

    def test_empty_selection_without_dispatch(self):
        self.assertTrue(gate.TESTS)
        rc, report, scratch = self.suite(tests=())
        self.assertEqual((rc, scratch), (0, []))
        self.assertRegex(report, r"\APostgreSQL gate: PASS \(passed=0 failed=0 timed_out=0 elapsed_ms=\d+\)\n\Z")

    def test_launch_oserror_is_content_free(self):
        for fault, status, payload, lost, reason in (
            ("prebirth", 0, b"C", False, "test_launch"),
            (None, 125, b"S", False, "test_launch"),
            (None, 23, b"C", False, "test_exit"),
            (None, 0, b"C", True, "runner_error"),
        ):
            root = self.root / (fault or reason)
            root.mkdir()
            trace = ProcessTrace(False, status=status, report=payload, lost=lost)
            model = PopenTrace(trace, fault=fault)
            with model.adapter():
                rc, report, scratch = self.suite(root=root)
            self.assertEqual((rc, len(model.calls), bool(scratch)), (1, 1, lost))
            self.assertIn(f"FAIL reason={reason} test=owned.py", report)
            self.assertIn("passed=0 failed=1 timed_out=0", report)
            self.assertFalse(trace.send_times)
            if trace.reaped:
                self.assertIn(f"exit_status={status}", report)
            self.assertEqual(trace.reaped, not (fault or lost))

    def test_deadline_during_popen(self):
        for interrupt in (False, True):
            root = self.root / str(interrupt)
            root.mkdir()
            trace = ProcessTrace(False, hung=True)
            cancel = self.cancellation()

            def crossing(_index, _env):
                model.clock.now += 3
                if interrupt:
                    cancel(signal.SIGTERM, None)

            model = PopenTrace(trace, on_birth=crossing)
            with model.adapter(), patch.object(gate, "FILE_ALLOWANCE_SECONDS", 26):
                rc, report, scratch = self.suite(root=root, tests=("one.py", "two.py"), cancel=cancel)
            self.assertEqual(len(model.calls), 1)
            self.assertEqual(trace.send_times, [13])
            self.assertLessEqual(model.clock.now, 13.021)
            self.assertEqual(trace.events[1:], [
                ("SIGTERM", False), ("observe", -signal.SIGTERM),
                ("reap", -signal.SIGTERM), ("final", False),
            ])
            self.assertFalse(scratch)
            self.assertIn(f"exit_status={-signal.SIGTERM}", report)
            self.assertNotIn("two.py", report)
            if interrupt:
                self.assertEqual(rc, 143)
                self.assertIn("CANCELLED reason=signal test=one.py", report)
                self.assertIn("CANCELLED (passed=0 failed=0 timed_out=0", report)
            else:
                self.assertEqual(rc, 124)
                self.assertIn("TIMED_OUT reason=suite_deadline test=one.py", report)
                self.assertIn("TIMED_OUT postgres reason=suite_deadline", report)
                self.assertIn("TIMED_OUT (passed=0 failed=0 timed_out=2", report)

    def test_ordinary_recovery_exception(self):
        import pg_stage1_owner as ownership

        trace = ProcessTrace(False)

        def recover(directory, *_args):
            self.assertTrue(trace.reaped)
            (directory / "scratch-marker").write_bytes(b"fixture")
            raise RuntimeError("content-canary")

        with PopenTrace(trace).adapter(), patch.object(ownership, "recover", recover):
            rc, report, scratch = self.suite(tests=("owned.py", "absent.py"))
        self.assertEqual(rc, 1)
        self.assertNotIn("absent", report)
        self.assertNotIn("PASS", report)
        self.assertEqual(report.count("FAIL postgres reason=runner_error"), 1)
        self.assertIn("passed=0 failed=1 timed_out=0", report)
        self.assertEqual((scratch[0] / "scratch-marker").read_bytes(), b"fixture")

    def test_journal_setup_and_final_disposal(self):
        for mode in ("journal", "journal_after_pass", "disposal", "timeout", "cancel"):
            root = self.root / mode
            root.mkdir()
            cancel = self.cancellation()
            trace = ProcessTrace(False, hung=mode in ("timeout", "cancel"))
            model = PopenTrace(trace)
            open_path = Path.open
            faults = []

            def fail(path):
                (path / "scratch-marker").write_bytes(b"fixture")
                faults.append(mode)
                if mode == "cancel":
                    cancel(signal.SIGTERM, None)
                raise OSError(errno.EIO, "content-canary /synthetic/boundary")

            def journal(path, *args, **kwargs):
                if ((mode == "journal" and path.name == "fixture.0") or
                        (mode == "journal_after_pass" and path.name == "fixture.1")):
                    fail(path.parent)
                return open_path(path, *args, **kwargs)

            def dispose(path):
                if mode.startswith("journal"):
                    raise UnexpectedDispatch("removed scratch after journal fault")
                fail(path)

            tests = ("owned.py", "absent.py") if mode == "journal_after_pass" else ("owned.py",)
            with model.adapter(), patch.object(gate, "TEST_SECONDS", 2), \
                    patch.object(Path, "open", journal), patch.object(gate.shutil, "rmtree", dispose):
                rc, report, scratch = self.suite(root=root, tests=tests, cancel=cancel)
            self.assertEqual(faults, [mode])
            self.assertEqual(len(model.calls), 0 if mode == "journal" else 1)
            self.assertEqual(rc, {"timeout": 124, "cancel": 143}.get(mode, 1))
            self.assertEqual(report.count("FAIL postgres reason=runner_error"), 1)
            self.assertIn("CANCELLED" if mode == "cancel" else
                          "TIMED_OUT" if mode == "timeout" else "PostgreSQL gate: FAIL", report)
            passed = int(mode in ("journal_after_pass", "disposal"))
            timed_out = int(mode in ("timeout", "cancel"))
            self.assertEqual(report.count("PASS test=owned.py"), passed)
            self.assertNotIn("absent", report)
            self.assertIn(f"passed={passed} failed=1 timed_out={timed_out}", report)
            self.assertEqual((scratch[0] / "scratch-marker").read_bytes(), b"fixture")

    def test_removed_record_requires_durability(self):
        import pg_stage1_owner as ownership

        for recoverable in (True, False):
            root = self.root / str(recoverable)
            root.mkdir()
            trace = ProcessTrace(False)
            real_sync = os.fsync
            syncs = []
            journal = None

            def sync(fd):
                if journal is not None and os.path.samestat(os.fstat(fd), journal.stat()):
                    content = journal.read_bytes()
                    if b'"removed", 0]\n' in content:
                        syncs.append("terminal")
                        if len(syncs) == 1 or not recoverable:
                            raise OSError(errno.EIO, "content-canary")
                real_sync(fd)

            def birth(_index, env):
                nonlocal journal
                journal = Path(env[ownership.JOURNAL_ENV])
                with patch.dict(os.environ, env):
                    record = ownership.FixtureRecord()
                fixture = journal.parent / "synthetic-fixture"
                fixture.mkdir()
                record.bind(fixture, fixture / "data")
                fixture.rmdir()
                with self.assertRaises(OSError):
                    record.finish(0)
                self.assertIn(b'"removed", 0]\n', journal.read_bytes())

            with PopenTrace(trace, on_birth=birth).adapter(), patch.object(os, "fsync", sync):
                rc, report, scratch = self.suite(root=root)
            self.assertEqual(syncs, ["terminal", "terminal"])
            self.assertEqual((rc, bool(scratch)), (0, False) if recoverable else (1, True))
            self.assertEqual("PASS test=owned.py" in report, recoverable)
            if not recoverable:
                self.assertIn("FAIL reason=owned_cluster_cleanup", report)
                self.assertIn(b'"removed", 0]\n', journal.read_bytes())


class SupabaseTasksTest(unittest.TestCase):
    def test_union_matches_legacy_deno_tasks_and_native_suite(self):
        entries = tasks.inventory()
        functions = tasks.ROOT / 'supabase/functions'
        legacy = json.loads((functions / 'deno.json').read_text())['tasks']
        self.assertEqual(legacy['check'], 'deno check **/*.ts')
        self.assertEqual(legacy['test'],
                         'deno test --allow-read --allow-env --allow-sys=osRelease **/*_test.ts')
        deno = [f for t in entries if t['id'].startswith('deno:') for f in t['files']]
        self.assertEqual(sorted(deno), sorted(
            p.relative_to(functions).as_posix() for p in functions.glob('**/*_test.ts')))
        self.assertEqual(len(deno), len(set(deno)))
        self.assertEqual([t['id'].removeprefix('postgres:') for t in entries
                          if t['id'].startswith('postgres:')], list(tasks.TESTS))
        for task in entries:
            self.assertEqual(task['command'], ['python3', tasks.ADAPTER, '--task', task['id']])

    def test_missing_duplicate_unknown_and_changed_selectors_fail_closed(self):
        expected = tasks.inventory()
        altered = copy.deepcopy(expected)
        altered[1]['files'] = []
        for bad in [expected[:-1], expected + [expected[0]],
                    expected + [{'id': 'unknown'}], altered]:
            with self.assertRaises(ValueError):
                tasks.validate_inventory(bad, expected)
        tasks.validate_inventory(expected, expected)

    def test_exact_commands_keep_permissions_and_require_native_tools(self):
        entries = tasks.inventory()
        for task in [entries[0], entries[1], entries[-1]]:
            with patch.object(tasks.subprocess, 'call', return_value=17) as call:
                self.assertEqual(tasks.execute(task), 17)
            command = call.call_args.args[0]
            if task['id'].startswith('postgres:'):
                self.assertEqual(command[-3:], ['--require-pg16', '--test', tasks.TESTS[-1]])
            else:
                self.assertIn('--cached-only', command)
                self.assertEqual(command[-len(task['files']):], task['files'])
                self.assertEqual(call.call_args.kwargs['env']['DENO_DIR'],
                                 str(tasks.ROOT / 'build/supabase-deno-cache'))
                if task['id'].startswith('deno:'):
                    self.assertEqual(command[3:6], ['--allow-read', '--allow-env', '--allow-sys=osRelease'])

    def test_unknown_selector_is_red_without_launch(self):
        with patch.object(tasks, 'execute') as launch:
            self.assertEqual(tasks.main(['--task', '../unowned.py']), 1)
        launch.assert_not_called()


class PositiveCloseContractTest(unittest.TestCase):
    @staticmethod
    def _admitted():
        import re

        env = os.environ
        if (env.get("PG_CLOSE_OWNER") != "1" or sys.platform != "linux"
                or env.get("PG_CLOSE_BOX_SHA") != "211a39553ae3e0a3811e0fbbb0f758ff26cb53d230fa48acafb05a6bf0e12700"
                or any(env.get(key) for key in ("GITHUB_ACTIONS", "GITHUB_STEP_SUMMARY"))):
            return False
        try:
            if os.getuid() != 1000:
                return False
            for kind in ("pid", "net"):
                syntax = rf"{kind}:\[[1-9][0-9]*\]"
                outer = env.get(f"PG_CLOSE_OUTER_{kind.upper()}_NS", "")
                current = os.readlink(f"/proc/self/ns/{kind}")
                if not re.fullmatch(syntax, outer) or not re.fullmatch(syntax, current) or current == outer:
                    return False
            for path in ("/run/user/1000/bus", "/run/user/1000/systemd/private", "/run/dbus/system_bus_socket"):
                try:
                    os.lstat(path)
                except FileNotFoundError:
                    continue
                return False
        except OSError:
            return False
        return True

    @classmethod
    def setUpClass(cls):
        if not cls._admitted():
            raise unittest.SkipTest("requires admitted VM pidbox4")

        killpg_patch = patch.object(os, "killpg", side_effect=AssertionError("killpg forbidden"))
        killpg_guard = killpg_patch.start()
        cls.addClassCleanup(killpg_patch.stop)
        kill_patch = patch.object(os, "kill", side_effect=AssertionError("kill forbidden"))
        kill_guard = kill_patch.start()
        cls.addClassCleanup(kill_patch.stop)

        def verify_signal_counts():
            counts = (killpg_guard.call_count, kill_guard.call_count)
            if counts != (0, 0):
                raise AssertionError(f"killpg and kill call counts: {counts}")
            if os.killpg is not killpg_guard or os.kill is not kill_guard:
                raise AssertionError("signal guards replaced during class lifetime")

        cls.addClassCleanup(verify_signal_counts)
        cls._signal_guards = (killpg_guard, kill_guard)
        cls.addClassCleanup(delattr, cls, "_signal_guards")

        selector = os.environ.get("PG_CLOSE_ADAPTER")
        if selector not in (None, "BASE"):
            raise ValueError("invalid PG_CLOSE_ADAPTER")
        from functools import partial
        import pg_close_model_fixture as fixture

        cls._base = selector == "BASE"
        if cls._base and hashlib.sha256(Path(gate.__file__).read_bytes()).hexdigest() != (
                "5c5174bb08f0a2beaa4b06ce7b1098f2773ed80184ad9ce97eafcb9cd580e54d"):
            raise ValueError("PG_CLOSE_ADAPTER=BASE requires the frozen da68d5fe runner")
        cls._fixture = fixture
        cls._adapter = staticmethod(partial(fixture.run_base, gate=gate) if cls._base else fixture.run_model)
        for attribute in ("_base", "_fixture", "_adapter"):
            cls.addClassCleanup(delattr, cls, attribute)

    def _observe(self, trace, owner, cli, *, status=0, cleanup_ok=True):
        scenario = self._fixture.Scenario(trace, status, cleanup_ok)
        result = self._adapter(self, scenario)
        if self._base:
            self.assertTrue(result.scratch.name.startswith("pg."))
            self.assertEqual((result.owner, result.cli, result.journal), (None, None, None))
            reason = "test_exit" if status else None
            counts = (int(not status), int(bool(status)) + int(not cleanup_ok), 0)
            retained = not cleanup_ok
        else:
            self.assertEqual(result.scratch.name, "scratch")
            self.assertEqual((result.owner, result.cli), (owner, cli))
            self.assertIsInstance(result.journal, tuple)
            reason = None if owner == "committed" else owner
            counts = (1, 0, 0) if reason is None else (0, 1, 0)
            retained = reason is not None

        self.assertEqual((result.reason, result.counts, result.rc), (reason, counts, int(bool(counts[1]))))
        summary_status = "FAIL" if counts[1] else "PASS"
        self.assertTrue(result.summary.startswith(f"PostgreSQL gate: {summary_status} ("))
        lines = [result.file_line, result.summary]
        if self._base and not cleanup_ok:
            lines.insert(1, "FAIL postgres reason=owned_cluster_cleanup")
        self.assertEqual(result.output.splitlines(), lines)
        self.assertEqual(result.scratch_exists, retained)
        self.assertEqual(result.marker, self._fixture.MARKER if retained else None)
        self.assertNotIn("BAD-canary", result.output)
        self.assertNotIn("BAD-canary", repr(result.journal))
        return result

    def test_base_cleanup_failure_retains_marker(self):
        self._observe(self._fixture.full_exchange, "committed", "ack_read", cleanup_ok=False)

    def test_connection_local_isolation(self):
        from functools import partial

        for other_ledger, owner, cli in (("retired", "unretired", "ordinary_ack_read"), ("pending", "committed", "ack_read")):
            with self.subTest(other_ledger=other_ledger):
                self._observe(partial(self._fixture.isolation, other_ledger=other_ledger), owner, cli)

    def test_early_zero_waits_for_terminal_read_and_trusted_eof(self):
        from functools import partial

        self._observe(partial(self._fixture.full_exchange, fragmented=True), "committed", "ack_read")

    def test_framing_and_state_refusals(self):
        from functools import partial

        cases = (
            ("incomplete_frame", "incomplete_frame", "interrupted"),
            ("invalid_frame", "invalid_frame", None),
            ("foreign_id", "missing_commit", "invalid_ack"),
            ("premature_commit", "premature_commit", None),
            ("duplicate_commit", "duplicate_commit", "ordinary_ack_read"),
            ("coalesced_tail", "trailing_bytes", "ordinary_ack_read"),
            ("late_tail", "trailing_bytes", "ordinary_ack_read"),
        )
        for fault, owner, cli in cases:
            with self.subTest(fault=fault):
                self._observe(partial(self._fixture.framing_fault, fault=fault), owner, cli)

    def test_nonzero_after_complete_exchange(self):
        self._observe(self._fixture.full_exchange, "test_exit", "ack_read", status=23)

    def test_pending_and_unretired_refusals(self):
        from functools import partial

        for ledger, reason in (("pending", "pending"), ("admitted", "unretired")):
            with self.subTest(ledger=ledger):
                self._observe(partial(self._fixture.ledger_fault, ledger=ledger), reason, "ordinary_ack_read")

    def test_return_and_system_exit_share_one_commit(self):
        from functools import partial

        for body in (self._fixture.normal_return, self._fixture.system_exit):
            with self.subTest(body=body.__name__):
                result = self._observe(partial(self._fixture.full_exchange, body=body), "committed", "ack_read")
                if result.journal is not None:
                    self.assertEqual(result.journal.count("commit_written"), 1)

    def test_signal_guards_cover_adapter_lifetime(self):
        for active, guard in zip((os.killpg, os.kill), self._signal_guards):
            self.assertIs(active, guard)
            self.assertIsInstance(guard.side_effect, AssertionError)
        self._observe(self._fixture.full_exchange, "committed", "ack_read")
        self.assertEqual(tuple(guard.call_count for guard in self._signal_guards), (0, 0))

    def test_terminal_ack_lost_after_write_with_nonzero(self):
        from functools import partial

        self._observe(partial(self._fixture.ack_fault, lose_after_write=True), "test_exit", "missing_ack", status=23)

    def test_terminal_ack_lost_after_write_with_zero(self):
        from functools import partial

        self._observe(partial(self._fixture.ack_fault, lose_after_write=True), "missing_ack", "missing_ack")

    def test_terminal_ack_write_failure(self):
        from functools import partial

        self._observe(partial(self._fixture.ack_fault, lose_after_write=False), "ack_write", "missing_ack")

    def test_zero_exit_requires_positive_close_commit(self):
        result = self._observe(self._fixture.interrupted, "missing_commit", "interrupted")
        if self._base:
            print(result.file_line, result.summary, sep="\n", flush=True)
        if result.file_line.startswith("PASS "):
            self.fail("P3: zero exit without terminal commit reported PASS")


if __name__ == "__main__":
    unittest.main()
