# SPDX-License-Identifier: MIT
"""Offline contract for Linux dispatch receipts with doubled host measurements."""
import base64
import builtins
import contextlib
import importlib
import io
import os
from pathlib import Path
import re
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch

import native_ownership_receipt as receipt
import run_postgres_tests as pg
import test_run_postgres_tests as pg_contract


IDENTITY = ("side", "314159", "2", "test runner")
CANARY = "SENTINEL\n`</summary>/home/private/token"
PREFIX = b"prior summary\xff without a newline"
PG_PASS = ("PASS test=builtin_agent_counters_test.py elapsed_ms=1\n"
           "PostgreSQL gate: PASS (passed=1 failed=0 timed_out=0 elapsed_ms=2)\n")
HOSTED_PASS = "CROSS_STACK HOSTED PASS: cases=1; wall=0.1s; report=/fixture/result.json\n"
EXIT_BOUND = 1.0  # 100 ms sample window + 900 ms startup, scheduling, IPC and teardown.
EXIT_CODE = 23
LAUNCHES_PER_POINT = 20
LINUX_LP64_READ = {"x86_64": 0, "aarch64": 63}
SAMPLING_FRAME = b"sampling_frame\t"
dispatch_sample = None


def decode(data):
    prefix = b"\n\n`native-ownership-receipt-v1 "
    payload = data[len(prefix):-2]
    if (not data.startswith(prefix) or not data.endswith(b"`\n") or not payload
            or any(byte in payload for byte in (b"`", b"\n", b"\r"))):
        raise AssertionError("expected exactly one complete record")
    parts = payload.decode("ascii").split(" ")
    fields = dict(part.split("=", 1) for part in parts)
    if len(parts) != len(fields):
        raise AssertionError("duplicate field")
    return fields


class Clock:
    now = 0.0

    def monotonic(self):
        return self.now


class Sample:
    """Manual clock and scheduling for the publisher and its observation worker."""

    def __init__(self, observe=None, deliver=True):
        self.clock = Clock()
        self.observe = Mock(side_effect=observe) if observe else Mock(return_value={"euid": "42"})
        self.deliver = deliver
        self.pending = []
        self.signal = Mock()
        self.signal.wait.side_effect = self.wait
        self.start = Mock(side_effect=self.schedule)

    def schedule(self, target, arguments):
        self.pending.append((target, arguments))

    def wait(self, timeout):
        if self.deliver:
            self.finish()
        else:
            self.clock.now += timeout

    def finish(self):
        target, arguments = self.pending.pop(0)
        target(*arguments)

    @contextlib.contextmanager
    def installed(self):
        with patch.object(receipt, "time", self.clock), \
                patch.object(receipt, "Event", return_value=self.signal), \
                patch.object(receipt, "start_new_thread", self.start), \
                patch.object(receipt, "_observe", self.observe):
            yield


class ObservationTest(unittest.TestCase):
    def setUp(self):
        self.clock = Clock()
        self.files = {
            "/proc/self/cgroup": b"0::/delegated/work\n",
            "/proc/self/mountinfo": (
                b"42 20 0:27 /delegated /home/private/cg\\040mount rw - cgroup2 cgroup rw\n"
            ),
        }
        self.mount = b"/home/private/cg mount"
        self.member = self.mount + b"/work"
        self.modes = {
            self.mount: stat.S_IFDIR,
            self.member: stat.S_IFDIR,
            **{self.member + b"/" + name.encode(): stat.S_IFREG for name in receipt._CONTROLS},
            "/run/user/42/bus": stat.S_IFSOCK,
            "/run/user/42/systemd/private": stat.S_IFSOCK,
            "/run/systemd/system": stat.S_IFDIR,
        }

        def lstat(path):
            if path not in self.modes:
                raise FileNotFoundError(CANARY)
            return SimpleNamespace(st_mode=self.modes[path])

        def access(path, mode, *, effective_ids):
            self.assertTrue(effective_ids)
            return (path, mode) != (self.member + b"/cgroup.kill", os.W_OK)

        def readlink(path):
            name = path.removeprefix("/proc/self/ns/")
            return dict(pid="pid:[11]", user="user:[12]", mnt="mnt:[13]",
                        cgroup="cgroup:[14]")[name]

        def open_input(path, mode):
            self.assertEqual(mode, "rb")
            value = self.files[path]
            if isinstance(value, Exception):
                raise value
            return io.BytesIO(value)

        self.open_input = Mock(side_effect=open_input)
        self.fs = SimpleNamespace(
            geteuid=Mock(return_value=42),
            readlink=Mock(side_effect=readlink),
            uname=Mock(return_value=SimpleNamespace(release="6.12.1-ci", machine="x86_64")),
            stat=Mock(return_value=SimpleNamespace(st_dev=31, st_ino=97)),
            lstat=Mock(side_effect=lstat),
            statvfs=Mock(return_value=SimpleNamespace(f_flag=os.ST_RDONLY)),
            access=Mock(side_effect=access),
            open=Mock(side_effect=AssertionError("unexpected open")),
            write=Mock(side_effect=AssertionError("unexpected write")),
            path=os.path, X_OK=os.X_OK, R_OK=os.R_OK, W_OK=os.W_OK, ST_RDONLY=os.ST_RDONLY,
        )
        self.fs.supports_effective_ids = {self.fs.access}
        for name, replacement in (("os", self.fs), ("time", self.clock), ("open", self.open_input)):
            patcher = patch.object(receipt, name, replacement, create=True)
            patcher.start()
            self.addCleanup(patcher.stop)

    def test_observes_only_existing_paths_with_effective_id_checks(self):
        del self.modes[self.member + b"/cgroup.controllers"]
        fields = receipt._observe(1)
        self.assertEqual(self.open_input.call_args_list,
                         [call("/proc/self/cgroup", "rb"), call("/proc/self/mountinfo", "rb")])
        self.fs.open.assert_not_called()
        self.fs.write.assert_not_called()
        self.fs.stat.assert_called_once_with("/proc/self/exe")
        self.assertEqual(self.fs.readlink.call_args_list,
                         [call("/proc/self/ns/" + name) for name in receipt._NAMESPACES])
        calls = [call(self.mount, os.X_OK, effective_ids=True),
                 call(self.member, os.X_OK, effective_ids=True)]
        calls += [call(self.member + b"/" + name.encode(), mode, effective_ids=True)
                  for name in receipt._CONTROLS if name != "cgroup.controllers"
                  for mode in (os.R_OK, os.W_OK)]
        self.assertEqual(self.fs.access.call_args_list, calls)
        self.assertEqual(
            {name: fields[name] for name in ("euid", "ns_pid", "ns_user", "ns_mnt",
                                             "ns_cgroup", "kernel_release", "kernel_machine",
                                             "python_exe", "cgroup_v2_membership",
                                             "cgroup_v2_mount", "cgroup_mount_mode")},
            dict(euid="42", ns_pid="11", ns_user="12", ns_mnt="13", ns_cgroup="14",
                 kernel_release="6.12.1-ci", kernel_machine="x86_64", python_exe="31.97",
                 cgroup_v2_membership="observed", cgroup_v2_mount="mapped",
                 cgroup_mount_mode="read_only"))
        self.assertEqual(fields["python_no_bytecode"], str(int(sys.dont_write_bytecode)))
        self.assertEqual(fields["python_isolated"], str(sys.flags.isolated))
        self.assertEqual(fields["python_no_site"], str(sys.flags.no_site))
        self.assertEqual(fields["cgroup.kill_write"], "denied")
        self.assertEqual(fields["cgroup.kill_read"], "allowed")
        self.assertEqual(fields["cgroup.controllers_read"], "unavailable")
        self.assertEqual(fields["cgroup.controllers_write"], "unavailable")
        self.assertNotIn(b"/home/private", receipt._encode("pg-suite", IDENTITY, fields, "none"))

    def test_effective_id_unsupported_never_falls_back(self):
        self.fs.supports_effective_ids.clear()
        fields = receipt._observe(1)
        self.fs.access.assert_not_called()
        self.assertEqual(fields["member_traverse"], "unmeasured")
        self.assertEqual(fields["cgroup.procs_write"], "unmeasured")
        self.fs.supports_effective_ids.add(self.fs.access)
        self.fs.access.side_effect = NotImplementedError(CANARY)
        fields = receipt._observe(1)
        self.assertEqual(fields["cgroup.procs_write"], "unmeasured")
        self.assertTrue(all(result.kwargs == {"effective_ids": True}
                            for result in self.fs.access.call_args_list))

    def test_inaccessible_truncated_and_ambiguous_inputs_stay_categorical(self):
        for content, expected in (
            (PermissionError(CANARY), "denied"),
            (FileNotFoundError(CANARY), "unavailable"),
            (b"x" * (receipt._PROC_LIMIT + 1) + b"\n", "incomplete"),
            (b"0::/delegated/work", "incomplete"),
            (b"0::/../untrusted\n", "incomplete"),
            (b"1:cpu:/delegated\n", "unavailable"),
        ):
            with self.subTest(expected=expected):
                self.files["/proc/self/cgroup"] = content
                fields = receipt._observe(1)
                self.assertEqual(fields["cgroup_v2_membership"], expected)
                self.assertNotIn("cgroup_v2_mount", fields)
        self.files["/proc/self/cgroup"] = b"0::/delegated/work\n"
        self.files["/proc/self/mountinfo"] += b"43 20 0:27 / /other rw - cgroup2 cgroup rw\n"
        fields = receipt._observe(1)
        self.assertEqual(fields["cgroup_v2_mount"], "incomplete")
        self.fs.access.assert_not_called()

    def test_shadowed_or_invalid_mounts_cannot_supply_control_observations(self):
        mountinfo = self.files["/proc/self/mountinfo"]
        root = b"20 20 0:1 / / rw - ext4 disk rw\n"
        prefix = mountinfo + root
        self.files["/proc/self/mountinfo"] = prefix + (
            b"43 20 0:28 / /home/private/cg\\040mount/work-other rw - tmpfs tmpfs rw\n"
        )
        self.assertEqual(receipt._observe(1)["cgroup_v2_mount"], "mapped")

        for other in (
            b"43 42 0:28 / /home/private/cg\\040mount/work rw - tmpfs tmpfs rw\n",
            b"43 42 0:28 / /home/private/cg\\040mount/work/cgroup.procs rw - ext4 disk rw\n",
            b"43 20 0:28 / /home/private/cg\\040mount rw - tmpfs tmpfs rw\n",
            b"43 20 0:28 / /home/private rw - tmpfs tmpfs rw\n",
            b"43 20 0:27 /delegated /home/private/cg\\040mount rw - cgroup2 cgroup rw\n",
            b"43 20 0:27 / /not/../valid rw - cgroup2 cgroup rw\n",
            b"43 20 invalid mountinfo\n",
        ):
            with self.subTest(other=other):
                for operation in (self.fs.access, self.fs.lstat, self.fs.statvfs):
                    operation.reset_mock()
                self.files["/proc/self/mountinfo"] = prefix + other
                fields = receipt._observe(1)
                self.assertEqual(fields["cgroup_v2_mount"], "incomplete")
                self.fs.access.assert_not_called()
                self.fs.statvfs.assert_not_called()
                self.assertEqual(self.fs.lstat.call_args_list,
                                 [call("/run/user/42/bus"), call("/run/user/42/systemd/private"),
                                  call("/run/systemd/system")])
                row = decode(receipt._encode("pg-suite", IDENTITY, fields, "none"))
                self.assertEqual((row["sample"], row["cgroup.procs_write"]),
                                 ("incomplete", "unmeasured"))

    def test_cgroup_mount_chain_requires_component_containment(self):
        self.files["/proc/self/cgroup"] = b"0::/work\n"
        for mount, expected in ((b"/cg", "incomplete"), (b"/elsewhere/cg", "mapped")):
            with self.subTest(mount=mount):
                self.files["/proc/self/mountinfo"] = (
                    b"20 20 0:1 / / rw - ext4 disk rw\n"
                    b"43 20 0:28 / /elsewhere rw - tmpfs tmpfs rw\n"
                    b"42 43 0:27 / " + mount + b" rw - cgroup2 cgroup rw\n"
                )
                self.mount = mount
                self.member = mount + b"/work"
                controls = [self.member + b"/" + name.encode("ascii")
                            for name in receipt._CONTROLS]
                self.modes = {mount: stat.S_IFDIR, self.member: stat.S_IFDIR,
                              **dict.fromkeys(controls, stat.S_IFREG)}
                for operation in (self.fs.statvfs, self.fs.lstat, self.fs.access):
                    operation.reset_mock()

                fields = {}
                receipt._cgroup(receipt._capture, fields)
                self.assertEqual(fields["cgroup_v2_membership"], "observed")
                self.assertEqual(fields["cgroup_v2_mount"], expected)
                if expected == "incomplete":
                    self.fs.statvfs.assert_not_called()
                    self.fs.lstat.assert_not_called()
                    self.fs.access.assert_not_called()
                else:
                    self.fs.statvfs.assert_called_once_with(mount)
                    self.assertEqual(self.fs.lstat.call_args_list,
                                     [call(path) for path in (mount, self.member, *controls)])
                    self.assertEqual(self.fs.access.call_args_list, [
                        call(mount, os.X_OK, effective_ids=True),
                        call(self.member, os.X_OK, effective_ids=True),
                        *[call(path, mode, effective_ids=True) for path in controls
                          for mode in (os.R_OK, os.W_OK)],
                    ])

    def test_bus_stays_unopened_local_markers_do_not_claim_manager_or_transport(self):
        with patch.object(socket, "socket") as connect, \
                patch.object(subprocess, "Popen") as launch, \
                patch.object(os, "kill") as kill, patch.object(os, "killpg", create=True) as killpg:
            fields = receipt._observe(1)
        for forbidden in (connect, launch, kill, killpg):
            forbidden.assert_not_called()
        self.assertEqual(self.fs.lstat.call_args_list[-3:],
                         [call("/run/user/42/bus"), call("/run/user/42/systemd/private"),
                          call("/run/systemd/system")])
        row = decode(receipt._encode("pg-suite", IDENTITY, fields, "none"))
        self.assertEqual([row[name] for name in ("user_bus_socket", "user_manager_socket",
                                                  "system_manager_directory")], ["observed"] * 3)
        self.assertEqual({name: row[name] for name in receipt._UNMEASURED},
                         dict.fromkeys(receipt._UNMEASURED, "unmeasured"))
        self.assertEqual({name: row[name] for name in receipt._UNEXERCISED},
                         dict.fromkeys(receipt._UNEXERCISED, "unexercised"))


class PublicationTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.summary = Path(temp.name) / "summary"
        self.summary.write_bytes(PREFIX)

    def read_record(self):
        data = self.summary.read_bytes()
        self.assertEqual(data[:len(PREFIX)], PREFIX)
        return decode(data[len(PREFIX):])

    def test_single_bounded_silent_append_preserves_existing_summary_bytes(self):
        sample = Sample()
        stdout, stderr = io.StringIO(), io.StringIO()
        with sample.installed(), contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr), \
                patch.object(os, "write", wraps=os.write) as write:
            receipt.publish("pg-suite", self.summary, IDENTITY, 0)
        self.assertEqual((stdout.getvalue(), stderr.getvalue()), ("", ""))
        write.assert_called_once()
        self.assertEqual(receipt.BYTE_CAP, 2048)
        self.assertLessEqual(len(write.call_args.args[1]), 2048)
        row = self.read_record()
        self.assertEqual((row["site"], row["sample"], row["euid"]), ("pg-suite", "observed", "42"))
        self.assertEqual(tuple(row[key] for key in receipt._METADATA),
                         ("side", "314159", "2", "test%20runner"))

    def test_missing_final_lf_cannot_be_supplied_by_a_later_writer(self):
        writer_line = b"Independent writer\n"
        real_write = os.write
        for short in (False, True):
            with self.subTest(short=short):
                self.summary.write_bytes(PREFIX)

                def write_frame(descriptor, frame):
                    return real_write(descriptor, frame[:-1] if short else frame)

                failures = []
                real_append = receipt._append

                def append_frame(summary, frame):
                    try:
                        real_append(summary, frame)
                    except OSError as error:
                        failures.append(str(error))
                        raise

                with Sample().installed(), patch.object(os, "write", side_effect=write_frame) as write, \
                        patch.object(receipt, "_append", side_effect=append_frame) as append:
                    receipt.publish("pg-suite", self.summary, IDENTITY, 0)
                append.assert_called_once()
                write.assert_called_once()
                self.assertEqual(failures, ["short summary append"] if short else [])
                frame = write.call_args.args[1]
                self.assertEqual(frame[-2:], b"`\n")
                persisted = frame[:-1] if short else frame
                self.assertEqual(self.summary.read_bytes(), PREFIX + persisted)
                with self.summary.open("ab") as stream:
                    stream.write(writer_line)
                raw = self.summary.read_bytes()
                self.assertEqual(raw, PREFIX + persisted + writer_line)
                line, lf, _ = raw[len(PREFIX) + 2:].partition(b"\n")
                raw_frame = b"\n\n" + line + lf
                if short:
                    self.assertEqual(raw[len(PREFIX) + len(frame) - 2:][:2], b"`I")
                    with self.assertRaisesRegex(AssertionError, "exactly one complete record"):
                        decode(raw_frame)  # Unresolved, so there are no fields to use as evidence.
                else:
                    self.assertEqual(raw_frame, frame)
                    self.assertEqual(decode(raw_frame)["sample"], "observed")

    def test_metadata_requires_exact_identity_length(self):
        for identity in (IDENTITY[:-1], (*IDENTITY, "extra")):
            with self.subTest(length=len(identity)), self.assertRaisesRegex(ValueError, "identity"):
                receipt._encode("pg-suite", identity, {}, "none")

    def test_deadline_publishes_incomplete_even_with_late_observation(self):
        sample = Sample(deliver=False)
        with sample.installed(), patch.object(receipt, "_append", wraps=receipt._append) as append:
            receipt.publish("hosted-dispatch", self.summary, IDENTITY, 0)
            self.assertEqual(receipt.WALL_SECONDS, 0.100)
            sample.signal.wait.assert_called_once_with(0.100)
            sample.observe.assert_not_called()
            row = self.read_record()
            self.assertEqual((row["sample"], row["reason"], row["euid"]),
                             ("incomplete", "deadline", "unmeasured"))
            snapshot = self.summary.read_bytes()
            sample.finish()
            sample.observe.assert_called_once_with(0.100)
            append.assert_called_once()
            self.assertEqual(self.summary.read_bytes(), snapshot)

    def test_completion_reported_after_deadline_is_still_incomplete(self):
        sample = Sample()

        def finish_late(deadline):
            sample.clock.now = deadline + 0.001
            return {"euid": "42"}

        sample.observe.side_effect = finish_late
        with sample.installed():
            receipt.publish("pg-suite", self.summary, IDENTITY, 0)
        row = self.read_record()
        self.assertEqual((row["sample"], row["reason"], row["euid"]),
                         ("incomplete", "deadline", "unmeasured"))

    def test_expired_bootstrap_does_not_start_observation(self):
        sample = Sample()
        sample.clock.now = 0.100
        with sample.installed():
            receipt.publish("pg-suite", self.summary, IDENTITY, 0)
        sample.start.assert_not_called()
        self.assertEqual(self.read_record()["reason"], "deadline")

    def test_observation_setup_and_encoding_failures_are_categorical(self):
        sample = Sample(observe=Mock(side_effect=OSError(CANARY)))
        original_encode = receipt._encode
        for failure in ("observation", "setup", "encoding"):
            with self.subTest(failure=failure), sample.installed():
                self.summary.write_bytes(PREFIX)
                stdout, stderr = io.StringIO(), io.StringIO()
                with contextlib.ExitStack() as stack:
                    stack.enter_context(contextlib.redirect_stdout(stdout))
                    stack.enter_context(contextlib.redirect_stderr(stderr))
                    if failure == "setup":
                        stack.enter_context(patch.object(receipt, "start_new_thread",
                                                         side_effect=RuntimeError(CANARY)))
                    elif failure == "encoding":
                        def fail_initial_encoding(site, identity, fields, reason):
                            if reason != "encoding":
                                raise ValueError(CANARY)
                            return original_encode(site, identity, fields, reason)

                        stack.enter_context(patch.object(receipt, "_encode",
                                                         side_effect=fail_initial_encoding))
                    receipt.publish("pg-suite", self.summary, IDENTITY, 0)
                row = self.read_record()
                self.assertEqual((row["sample"], row["reason"]), ("incomplete", failure))
                self.assertNotIn(b"SENTINEL", self.summary.read_bytes())
                self.assertEqual((stdout.getvalue(), stderr.getvalue()), ("", ""))

    def test_missing_denied_nonregular_and_failed_write_yield_no_receipt(self):
        sample = Sample()
        missing = self.summary.with_name("missing")
        for path in (missing, self.summary.parent):
            with sample.installed(), patch.object(os, "open", wraps=os.open) as open_sink:
                receipt.publish("pg-suite", path, IDENTITY, 0)
            open_sink.assert_not_called()
        self.assertFalse(missing.exists())
        flags = os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
        with sample.installed(), patch.object(os, "open", side_effect=PermissionError(CANARY)) as deny:
            receipt.publish("pg-suite", self.summary, IDENTITY, 0)
        deny.assert_called_once_with(self.summary, flags)
        with sample.installed(), patch.object(os, "write", side_effect=OSError(CANARY)) as write:
            receipt.publish("pg-suite", self.summary, IDENTITY, 0)
        write.assert_called_once()
        self.assertEqual(self.summary.read_bytes(), PREFIX)

    def test_field_allowlist_rejects_paths_markup_raw_errors_and_oversize_values(self):
        fields = dict(euid="x" * 10000, ns_pid=CANARY, python_exe="/home/private/python",
                      kernel_release="6.12<markup>", environment=CANARY, argv=CANARY,
                      DBUS_SESSION_BUS_ADDRESS=CANARY, exception=CANARY, raw_output=CANARY)
        data = receipt._encode("hosted-dispatch",
                               (CANARY, "9" * 10000, "abc", "rúnner\tname"), fields, "none")
        row = decode(data)
        self.assertEqual(set(row), {"site", "sample", "reason", *receipt._METADATA,
                                    *receipt._FIELDS, *receipt._UNMEASURED, *receipt._UNEXERCISED})
        self.assertEqual((row["sample"], row["reason"]), ("incomplete", "partial"))
        for name in (*receipt._METADATA, "euid", "ns_pid", "python_exe", "kernel_release"):
            self.assertEqual(row[name], "incomplete")
        for marker in (b"SENTINEL", b"/home/", b"markup", b"DBUS", b"argv", b"999999"):
            self.assertNotIn(marker, data)
        widest = receipt._encode("pg-suite", ("j" * 64, "9" * 20, "9" * 20, "a" + " " * 63),
                                  {}, "none")
        self.assertLessEqual(len(widest), 2048)
        credential = "ghp_" + "s" * 36
        data = receipt._encode("pg-suite", (credential, "9", "1", "test " + credential),
                               {"kernel_release": "6.12." + credential}, "none")
        row = decode(data)
        for name in ("GITHUB_JOB", "RUNNER_NAME", "kernel_release"):
            self.assertEqual(row[name], "incomplete")
        self.assertNotIn(credential.encode("ascii"), data)


class DispatchTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cross_stack = Path(__file__).resolve().parents[2] / "test/cross_stack"
        with patch.object(sys, "path", [str(cross_stack), *sys.path]), \
                patch.dict(os.environ, {"UNBOUND_TEST_HERMES_PYTHON": "/fixture/python"}, clear=True):
            cls.runner = importlib.import_module("run")
            cls.hosted = importlib.import_module("hosted")

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.summary = Path(temp.name) / "summary"
        self.summary.write_bytes(PREFIX)
        self.env = {"GITHUB_ACTIONS": "true", "GITHUB_STEP_SUMMARY": str(self.summary),
                    **dict(zip(receipt._METADATA, IDENTITY)), "GITHUB_TOKEN": CANARY}

    @contextlib.contextmanager
    def dispatch(self, site, args, *, env=None, platform="linux", pg_tools=True):
        entry = pg if site == "pg-suite" else self.runner
        stdout, stderr = io.StringIO(), io.StringIO()
        clock = Clock()
        with contextlib.ExitStack() as stack:
            def use(manager):
                return stack.enter_context(manager)

            use(patch.dict(os.environ, self.env if env is None else env, clear=True))
            use(patch.object(sys, "platform", platform))
            use(patch.object(entry, "time", clock))
            use(contextlib.redirect_stdout(stdout))
            use(contextlib.redirect_stderr(stderr))
            start = use(patch("_thread.start_new_thread"))
            source = use(patch.object(entry, "open", create=True))
            source.side_effect = AssertionError("unexpected source load")
            load_helper = Mock(side_effect=AssertionError("unexpected helper import"))
            real_import = builtins.__import__

            def import_module(name, *arguments, **keywords):
                if name == "native_ownership_receipt":
                    return load_helper()
                return real_import(name, *arguments, **keywords)

            use(patch.object(builtins, "__import__", import_module))
            observe = use(patch.object(receipt, "_observe", side_effect=AssertionError("real observer")))
            if site == "pg-suite":
                tools = (Path("/fixture"), "psql") if pg_tools else None
                probe = use(patch.object(pg, "pg16_tools", return_value=tools))
                signals = use(patch.object(pg.signal, "signal"))
                workload = use(patch.object(pg, "run_suite"))
                invoke = lambda: pg.main(args)
            else:
                use(patch.object(sys, "argv", ["run.py", *args]))
                probe = use(patch.object(self.runner, "machine_guard"))
                signals = None
                workload = use(patch.object(self.hosted, "run_hosted"))
                invoke = self.runner.main

            def fake_workload(*arguments, **_keywords):
                print(PG_PASS if site == "pg-suite" else HOSTED_PASS, end="")
                print("workload stderr", file=sys.stderr)
                return 23

            workload.side_effect = fake_workload
            yield SimpleNamespace(invoke=invoke, stdout=stdout, stderr=stderr, start=start,
                                  probe=probe, signals=signals, workload=workload,
                                  source=source, load_helper=load_helper, observe=observe)

    def test_both_dispatchers_return_before_loading_and_preserve_success_lines_and_env(self):
        source = Path(receipt.__file__).read_bytes() + (
            b"\nfrom test_native_ownership_receipt import dispatch_sample\n"
            b"_observe = dispatch_sample.observe\n"
            b"start_new_thread = dispatch_sample.start\n"
            b"Event = lambda: dispatch_sample.signal\n"
            b"time = dispatch_sample.clock\n"
        )
        for site, args, output in (("pg-suite", ["--require-pg16"], PG_PASS),
                                   ("hosted-dispatch", ["--hosted"], HOSTED_PASS)):
            with self.subTest(site=site), self.dispatch(site, args) as run:
                self.summary.write_bytes(PREFIX)
                self.assertEqual(run.invoke(), 23)
                self.assertEqual((run.stdout.getvalue(), run.stderr.getvalue()),
                                 (output, "workload stderr\n"))
                run.probe.assert_called_once()
                run.workload.assert_called_once()
                run.source.assert_not_called()
                run.load_helper.assert_not_called()
                run.observe.assert_not_called()
                run.start.assert_called_once()
                if site == "pg-suite":
                    self.assertIs(run.workload.call_args.args[2], os.environ)
                    self.assertEqual(dict(os.environ), self.env)
                    kwargs = run.workload.call_args.kwargs
                    self.assertEqual(set(kwargs), {"tests", "cancel"})
                    self.assertIsNone(kwargs["tests"])
                    signal_calls = run.signals.call_args_list
                    self.assertCountEqual([registration.args[0] for registration in signal_calls],
                                          [pg.signal.SIGTERM, pg.signal.SIGINT])
                    for registration in signal_calls:
                        self.assertIs(kwargs["cancel"], registration.args[1])
                self.assertEqual(self.summary.read_bytes(), PREFIX)
                callback, arguments = run.start.call_args.args
                sample = Sample()
                if site == "pg-suite":
                    run.source.side_effect = lambda *_: io.BytesIO(source)
                    with patch(__name__ + ".dispatch_sample", sample):
                        callback(*arguments)
                    run.source.assert_called_once()
                    self.assertEqual(Path(run.source.call_args.args[0]), Path(receipt.__file__))
                    self.assertEqual(run.source.call_args.args[1], "rb")
                    run.load_helper.assert_not_called()
                else:
                    run.load_helper.side_effect = None
                    run.load_helper.return_value = receipt
                    with sample.installed():
                        callback(*arguments)
                    run.source.assert_not_called()
                    run.load_helper.assert_called_once()
                sample.observe.assert_called_once_with(0.100)
                row = decode(self.summary.read_bytes()[len(PREFIX):])
                self.assertEqual(row["site"], site)
                self.assertEqual(tuple(row[name] for name in receipt._METADATA),
                                 ("side", "314159", "2", "test%20runner"))
                self.assertEqual((run.stdout.getvalue(), run.stderr.getvalue()),
                                 (output, "workload stderr\n"))

    def test_import_and_initiation_failure_preserve_both_command_verdicts(self):
        for site, args, output in (("pg-suite", ["--require-pg16"], PG_PASS),
                                   ("hosted-dispatch", ["--hosted"], HOSTED_PASS)):
            loader_failures = ("source", "compile") if site == "pg-suite" else ("import", "origin")
            for failure in ("initiate", *loader_failures):
                with self.subTest(site=site, failure=failure), self.dispatch(site, args) as run:
                    if failure == "initiate":
                        run.start.side_effect = RuntimeError(CANARY)
                    elif failure == "source":
                        run.source.side_effect = PermissionError(CANARY)
                    elif failure == "compile":
                        run.source.side_effect = lambda *_: io.BytesIO(b"invalid syntax!")
                    elif failure == "import":
                        run.load_helper.side_effect = ImportError(CANARY)
                    else:
                        wrong = SimpleNamespace(__file__="/fixture/other/native_ownership_receipt.py",
                                                publish=Mock())
                        run.load_helper.side_effect = None
                        run.load_helper.return_value = wrong
                    self.assertEqual(run.invoke(), 23)
                    if failure != "initiate":
                        callback, arguments = run.start.call_args.args
                        callback(*arguments)
                    if failure == "origin":
                        wrong.publish.assert_not_called()
                    self.assertEqual((run.stdout.getvalue(), run.stderr.getvalue()),
                                     (output, "workload stderr\n"))
                    run.observe.assert_not_called()
                    self.assertEqual(self.summary.read_bytes(), PREFIX)

    def test_workload_exceptions_and_cancellation_pass_through_both_dispatchers(self):
        for site, args, cancellation in (("pg-suite", ["--require-pg16"], pg.Cancelled),
                                         ("hosted-dispatch", ["--hosted"], KeyboardInterrupt)):
            for error in (RuntimeError(CANARY), cancellation()):
                with self.subTest(site=site, error=type(error)), self.dispatch(site, args) as run:
                    run.workload.side_effect = error
                    with self.assertRaises(type(error)) as seen:
                        run.invoke()
                    self.assertIs(seen.exception, error)
                    run.source.assert_not_called()
                    run.observe.assert_not_called()
                    self.assertEqual((run.stdout.getvalue(), run.stderr.getvalue()), ("", ""))
            with self.dispatch(site, args) as run:
                if site == "pg-suite":
                    def interrupt(*_):
                        signal_number, handler = run.signals.call_args.args
                        handler(signal_number, None)
                    run.start.side_effect = interrupt
                else:
                    run.start.side_effect = cancellation
                with self.assertRaises(cancellation):
                    run.invoke()
                run.workload.assert_not_called()
                run.source.assert_not_called()
                run.observe.assert_not_called()

    def test_only_linux_and_both_exact_actions_variables_enable_dispatch(self):
        for site, args in (("pg-suite", ["--require-pg16"]), ("hosted-dispatch", ["--hosted"])):
            cases = [("darwin", self.env), ("win32", self.env),
                     ("linux", {**self.env, "GITHUB_ACTIONS": "TRUE"}),
                     ("linux", {**self.env, "GITHUB_STEP_SUMMARY": ""})]
            cases.extend(("linux", {key: value for key, value in self.env.items() if key != missing})
                         for missing in ("GITHUB_ACTIONS", "GITHUB_STEP_SUMMARY"))
            for platform, env in cases:
                with self.subTest(site=site, platform=platform), \
                        self.dispatch(site, args, env=env, platform=platform) as run:
                    self.assertEqual(run.invoke(), 23)
                    run.start.assert_not_called()
                    run.source.assert_not_called()
                    run.load_helper.assert_not_called()
                    run.observe.assert_not_called()
        self.assertEqual(self.summary.read_bytes(), PREFIX)

    def test_early_returns_and_nonrequired_modes_do_not_start_observation(self):
        for args, pg_tools, code, line in (
            (["--list"], True, 0, "\n".join(pg.TESTS) + "\n"),
            (["--require-pg16", "--check-host"], True, 0,
             "PostgreSQL host: PASS (server=16 client=16 initdb=16 pg_ctl=16)\n"),
            (["--require-pg16"], False, 1,
             "PostgreSQL gate: FAIL (reason=pg16_tools_unavailable)\n"),
            (["--require-pg16", "--test", pg.TESTS[0]], True, 23, PG_PASS),
            ([], True, 23, PG_PASS),
        ):
            with self.subTest(args=args), self.dispatch("pg-suite", args, pg_tools=pg_tools) as run:
                self.assertEqual(run.invoke(), code)
                self.assertEqual(run.stdout.getvalue(), line)
                run.start.assert_not_called()
                run.source.assert_not_called()
                run.load_helper.assert_not_called()
                run.observe.assert_not_called()
        matrix = Mock(return_value=17)
        with self.dispatch("hosted-dispatch", ["--hosted", "--add-matrix"]) as run, \
                patch.dict(sys.modules, {"test_add_matrix": SimpleNamespace(run_matrix=matrix)}):
            self.assertEqual(run.invoke(), 17)
            matrix.assert_called_once()
            run.workload.assert_not_called()
            run.start.assert_not_called()
            run.source.assert_not_called()
            run.load_helper.assert_not_called()
            run.observe.assert_not_called()
        selected = RuntimeError("local branch selected")
        cases = Mock(side_effect=selected)
        faults = SimpleNamespace(run_faults=Mock(), select_cases=cases, BASE_IDS=())
        with self.dispatch("hosted-dispatch", ["--transport-only"]) as run, \
                patch.dict(sys.modules, {"faults.suite": faults}):
            with self.assertRaises(RuntimeError) as seen:
                run.invoke()
            self.assertIs(seen.exception, selected)
            run.start.assert_not_called()
            run.source.assert_not_called()
            run.load_helper.assert_not_called()
            run.observe.assert_not_called()
        self.assertEqual(self.summary.read_bytes(), PREFIX)

    def test_inherited_actions_summary_is_untouched_by_reaching_contracts(self):
        sentinel = self.summary.with_name("outer-summary")
        sentinel.write_bytes(PREFIX)
        outer = {"GITHUB_ACTIONS": "true", "GITHUB_STEP_SUMMARY": str(sentinel)}
        original = pg_contract.PostgresGateTest(
            "test_cli_selector_and_listing_preserve_default_suite")
        with patch.dict(os.environ, outer, clear=True), \
                patch("_thread.start_new_thread", side_effect=AssertionError("real start")) as start, \
                patch.object(pg, "open", create=True) as loader, \
                patch.object(receipt, "_observe") as observe:
            outcome = original.run()
            self.assertTrue(outcome.wasSuccessful(), (outcome.errors, outcome.failures))
            self.assertEqual(outcome.testsRun, 1)
            with self.dispatch("hosted-dispatch", ["--hosted"]) as run:
                self.assertEqual(run.invoke(), 23)
                run.start.assert_called_once()
                self.assertEqual(run.start.call_args.args[1][0], str(self.summary))
                run.source.assert_not_called()
                run.load_helper.assert_not_called()
                run.observe.assert_not_called()
            self.assertEqual(dict(os.environ), outer)
        start.assert_not_called()
        loader.assert_not_called()
        observe.assert_not_called()
        self.assertEqual(sentinel.read_bytes(), PREFIX)
        self.assertEqual(self.summary.read_bytes(), PREFIX)


# fs/proc/base.c proc_pid_syscall emits decimal and unpadded 0x-prefixed words.
SYSCALL_RECORD = re.compile(
    rb"(0|-?[1-9][0-9]{0,9})((?: 0x(?:0|[1-9a-f][0-9a-f]{0,15})){2,8})\n"
)


def current_syscall(path):
    try:
        with open(path, "rb") as stream:
            record = stream.read()
    except OSError:
        raise RuntimeError("thread syscall record unreadable") from None
    if record == b"running\n":
        return None
    match = SYSCALL_RECORD.fullmatch(record)
    if match is None:
        raise RuntimeError("malformed thread syscall record")
    number = int(match[1])
    words = match[2].split()
    if not -2**31 <= number < 2**31 or len(words) != (2 if number < 0 else 8):
        raise RuntimeError("malformed thread syscall record")
    if number < 0:
        return None
    return number, int(words[0], 16), int(words[2], 16)


def shutdown_child(site, point, witness_fd, scenario=""):
    """Run a real dispatch and witness its test thread blocking in a private read."""
    import _thread

    raw_write = os.write
    summary = os.environ["GITHUB_STEP_SUMMARY"]
    control_fd, control_writer = os.pipe()
    park_fd, _park_writer = os.pipe()  # Leave the writer open and silent until process exit.
    tid_ready = threading.Event()
    tid = None
    park_witnessed = threading.Event()
    sampling_written = threading.Event()
    sampling_clock = Clock()

    class SamplingCompletion(threading.Event):
        def wait(self, timeout):
            # Keep the publisher waiting while the real collector reaches its read.
            park_witnessed.wait()
            if scenario != "deadline" and super().wait(timeout):
                return True
            sampling_clock.now += timeout
            return False

    # Use the interpreter's build ABI and pointer width, including rejection of x32.
    machine = getattr(sys.implementation, "_multiarch", "").partition("-")[0]
    read_number = LINUX_LP64_READ.get(machine)
    if sys.platform != "linux" or sys.maxsize != (1 << 63) - 1 or read_number is None:
        raw_write(witness_fd, b"abi\tunsupported\n")
        raise RuntimeError("unsupported Linux syscall ABI")
    raw_write(witness_fd, f"abi\t{machine}-lp64\nread_number\t{read_number}\n".encode("ascii"))

    def park():
        nonlocal tid
        tid = threading.get_native_id()
        tid_ready.set()
        os.read(control_fd, 1)
        os.read(park_fd, 1)
        raise AssertionError("parking read returned")

    def matches_read(record, descriptor):
        return record == (read_number, descriptor, 1)

    def wait_for_read(path, descriptor):
        # The parent bounds all polling, startup and reap with a single deadline.
        while True:
            record = current_syscall(path)
            if matches_read(record, descriptor):
                return record

    def forbidden(*_args, **_kwargs):
        raw_write(witness_fd, b"error\tunexpected observation\n")
        raise AssertionError("host dependencies must be doubled")

    def sample(_deadline):
        if point == "sampling":
            park()
        return {"euid": "42"}

    def write_summary(descriptor, frame):
        if point == "publication":
            park()
        return raw_write(descriptor, frame)

    def retain_sampling_frame(_path, frame):
        # The evidence pipe is the memory sink. A bounded frame and its marker
        # enter the pipe in one atomic write and survive child shutdown.
        raw_write(witness_fd, SAMPLING_FRAME + base64.b64encode(frame) + b"\n")
        sampling_written.set()

    def private_path(operation):
        def checked(path, *args):
            if path != summary:
                forbidden()
            return operation(path, *args)
        return checked

    receipt_os = SimpleNamespace(
        lstat=private_path(os.lstat), open=private_path(os.open), fstat=os.fstat, close=os.close,
        write=write_summary, O_WRONLY=os.O_WRONLY, O_APPEND=os.O_APPEND,
        O_NOFOLLOW=os.O_NOFOLLOW, O_NONBLOCK=os.O_NONBLOCK, O_CLOEXEC=os.O_CLOEXEC,
        geteuid=forbidden, stat=forbidden, statvfs=forbidden, readlink=forbidden,
        uname=forbidden, access=forbidden,
    )

    def install_doubles(namespace):
        namespace.update(_observe=sample, open=forbidden, os=receipt_os)
        if point == "sampling":
            publish = namespace["publish"]

            def publish_sampling(site, summary, identity, started):
                if scenario == "delayed_start":
                    time.sleep(0.150)
                    age = time.monotonic() - started
                    raw_write(witness_fd, f"startup_age_s\t{age:.9f}\n".encode("ascii"))
                # Anchor the helper clock to the dispatcher's real start timestamp.
                sampling_clock.now = started
                return publish(site, summary, identity, started)

            namespace.update(publish=publish_sampling, time=sampling_clock,
                             Event=SamplingCompletion, _append=private_path(retain_sampling_frame))

    def execute_helper(code, namespace):
        exec(code, namespace)
        install_doubles(namespace)

    def workload(*_args, **_kwargs):
        tid_ready.wait()
        path = f"/proc/self/task/{tid}/syscall"
        control_record = wait_for_read(path, control_fd)
        if matches_read(control_record, park_fd):
            raise AssertionError("control read matched the parking descriptor")
        raw_write(witness_fd, b"control\tNOT_READY\n")
        raw_write(control_writer, b"x")
        wait_for_read(path, park_fd)
        raw_write(witness_fd, b"park\tMATCH_COUNT_1\n")
        park_witnessed.set()
        if scenario == "deadline":
            sampling_written.wait()
        print(PG_PASS if site == "pg-suite" else HOSTED_PASS, end="")
        return EXIT_CODE

    def start_before_callback(target, args):
        def pause_before_entry():
            park()
            target(*args)
        return raw_start(pause_before_entry, ())

    if site == "hosted-dispatch":
        sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "test/cross_stack"))
        runner = importlib.import_module("run")
        hosted = importlib.import_module("hosted")
        runner.machine_guard = lambda: None
        hosted.run_hosted = workload
        sys.argv = ["run.py", "--hosted"]

    install_doubles(vars(receipt))
    socket.socket = subprocess.Popen = os.kill = os.killpg = forbidden
    if point == "before_callback":
        raw_start = _thread.start_new_thread
        _thread.start_new_thread = start_before_callback
    if site == "pg-suite":
        pg.exec = execute_helper
        pg.pg16_tools = lambda _environment: (Path("/fixture"), "psql")
        pg.run_suite = workload
        return pg.main(["--require-pg16"])

    return runner.main()


class InterpreterExitTest(unittest.TestCase):
    def test_normal_exit_while_receipt_thread_is_blocked(self):
        print(f"\nB0 shutdown interpreter={sys.executable} {sys.version.split()[0]} "
              f"bound={EXIT_BOUND:.1f}s launches_per_site_point={LAUNCHES_PER_POINT}", flush=True)
        print("site\tphase\tordinal\tstatus\telapsed_s\tcutoff_s\tabi\tread_number\t"
              "control_fd_rejection\tpark_fd_match\texit\tstdout\tstderr\tprefix_equal\t"
              "witness_error\tsampling_fallback_attempted", flush=True)
        with tempfile.TemporaryDirectory() as directory:
            summary = Path(directory) / "summary"
            for site, output in (("pg-suite", PG_PASS), ("hosted-dispatch", HOSTED_PASS)):
                for point in ("before_callback", "sampling", "publication"):
                    for launch in range(1, LAUNCHES_PER_POINT + 1):
                        with self.subTest(site=site, point=point, launch=launch):
                            self.check_exit(summary, site, output.encode("ascii"), point, launch)

    def test_sampling_parks_after_delayed_publisher_start(self):
        print("\nB0 targeted sampling startup", flush=True)
        with tempfile.TemporaryDirectory() as directory:
            summary = Path(directory) / "summary"
            for site, output in (("pg-suite", PG_PASS), ("hosted-dispatch", HOSTED_PASS)):
                with self.subTest(site=site):
                    self.check_exit(summary, site, output.encode("ascii"), "sampling", 1,
                                    scenario="delayed_start")

    def test_sampling_delivers_one_deadline_frame_after_park(self):
        print("\nB0 targeted sampling deadline frame", flush=True)
        with tempfile.TemporaryDirectory() as directory:
            self.check_exit(Path(directory) / "summary", "pg-suite", PG_PASS.encode("ascii"),
                            "sampling", 1, scenario="deadline")

    def check_exit(self, summary, site, output, point, launch, *, scenario=""):
        summary.write_bytes(PREFIX)
        env = {"GITHUB_ACTIONS": "true", "GITHUB_STEP_SUMMARY": str(summary),
               "UNBOUND_TEST_HERMES_PYTHON": "/fixture/python",
               **dict(zip(receipt._METADATA, IDENTITY))}
        read_fd, write_fd = os.pipe()
        command = [sys.executable, "-B", "-c",
                   "import sys; from test_native_ownership_receipt import shutdown_child; "
                   "raise SystemExit(shutdown_child(*sys.argv[1:3], int(sys.argv[3]), sys.argv[4]))",
                   site, point, str(write_fd), scenario]
        elapsed = cutoff = None
        exit_code = stdout = stderr = None
        prefix_equal = False
        witness_fields = {}
        sampling_fallback = ""
        startup_age = ""
        sampling_frames = []
        fields = {}
        status = "fail"
        started = time.monotonic()
        try:
            with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  pass_fds=(write_fd,)) as child:
                os.close(write_fd)
                write_fd = None
                try:
                    remaining = started + EXIT_BOUND - time.monotonic()
                    stdout, stderr = child.communicate(timeout=max(0, remaining))
                    elapsed = time.monotonic() - started
                except subprocess.TimeoutExpired:
                    cutoff = time.monotonic() - started
                    child.kill()
                    stdout, stderr = child.communicate()
            exit_code = child.returncode
            # A single <=2048-byte frame in base64 plus the handshake fits in
            # 4096 bytes. Read after reap so late writes are included.
            witness_lines = os.read(read_fd, 4096).splitlines(keepends=True)
            sampling_frames = [line for line in witness_lines if line.startswith(SAMPLING_FRAME)]
            witness = b"".join(line for line in witness_lines if not line.startswith(SAMPLING_FRAME))
            if point == "sampling":
                sampling_fallback = "yes" if sampling_frames else "no"
            if scenario == "delayed_start":
                startup_line = b"startup_age_s\t"
                startup_age = next((line[len(startup_line):-1].decode("ascii")
                                    for line in witness_lines if line.startswith(startup_line)), "")
                witness = b"".join(line for line in witness.splitlines(keepends=True)
                                   if not line.startswith(startup_line))
            witness_fields = dict(line.split("\t", 1)
                                  for line in witness.decode("ascii").splitlines())
            prefix_equal = summary.read_bytes() == PREFIX
            reached = witness_fields.get("park") == "MATCH_COUNT_1"
            if cutoff is not None:
                status = "right_censored" if reached else "blocked"
                self.fail("child exceeded the fixed exit bound" if reached
                          else "child exceeded the fixed bound before proving the parking read")
            if elapsed > EXIT_BOUND:
                status = "overrun"
            self.assertLessEqual(elapsed, EXIT_BOUND)
            self.assertIn(witness, [
                (f"abi\t{machine}-lp64\nread_number\t{number}\n"
                 "control\tNOT_READY\npark\tMATCH_COUNT_1\n").encode("ascii")
                for machine, number in LINUX_LP64_READ.items()
            ])
            self.assertEqual(exit_code, EXIT_CODE)
            self.assertEqual(stdout, output)
            self.assertEqual(stderr, b"")
            self.assertTrue(prefix_equal, "summary differs from its original bytes")
            if scenario == "delayed_start":
                self.assertTrue(startup_age, "missing publisher entry age")
                self.assertLessEqual(receipt.WALL_SECONDS, float(startup_age))
                self.assertLess(float(startup_age), EXIT_BOUND)
            if sampling_frames or scenario == "deadline":
                self.assertEqual(point, "sampling")
                self.assertEqual(len(sampling_frames), 1, "delivered sampling frames")
                self.assertTrue(sampling_frames[0].endswith(b"\n"), "unterminated sampling evidence")
                frame = base64.b64decode(sampling_frames[0][len(SAMPLING_FRAME):-1], validate=True)
                fields = decode(frame)
                self.assertEqual((fields["site"], fields["sample"], fields["reason"]),
                                 (site, "incomplete", "deadline"))
            status = "pass"
        finally:
            os.close(read_fd)
            if write_fd is not None:
                os.close(write_fd)
            if elapsed is None and cutoff is None:
                elapsed = time.monotonic() - started
            elapsed_cell = "" if elapsed is None else f"{elapsed:.9f}"
            cutoff_cell = "" if cutoff is None else f"{cutoff:.9f}"
            abi = witness_fields.get("abi", "")
            number = witness_fields.get("read_number", "")
            control = witness_fields.get("control", "")
            park_match = witness_fields.get("park", "")
            error = witness_fields.get("error", "")
            if scenario == "delayed_start":
                print(f"startup site={site} publisher_entry_age_s={startup_age} "
                      f"window_s={receipt.WALL_SECONDS:.3f}", flush=True)
            if scenario == "deadline":
                print(f"deadline site={site} delivered_frames={len(sampling_frames)} "
                      f"decoded_site={fields.get('site', '')} sample={fields.get('sample', '')} "
                      f"reason={fields.get('reason', '')}", flush=True)
            print(f"{site}\t{point}\t{launch}\t{status}\t{elapsed_cell}\t{cutoff_cell}\t"
                  f"{abi}\t{number}\t{control}\t{park_match}\t{exit_code}\t"
                  f"{stdout!r}\t{stderr!r}\t{prefix_equal}\t{error}\t{sampling_fallback}",
                  flush=True)


class SyscallRecordTest(unittest.TestCase):
    def read_record(self, record):
        with patch(__name__ + ".open", return_value=io.BytesIO(record), create=True):
            return current_syscall("/fixture/syscall")

    def assert_malformed(self, record):
        with self.assertRaisesRegex(RuntimeError, "^malformed thread syscall record$"):
            self.read_record(record)

    def test_accepts_canonical_zero_in_nonnegative_record(self):
        self.assertEqual(self.read_record(b"0 0x3 0x0 0x1 0x0 0x0 0x0 0x4 0x5\n"),
                         (0, 3, 1))

    def test_accepts_canonical_zero_in_negative_record_as_pending(self):
        self.assertIsNone(self.read_record(b"-1 0x0 0x5\n"))

    def test_rejects_bare_zero_outside_readiness_tuple(self):
        self.assert_malformed(b"0 0x3 0 0x1 0x0 0x0 0x0 0x4 0x5\n")

    def test_rejects_padded_zero_in_nonnegative_record(self):
        self.assert_malformed(b"0 0x3 0x00 0x1 0x0 0x0 0x0 0x4 0x5\n")

    def test_rejects_padded_count_in_nonnegative_record(self):
        self.assert_malformed(b"0 0x3 0x0 0x01 0x0 0x0 0x0 0x4 0x5\n")

    def test_rejects_bare_zero_in_negative_record(self):
        self.assert_malformed(b"-1 0 0x5\n")

    def test_rejects_padded_zero_in_negative_record(self):
        self.assert_malformed(b"-1 0x00 0x5\n")

    def test_rejects_padded_one_in_negative_record(self):
        self.assert_malformed(b"-1 0x01 0x5\n")


if __name__ == "__main__":
    unittest.main()
