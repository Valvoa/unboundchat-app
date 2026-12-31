# SPDX-License-Identifier: MIT
"""Bounded, content-free gate for the socket-only PG16 migration regressions.

Run: python3 tool/ci/run_postgres_tests.py --require-pg16
UNBOUND_PG_BIN and UNBOUND_PSQL can select preinstalled tools; nothing is fetched.
The container-based audit_integrity and authenticated GoTrue/PostgREST drill
have separately provisioned prerequisites and are not socket-only regressions.
"""
import argparse
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

import pg_stage1_owner as ownership
from pg_stage1_owner import LaunchRefused, RunnerError


TESTS = (
    "builtin_agent_counters_test.py",
    "mailbox_signout_order_test.py",
    "audit_blob_deletion_catalog_test.py",
    "audit_cloud_admission_test.py",
    "audit_sync_owner_admission_test.py",
    "developer_contact_retention_test.py",
    # Cursor proofs need historical databases; the bounds proof reapplies
    # 170000. Isolate both from the owner's irreversible activation tests.
    "migration_chunk_two_test.py",
    "sync_blob_exact_deletion_receipt_test.py",
    "sync_pending_reset_and_agent_runs_rollback_test.py",
    "sync_crypto_delete_gate_rollback_test.py",
    "sync_pending_reset_status_test.py",
    "sync_guard_provenance_test.py",
    "sync_guard_provenance_rollback_test.py",
    "sync_reset_finish_format_test.py",
    "sync_reset_version_lock_rollback_test.py",
    "sync_reset_deletion_order_test.py",
    "sync_reset_version_lock_test.py",
    "sync_old_build_wipe_completes_test.py",
    "sync_reset_finish_build_gate_test.py",
    "sync_identity_denial_reasons_test.py",
    "sync_identity_absent_only_admission_test.py",
    "sync_identity_expected_owner_test.py",
    "sync_reset_cloud_tombstone_prerequisite_test.py",
    "sync_reset_cut2_followup_rollback_test.py",
    "sync_admission_reason_test.py",
    "sync_session_passphrase_rebind_test.py",
    "sync_session_passphrase_rebind_rollback_test.py",
    "sync_wipe_capability_and_cleanup_test.py",
    "sync_wipe_migration_order_rollback_test.py",
    "sync_storage_limits_race_test.py",
    "telemetry_add_auto_event_prefix_test.py",
    "telemetry_sync_notification_bounds_test.py",
    "telemetry_time_partitions_test.py",
)
TEST_SECONDS = 180
FILE_ALLOWANCE_SECONDS = 70
CHILD_STOP_WAIT_SECONDS = 5
CHILD_STOP_SECONDS = 2 * CHILD_STOP_WAIT_SECONDS
CLUSTER_STOP_SECONDS = 8
# Reserve cleanup for up to five owned data directories from the active file.
MAX_OWNED_CLUSTERS = 5
PER_FILE_CLEANUP_SECONDS = CHILD_STOP_SECONDS + CLUSTER_STOP_SECONDS * MAX_OWNED_CLUSTERS


class Cancelled(Exception):
    pass


class Cancellation:
    def __init__(self):
        self.active = False
        self.requested = False

    def __call__(self, _signum, _frame):
        if not self.active:
            raise Cancelled()
        # Latch before returning into Popen, wait or recovery. Further signals
        # never unwind a child handoff or create a fresh cleanup window.
        self.requested = True


def suite_seconds(tests):
    if len(tests) == 1:
        return TEST_SECONDS + PER_FILE_CLEANUP_SECONDS
    return len(tests) * FILE_ALLOWANCE_SECONDS


def pg16_tools(env):
    """Probe binaries, including their loader dependencies, without raw output."""
    selected = env.get("UNBOUND_PG_BIN")
    candidates = [Path(selected)] if selected else [
        Path.home() / ".local/opt/pgsql16/bin",
        Path("/usr/lib/postgresql/16/bin"),
    ]
    found = shutil.which("postgres", path=env.get("PATH", ""))
    if not selected and found:
        candidates.append(Path(found).parent)
    psql = env.get("UNBOUND_PSQL") or shutil.which("psql", path=env.get("PATH", ""))
    for candidate in candidates:
        bundled_client = candidate / "psql"
        client = (env.get("UNBOUND_PSQL") or
                  (str(bundled_client) if bundled_client.is_file() else psql)
                  or str(bundled_client))
        try:
            for binary in [str(candidate / name) for name in
                           ("postgres", "initdb", "pg_ctl")] + [client]:
                result = subprocess.run([binary, "--version"], env=env,
                                        capture_output=True, timeout=5)
                if result.returncode or not re.search(
                        rb"\(PostgreSQL\) 16\.", result.stdout):
                    break
            else:
                return candidate, client
        except (OSError, subprocess.TimeoutExpired):
            # The caller reports one categorical prerequisite verdict.
            continue
    return None


class Attempt:
    def __init__(self, cancel, work_end, cleanup_end, suite_limited):
        self.cancel = cancel
        self.work_end = work_end
        self.cleanup_end = cleanup_end
        self.suite_limited = suite_limited
        self.admitted = False
        self.status = None
        self.reason = None
        self.cleanup_error = None
        self.cleanup_detail = None
        self.proc_diagnostic = None

    def ownership_failed(self, detail, child=None):
        if self.cleanup_error is None:
            self.cleanup_error = "runner_error"
            self.cleanup_detail = detail
            if detail == "proc_scan":
                self.proc_diagnostic = getattr(child, "proc_diagnostic", None)

    def expire(self):
        self.reason = "suite_deadline" if self.suite_limited else "test_deadline"

    def work_closed(self):
        expired = not ownership.remaining(self.work_end)
        if self.cancel.requested:
            self.reason = "cancelled"
        elif expired:
            self.expire()
        return self.reason is not None

    def watch(self, child):
        while not self.work_closed():
            report = child.launch_report()
            self.status = child.observe()
            if self.status is not None and report is None:
                # The report can be buffered before exit without being read
                # until after WNOWAIT. Both reads belong to this sample.
                report = child.launch_report()
            if (report in (b"S", b"E") and self.status is not None
                    and self.status != (125 if report == b"S" else 126)):
                self.ownership_failed("launch_report")
                child.refused = True
                # The contradiction stays a cleanup error. A cutoff sampled
                # with it keeps the primary verdict and its rc.
                if not self.work_closed():
                    self.reason = "test_launch"
                return
            # Commit a new work result only after the entire sample.
            if self.work_closed():
                return
            if report == b"C":
                self.admitted = True
            if report in (b"S", b"E"):
                self.reason = "test_launch"
                return
            if self.status is not None:
                self.reason = ("test_launch" if not self.admitted
                               else "test_exit" if self.status else None)
                if not self.admitted:
                    self.ownership_failed("launch_report")
                return
            ownership.pause(self.work_end)

    def retire(self, child):
        try:
            if child is None:
                return
            deadline = min(self.cleanup_end, time.monotonic() + CHILD_STOP_SECONDS)
            self.status = ownership.retire_group(
                child, deadline, CHILD_STOP_WAIT_SECONDS,
                withdraw=self.status is None,
            )
            report = child.launch_report()
            if report in (b"S", b"E"):
                if not self.reason:
                    self.reason = "test_launch"
                if self.status != (125 if report == b"S" else 126):
                    raise RunnerError("refusal_status")
        except Cancelled:
            self.cancel.requested = True
            self.ownership_failed(getattr(child, "failure_detail", None) or "unknown", child)
        except Exception as error:
            self.ownership_failed(getattr(child, "failure_detail", None)
                                  or ownership.failure_detail(error), child)
        finally:
            if child is not None:
                self.status = child.status
                try:
                    child.close_report()
                except OSError:
                    self.ownership_failed("close_report")

    def run(self, root, command, env, journal, inode):
        child = None
        try:
            if not self.work_closed():
                child = ownership.launch("cli", command, root, env, self.work_end,
                                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                self.watch(child)
        except Cancelled:
            self.cancel.requested = True
            self.reason = "cancelled"
        except ownership.LaunchHandoffError as error:
            child = error.child
            self.ownership_failed("launch_handoff")
            if not self.work_closed():
                self.reason = "runner_error"
        except (OSError, LaunchRefused):
            if child is not None:
                child.refused = True
                self.ownership_failed(getattr(child, "failure_detail", None) or "unknown")
            if not self.work_closed():
                self.reason = "test_launch"
        except Exception as error:
            self.reason = "runner_error"
            self.ownership_failed(ownership.failure_detail(error))
            if child is not None:
                child.refused = True

        self.retire(child)
        try:
            deadline = min(self.cleanup_end,
                           time.monotonic() + min(CLUSTER_STOP_SECONDS, CHILD_STOP_WAIT_SECONDS))
            if not ownership.recover(journal.parent, journal, inode, deadline):
                self.cleanup_error = self.cleanup_error or "owned_cluster_cleanup"
        except Cancelled:
            self.cancel.requested = True
            self.ownership_failed("recovery")
        except Exception:
            self.ownership_failed("recovery")

    def publish(self, name, started, output):
        primary = self.reason
        if primary in ("suite_deadline", "test_deadline"):
            status, counts = f"TIMED_OUT reason={primary}", (0, 0, 1)
        elif primary == "cancelled":
            status, counts = "CANCELLED reason=signal", (0, 0, 0)
        elif primary:
            status, counts = f"FAIL reason={primary}", (0, 1, 0)
        elif self.cleanup_error:
            status, counts = f"FAIL reason={self.cleanup_error}", (0, 1, 0)
        else:
            status, counts = "PASS", (1, 0, 0)
        elapsed = int((time.monotonic() - started) * 1000)
        exit_status = f" exit_status={self.status}" if status != "PASS" and self.status is not None else ""
        print(f"{status} test={name} elapsed_ms={elapsed}{exit_status}", file=output, flush=True)
        if self.cleanup_error:
            detail = f" detail={self.cleanup_detail}" if self.cleanup_detail else ""
            evidence = f" {self.proc_diagnostic}" if self.proc_diagnostic else ""
            print(f"FAIL postgres reason={self.cleanup_error}{detail}{evidence}", file=output)
            if primary and primary != self.cleanup_error and (self.status != 0 or counts[2] or primary == "cancelled"):
                counts = (counts[0], counts[1] + 1, counts[2])
        return counts


def run_suite(root, tools, env, output, tests=None, *, cancel=None):
    """Supervise one serial suite. The caller supplies any outer watchdog."""
    if cancel is not None:
        return _run_suite(root, tools, env, output, tests, cancel)
    cancel = Cancellation()
    cancel.active = True
    previous = {}
    try:
        # Imported singleton callers have the same interruption behavior on
        # their main thread. launch refuses a non-main-thread wait owner.
        if threading.current_thread() is threading.main_thread():
            for sig in (signal.SIGTERM, signal.SIGINT):
                previous[sig] = signal.signal(sig, cancel)
        return _run_suite(root, tools, env, output, tests, cancel)
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)


def _run_suite(root, tools, env, output, tests, cancel):
    pg_bin, psql = tools
    selected = TESTS if tests is None else tests
    started = time.monotonic()
    deadline = started + suite_seconds(selected)
    passed = failed = timed_out = 0
    try:
        parent = root / "build"
        parent.mkdir(exist_ok=True)
        directory = Path(tempfile.mkdtemp(prefix="pg.", dir=parent)).resolve()
        descriptor = os.open(directory, os.O_RDONLY)
        try:
            alias = f"/proc/{os.getpid()}/fd/{descriptor}"
            child_env = {**env, "TMPDIR": alias if Path(alias).is_dir() else str(directory),
                         "PYTHONDONTWRITEBYTECODE": "1"}
            clean = True
            for index, name in enumerate(selected):
                if cancel.requested:
                    break
                test_started = time.monotonic()
                available = deadline - PER_FILE_CLEANUP_SECONDS
                if test_started >= available:
                    timed_out += 1
                    print("TIMED_OUT postgres reason=suite_deadline", file=output)
                    break
                journal = directory / f"fixture.{index}"
                with journal.open("xb", buffering=0) as stream:
                    if stream.write(ownership.JOURNAL_HEADER) != len(ownership.JOURNAL_HEADER):
                        raise RunnerError("short_journal_header")
                    os.fsync(stream.fileno())
                    st = os.fstat(stream.fileno())
                file_end = test_started + TEST_SECONDS
                work_end = min(file_end, available)
                cleanup_end = min(deadline, work_end + PER_FILE_CLEANUP_SECONDS)
                attempt = Attempt(cancel, work_end, cleanup_end, len(selected) != 1 and available < file_end)
                command = [sys.executable, str((root / "test/postgres" / name).absolute()),
                           "--pg-bin", str(pg_bin), "--psql", psql]
                attempt.run(root, command, {**child_env, ownership.JOURNAL_ENV: str(journal),
                                            ownership.DEADLINE_ENV: str(cleanup_end)},
                            journal, (st.st_dev, st.st_ino))
                new_passed, new_failed, new_timeouts = attempt.publish(name, test_started, output)
                passed += new_passed
                failed += new_failed
                timed_out += new_timeouts
                clean = attempt.cleanup_error is None
                if not clean:
                    break
            if clean:
                shutil.rmtree(directory)
        finally:
            os.close(descriptor)
    except Exception as error:
        if isinstance(error, Cancelled):
            cancel.requested = True
        failed += 1
        print("FAIL postgres reason=runner_error", file=output)
    cancelled = cancel.requested
    if cancelled:
        print("CANCELLED postgres reason=signal", file=output)
    status = ("CANCELLED" if cancelled else "TIMED_OUT" if timed_out
              else "FAIL" if failed else "PASS")
    elapsed = int((time.monotonic() - started) * 1000)
    print(f"PostgreSQL gate: {status} (passed={passed} failed={failed} "
          f"timed_out={timed_out} elapsed_ms={elapsed})", file=output)
    return 143 if cancelled else 124 if timed_out else 1 if failed else 0


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--require-pg16", action="store_true")
    parser.add_argument("--check-host", action="store_true")
    parser.add_argument("--test", choices=TESTS, help="Run exactly one native regression")
    parser.add_argument("--list", action="store_true", help="List native file selectors")
    args = parser.parse_args(arguments)
    if args.list:
        print("\n".join(TESTS))
        return 0
    tools = pg16_tools(os.environ)
    if tools is None:
        required = (args.require_pg16 or args.check_host
                    or os.environ.get("CI", "").lower() == "true"
                    or os.environ.get("GITHUB_ACTIONS", "").lower() == "true")
        print(f"PostgreSQL gate: {'FAIL' if required else 'SKIP'} (reason=pg16_tools_unavailable)")
        return 1 if required else 0
    if args.check_host:
        print("PostgreSQL host: PASS (server=16 client=16 initdb=16 pg_ctl=16)")
        return 0
    cancel = Cancellation()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, cancel)
    summary = None
    if (args.require_pg16 and not args.test and sys.platform == "linux"
            and os.environ.get("GITHUB_ACTIONS") == "true"):
        summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        def record_context(summary, identity, started):
            try:
                # Load source off the command thread, without a bytecode write.
                source = os.path.join(os.path.dirname(__file__), "native_ownership_receipt.py")
                namespace = {}
                with open(source, "rb") as stream:
                    exec(compile(stream.read(), source, "exec"), namespace)
                namespace["publish"]("pg-suite", summary, identity, started)
            except BaseException:
                # The detached diagnostic has no command verdict or stderr owner.
                pass

        try:
            from _thread import start_new_thread
            identity = tuple(os.environ.get(key) for key in
                             ("GITHUB_JOB", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT", "RUNNER_NAME"))
            start_new_thread(record_context, (summary, identity, time.monotonic()))
        except Cancelled:
            raise
        except Exception:
            # Dispatch remains authoritative when the diagnostic cannot start.
            pass
    cancel.active = True
    try:
        return run_suite(Path(__file__).resolve().parents[2], tools, os.environ, sys.stdout,
                         tests=(args.test,) if args.test else None, cancel=cancel)
    finally:
        cancel.active = False


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Cancelled:
        print("CANCELLED postgres reason=signal")
        sys.exit(143)
    except (OSError, subprocess.SubprocessError):
        # Exception messages and native SQL diagnostics can contain content.
        print("PostgreSQL gate: FAIL (reason=runner_error)")
        sys.exit(1)
