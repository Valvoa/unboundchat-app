# SPDX-License-Identifier: MIT
"""Direct Linux child ownership for the socket-only PostgreSQL checks.

Launch uses a one-way setup report. It grants no wait or signal authority
and carries no terminal workload verdict.
"""
from contextvars import ContextVar
import ctypes
import errno
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import threading
import time
import uuid

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import owned_process


JOURNAL_ENV = "UNBOUND_PG_STAGE1_JOURNAL"
DEADLINE_ENV = "UNBOUND_PG_STAGE1_DEADLINE"
JOURNAL_HEADER = b"pg-stage1\n"
STEP = 0.02
PG_SECONDS = 20

# Popen's destructor can arrange a later implicit wait. Keep unresolved
# handles alive through interpreter shutdown, without giving anyone a retry.
_held = set()


_FAILURE_DETAILS = {
    "wait_unavailable": "wait_observation",
    "competing_wait": "wait_observation",
    "wait_observation": "wait_observation",
    "wait_record": "wait_observation",
    "wait_status": "wait_observation",
    "changed_exit": "wait_observation",
    "proc_namespace": "proc_scan",
    "proc_visibility": "proc_scan",
    "group_scan": "proc_scan",
    "group_scan_deadline": "proc_scan",
    "group_unresolved": "proc_scan",
    "send_state": "signal_collect",
    "child_identity": "signal_collect",
    "changed_child_identity": "signal_collect",
    "delivery_deadline": "signal_collect",
    "delivery_failed": "signal_collect",
    "already_reaped": "signal_collect",
    "reap_deadline": "signal_collect",
    "reap_status": "signal_collect",
    "group_present_or_unknown": "post_reap_group",
    "launch_report": "launch_report",
    "launch_report_read": "launch_report",
    "refusal_status": "launch_report",
}

_PROC_ISSUES = {
    "proc_namespace": "namespace_rejected",
    "proc_visibility": "mount_rejected",
    "group_scan_deadline": "deadline",
    "group_unresolved": "unresolved",
}

_PROC_ERRNOS = {
    errno.ENOENT: "ENOENT",
    errno.ESRCH: "ESRCH",
    errno.EACCES: "EACCES",
    errno.EPERM: "EPERM",
}

_PROC_EXCEPTION_NAMES = {
    id(OSError): "OSError",
    id(FileNotFoundError): "FileNotFoundError",
    id(ProcessLookupError): "ProcessLookupError",
    id(PermissionError): "PermissionError",
    id(TimeoutError): "TimeoutError",
    id(RuntimeError): "RuntimeError",
    id(ValueError): "ValueError",
    id(TypeError): "TypeError",
    id(IndexError): "IndexError",
    id(UnicodeDecodeError): "UnicodeDecodeError",
}


class RunnerError(Exception):
    """The original authority or required evidence could not be established."""

    def __init__(self, reason):
        super().__init__(reason)
        self.detail = _FAILURE_DETAILS.get(reason) if type(reason) is str else None
        self.proc_issue = _PROC_ISSUES.get(reason) if type(reason) is str else None


def failure_detail(error, fallback="unknown"):
    # Only the ownership protocol's fixed categories reach runner output.
    if type(error) is RunnerError and error.detail is not None:
        return error.detail
    return fallback


class LaunchRefused(Exception):
    """The bootstrap or workload refused admission."""


class LaunchHandoffError(RunnerError):
    """A child was created and still belongs to the original caller."""

    def __init__(self, child):
        super().__init__("launch_handoff")
        self.child = child


def remaining(deadline):
    return max(0, deadline - time.monotonic())


def pause(deadline):
    time.sleep(min(STEP, remaining(deadline)))


def _ordinary_executable(fd):
    entry = os.fstat(fd)
    if not stat.S_ISREG(entry.st_mode) or entry.st_mode & (stat.S_ISUID | stat.S_ISGID):
        raise LaunchRefused("executable_mode")
    if os.pread(fd, 4, 0) != b"\x7fELF":
        raise LaunchRefused("executable_format")
    try:
        os.getxattr(fd, "security.capability")
    except OSError as error:
        if error.errno in (errno.ENODATA, errno.ENOTSUP):
            return
        raise
    raise LaunchRefused("executable_capability")


def _prctl(option, value):
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(option, value, 0, 0, 0) != 0:
        raise OSError(ctypes.get_errno(), "prctl")


def bind_parent(parent, death_signal):
    """Reset and unblock before arming in the single-threaded bootstrap."""
    restored = signal.valid_signals() - {signal.SIGKILL, signal.SIGSTOP}
    for sig in sorted(restored):
        signal.signal(sig, signal.SIG_DFL)
    signal.pthread_sigmask(signal.SIG_SETMASK, set())
    _prctl(38, 1)  # PR_SET_NO_NEW_PRIVS
    _prctl(1, death_signal)  # PR_SET_PDEATHSIG
    if os.getppid() != parent:
        raise LaunchRefused("parent_lost")


# Evaluated only by the re-execed CLI interpreter. Prepare the entry point
# before reporting positive workload admission, then restore script semantics.
_CLI_ENTRY = """
import os, sys, time
from types import ModuleType

channel = int(sys.argv[1])
deadline = float(sys.argv[2])
sys.argv = sys.argv[3:]
script = sys.argv[0]
try:
    with open(script, 'rb') as stream:
        code = compile(stream.read(), script, 'exec')
    if time.monotonic() >= deadline:
        raise TimeoutError()
    sys.path.insert(0, os.path.dirname(script))
    main = ModuleType('__main__')
    main.__file__ = script
    main.__package__ = None
    sys.modules['__main__'] = main
except Exception:
    os.write(channel, b'E')
    os._exit(126)
os.write(channel, b'C')
os.close(channel)
exec(code, main.__dict__)
"""


def bootstrap(kind, owner, death_signal, executable, channel, deadline, command):
    """Report refusal explicitly. EOF can mean death before exec."""
    phase = b"S"
    try:
        bind_parent(owner, death_signal)
        if not remaining(deadline):
            raise LaunchRefused("deadline")
        phase = b"E"
        _ordinary_executable(executable)
        # Native PG closes the report on exec. Its readiness is checked
        # independently. The re-execed CLI sends its own affirmative byte.
        os.set_inheritable(executable, False)
        os.set_inheritable(channel, kind == "cli")
        if kind == "cli":
            command = [command[0], "-I", "-B", "-c", _CLI_ENTRY,
                       str(channel), str(deadline), *command[1:]]
        os.execve(executable, command, os.environ)
    except (OSError, LaunchRefused):
        os.write(channel, phase)
        return 125 if phase == b"S" else 126
    raise RunnerError("exec_returned")


def launch(kind, command, cwd, env, deadline, *, stdout, stderr):
    """Start from the long-lived main thread and bind exactly one direct waiter."""
    if (sys.platform != "linux" or threading.current_thread() is not threading.main_thread()
            or signal.getsignal(signal.SIGCHLD) != signal.SIG_DFL):
        raise LaunchRefused("wait_owner")
    if not remaining(deadline):
        raise LaunchRefused("deadline")
    parent = os.getpid()
    death_signal = signal.SIGKILL if kind == "cli" else signal.SIGINT
    python = os.open("/proc/self/exe", os.O_RDONLY)
    target = reader = writer = owner = None
    try:
        _ordinary_executable(python)
        target = os.dup(python) if kind == "cli" else os.open(command[0], os.O_RDONLY)
        _ordinary_executable(target)
        pinned = os.fstat(target)
        reader, writer = os.pipe()
        os.set_blocking(reader, False)
        child = subprocess.Popen(
            [sys.executable, "-I", "-S", "-B", str(Path(__file__).resolve()),
             kind, str(parent), str(int(death_signal)), str(python), str(target), str(writer),
             str(deadline), *command],
            executable=f"/proc/self/fd/{python}", pass_fds=(python, target, writer),
            cwd=cwd, env=env, start_new_session=True, stdout=stdout, stderr=stderr,
        )
        _held.add(child)
        owner = Child(child, reader, parent, (pinned.st_dev, pinned.st_ino))
        reader = None
    finally:
        close_error = None
        for fd in (writer, reader, target, python):
            if fd is not None:
                try:
                    os.close(fd)
                except OSError as error:
                    close_error = close_error or error
        if close_error is not None and owner is not None:
            raise LaunchHandoffError(owner) from close_error
    return owner


class Child:
    def __init__(self, process, channel, parent, executable):
        self.process = process
        self.channel = channel
        self.parent = parent
        self.executable = executable
        self.pid = process.pid
        self.status = None
        self.report = None
        self.reaped = False
        self.refused = False
        self.wait_lost = False
        self.identity = None
        self.sent = set()
        self.failure_detail = None
        self.proc_diagnostic = None
        if type(self.pid) is not int or self.pid <= 1:
            raise RunnerError("child_handle")

    def close_report(self):
        if self.channel is not None:
            channel, self.channel = self.channel, None
            try:
                os.close(channel)
            except OSError:
                self.refused = True
                self.failure_detail = self.failure_detail or "close_report"
                raise

    def launch_report(self):
        if self.channel is not None:
            try:
                payload = os.read(self.channel, 2)
            except BlockingIOError:
                return None
            except OSError as error:
                self.refused = True
                raise RunnerError("launch_report_read") from error
            if payload not in (b"", b"S", b"E", b"C"):
                self.refused = True
                self.failure_detail = self.failure_detail or "launch_report"
                try:
                    self.close_report()
                except OSError as error:
                    raise RunnerError("launch_report") from error
                self.deny("launch_report")
            self.report = payload
            self.close_report()
        return self.report

    def deny(self, reason):
        self.refused = True
        raise RunnerError(reason)

    def lose_wait(self, reason):
        self.wait_lost = True
        self.deny(reason)

    def observe(self):
        """Strict form of the PR A WNOWAIT read, retaining signed status."""
        if self.reaped or self.wait_lost:
            self.deny("wait_unavailable")
        if self.process.returncode is not None:
            self.lose_wait("competing_wait")
        try:
            event = os.waitid(os.P_PID, self.pid, os.WEXITED | os.WNOWAIT | os.WNOHANG)
        except OSError as error:
            self.refused = True
            self.wait_lost = True
            raise RunnerError("wait_observation") from error
        if event is None and self.status is None:
            return None
        value = getattr(event, "si_status", None)
        code = getattr(event, "si_code", None)
        if getattr(event, "si_pid", None) != self.pid or type(value) is not int or type(code) is not int:
            self.lose_wait("wait_record")
        if code == os.CLD_EXITED and 0 <= value <= 255:
            status = value
        elif code in (os.CLD_KILLED, os.CLD_DUMPED) and 0 < value < signal.NSIG:
            status = -value
        else:
            self.lose_wait("wait_status")
        if self.status is not None and status != self.status:
            self.lose_wait("changed_exit")
        self.status = status
        return status

    def send(self, requested, deadline, *, group):
        """A boot-created session and original unreaped child are the address."""
        if self.refused or self.reaped or requested in self.sent:
            self.deny("send_state")
        self.observe()
        current = owned_process.identity(self.pid)
        if current is None or current[:3] != (self.parent, self.pid, self.pid):
            self.deny("child_identity")
        if self.identity is not None and current[:4] != self.identity:
            self.deny("changed_child_identity")
        self.identity = current[:4]
        if self.status is not None and not group:
            return
        if not remaining(deadline):
            self.deny("delivery_deadline")
        self.sent.add(requested)
        try:
            (os.killpg if group else os.kill)(self.pid, requested)
        except ProcessLookupError:
            # Delivery may race exit. Recheck the original wait relation.
            self.observe()
        except OSError as error:
            self.refused = True
            raise RunnerError("delivery_failed") from error

    def collect(self, deadline):
        """End all delivery before the sole consuming wait."""
        if self.reaped:
            self.deny("already_reaped")
        self.refused = True
        while remaining(deadline):
            if self.observe() is not None and remaining(deadline):
                break
            pause(deadline)
        else:
            raise RunnerError("reap_deadline")
        self.reaped = True
        if not owned_process.reap_child(self.process, self.status):
            raise RunnerError("reap_status")
        _held.discard(self.process)
        return self.status


def _check_group_scan_deadline(deadline):
    if not remaining(deadline):
        raise RunnerError("group_scan_deadline")


class _ProcOperation:
    def __init__(self, sample, name):
        self.sample = sample
        self.name = name

    def __enter__(self):
        pass

    def __exit__(self, exc_type, error, traceback):
        if exc_type is not None and issubclass(exc_type, Exception):
            self.sample.failure = (error, self.name)


class _ProcSample:
    def __init__(self):
        self.failure = None
        self.deadline_prior = None

    def at(self, operation):
        return _ProcOperation(self, operation)

    def operation(self, error):
        if self.failure is not None and error is self.failure[0]:
            return self.failure[1]
        return "scan"


# Keep the diagnostics separate from the group scan's return value.
_proc_sample = ContextVar("proc_sample", default=None)


def _proc_errno(error):
    if issubclass(type(error), OSError):
        value = OSError.errno.__get__(error)
        if type(value) is int:
            return _PROC_ERRNOS.get(value)
    return None


def _proc_diagnostic(error, sample):
    issue = error.proc_issue if type(error) is RunnerError else None
    if type(issue) is not str or issue not in _PROC_ISSUES.values():
        issue = None
    cause = BaseException.__cause__.__get__(error)
    observed = cause if sample.operation(cause) != "scan" else error
    operation = sample.operation(observed)
    code = _proc_errno(observed)
    if issue == "mount_rejected" and cause is not None:
        issue = "mount_unreadable"
        observed = cause
        code = _proc_errno(cause)
    if issue is None:
        if code in ("EACCES", "EPERM"):
            issue = "permission"
        elif operation == "stat_parse" and issubclass(type(observed), (ValueError, IndexError)):
            issue = "malformed_stat"
        elif operation in ("list_open", "list_next"):
            issue = "listing"
        elif operation == "proc_open" and issubclass(type(observed), OSError):
            issue = "mount_unreadable"
        else:
            issue = "exception"
    fields = [f"proc_issue={issue}"]
    if operation != "scan":
        fields.append(f"proc_op={operation}")
    if code is not None and issue != "exception":
        fields.append(f"proc_errno={code}")
    if issue == "exception" or (issue in ("listing", "mount_unreadable") and code is None):
        fields.append(f"proc_exception={_PROC_EXCEPTION_NAMES.get(id(type(observed)), 'Exception')}")
    if issue == "deadline" and sample.deadline_prior is not None:
        operation, code = sample.deadline_prior
        fields.append(f"proc_prior_op={operation}")
        fields.append(f"proc_prior_errno={code}")
    return " ".join(fields)


def _require_proc_visibility(proc_fd, opener, deadline):
    # Covered mounts can also be listed at /proc. Only the open directory's
    # kernel mount ID identifies the view that will be scanned.
    mount_id = None
    selected = None
    try:
        with open(f"self/fdinfo/{proc_fd}", encoding="ascii", opener=opener) as info:
            for line in info:
                _check_group_scan_deadline(deadline)
                if re.match(r"\s*mnt_id\b", line):
                    match = re.fullmatch(r"mnt_id:[ \t]+([1-9][0-9]*)\n", line)
                    if mount_id is not None or not match:
                        raise RunnerError("proc_visibility")
                    mount_id = match[1]
        _check_group_scan_deadline(deadline)
        if mount_id is None:
            raise RunnerError("proc_visibility")
        with open("self/mountinfo", encoding="ascii", opener=opener) as mounts:
            for line in mounts:
                _check_group_scan_deadline(deadline)
                fields = line.split()
                if not fields or not re.fullmatch(r"[1-9][0-9]*", fields[0]):
                    raise RunnerError("proc_visibility")
                if fields[0] == mount_id:
                    if selected is not None or not line.endswith("\n"):
                        raise RunnerError("proc_visibility")
                    selected = fields
    except (OSError, UnicodeError) as error:
        raise RunnerError("proc_visibility") from error
    _check_group_scan_deadline(deadline)
    if (selected is None or len(selected) < 10
            or not re.fullmatch(r"[1-9][0-9]*", selected[1])
            or not re.fullmatch(r"[0-9]+:[0-9]+", selected[2])
            or selected[3:5] != ["/", "/proc"]
            or selected[-4:-2] != ["-", "proc"]
            or any(not re.fullmatch(r"[a-zA-Z][a-zA-Z0-9_-]*(?::[^\s]+)?", tag)
                   for tag in selected[6:-4])):
        raise RunnerError("proc_visibility")
    for options in (selected[5], selected[-1]):
        mode, *flags = options.split(",")
        if mode not in ("ro", "rw"):
            raise RunnerError("proc_visibility")
        for option in flags:
            key = option.partition("=")[0]
            if (not key or key == "subset"
                    or (key == "hidepid" and option not in ("hidepid=off", "hidepid=0"))):
                raise RunnerError("proc_visibility")


def _proc_entries(entries, sample):
    with sample.at("list_next"):
        for entry in entries:
            yield entry


def group_members(pid, deadline):
    """Veto-only view. Skip listed tasks that exit during stat open or read."""
    sample = _proc_sample.get() or _ProcSample()

    def disappearance(error):
        code = _proc_errno(error)
        if code not in ("ENOENT", "ESRCH"):
            return None
        operation = sample.operation(error)
        sample.failure = None
        return operation, code

    _check_group_scan_deadline(deadline)
    with sample.at("proc_open"):
        proc_fd = os.open("/proc", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        def open_relative(path, flags):
            return os.open(path, flags, dir_fd=proc_fd)

        _check_group_scan_deadline(deadline)
        with sample.at("namespace_read"):
            namespace = os.readlink("self", dir_fd=proc_fd)
        if namespace != str(os.getpid()):
            raise RunnerError("proc_namespace")
        _check_group_scan_deadline(deadline)
        _require_proc_visibility(proc_fd, open_relative, deadline)
        _check_group_scan_deadline(deadline)
        with sample.at("list_open"):
            listing = os.scandir(proc_fd)
        with listing as entries:
            for entry in _proc_entries(entries, sample):
                _check_group_scan_deadline(deadline)
                if not entry.name.isdecimal() or int(entry.name) == pid:
                    continue
                missing = None
                try:
                    try:
                        with sample.at("stat_open"):
                            stat_file = open(f"{entry.name}/stat", "rb", opener=open_relative)
                    except OSError as error:
                        missing = disappearance(error)
                        if missing is None:
                            raise
                    else:
                        with stat_file as stream:
                            try:
                                with sample.at("stat_read"):
                                    record = stream.read()
                            except OSError as error:
                                missing = disappearance(error)
                                if missing is None:
                                    raise
                    sample.deadline_prior = missing
                    _check_group_scan_deadline(deadline)
                    if missing is not None:
                        # The stream has closed within budget. Visit the next entry.
                        sample.deadline_prior = None
                        continue
                    with sample.at("stat_parse"):
                        fields = record.rsplit(b")", 1)[1].split()
                        if len(fields) < 20:
                            raise ValueError()
                        if int(fields[2]) == pid:
                            return True
                except (ValueError, IndexError, OSError) as error:
                    raise RunnerError("group_scan") from error
        _check_group_scan_deadline(deadline)
        return False
    finally:
        with sample.at("proc_close"):
            os.close(proc_fd)


def group_absent(pid):
    """Kernel absence at the reading instant in this PID namespace."""
    try:
        os.getpriority(os.PRIO_PGRP, pid)
    except OSError as error:
        return error.errno == errno.ESRCH
    return False


def retire_group(child, deadline, grace, *, withdraw):
    """Allow one TERM and one escalation, independently of cached zero."""
    def scan(deadline):
        sample = _ProcSample()
        token = _proc_sample.set(sample)
        try:
            return group_members(child.pid, deadline)
        except Exception as error:
            child.failure_detail = child.failure_detail or "proc_scan"
            child.proc_diagnostic = _proc_diagnostic(error, sample)
            raise
        finally:
            _proc_sample.reset(token)

    first = min(deadline, time.monotonic() + grace)
    try:
        if not child.refused:
            term = False
            members = None
            while remaining(first):
                status = child.observe()
                if child.launch_report() in (b"S", b"E"):
                    break
                members = scan(first) if status is not None else True
                if status is not None and members is False:
                    break
                if not term and ((status is None and withdraw) or (status is not None and members is True)):
                    child.send(signal.SIGTERM, first, group=True)
                    term = True
                pause(first)
            else:
                if child.launch_report() not in (b"S", b"E"):
                    if not term or members is not True or not remaining(deadline):
                        child.deny("group_unresolved")
                    child.send(signal.SIGKILL, deadline, group=True)
                    while remaining(deadline):
                        if child.observe() is not None and scan(deadline) is False:
                            break
                        pause(deadline)
                    else:
                        child.deny("group_unresolved")
    except Exception as error:
        child.refused = True
        child.failure_detail = child.failure_detail or failure_detail(error)
        if type(error) is RunnerError and error.proc_issue == "unresolved":
            child.proc_diagnostic = _proc_diagnostic(error, _ProcSample())
        # A failed observation is a delivery veto. Try only the original
        # wait when the remaining budget permits it.
        if not child.wait_lost:
            try:
                child.collect(min(deadline, time.monotonic() + grace))
            except Exception as reap_error:
                raise error from reap_error
        raise
    try:
        status = child.collect(min(deadline, time.monotonic() + grace))
    except Exception as error:
        child.failure_detail = child.failure_detail or failure_detail(error, "signal_collect")
        raise
    if not group_absent(child.pid):
        raise RunnerError("group_present_or_unknown")
    return status


def _append(path, event):
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW)
    with os.fdopen(fd, "wb", buffering=0) as stream:
        line = json.dumps(event, ensure_ascii=True).encode("ascii") + b"\n"
        if stream.write(line) != len(line):
            raise RunnerError("short_journal_write")
        os.fsync(stream.fileno())


class FixtureRecord:
    """Append-only evidence under the real suite scratch, before mkdtemp."""
    def __init__(self):
        journal = os.environ.get(JOURNAL_ENV)
        self.journal = Path(journal) if journal else None
        self.token = uuid.uuid4().hex if journal else None
        self.bound = False
        self._write("pending")

    def _write(self, phase, *details):
        if self.journal is not None:
            _append(self.journal, [self.token, phase, *details])

    def bind(self, root, data):
        if self.journal is not None:
            self._write("paths", str(root.resolve(strict=True)), str(data.resolve()))
        self.bound = True

    def finish(self, status):
        self._write("removed", status)


def _records_settled(journal, inode, deadline):
    fd = os.open(journal, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as stream:
        st = os.fstat(stream.fileno())
        if (st.st_dev, st.st_ino) != inode or stream.readline() != JOURNAL_HEADER:
            return False
        records = {}
        for line in stream:
            if not remaining(deadline) or not line.endswith(b"\n"):
                return False
            token, phase, *details = json.loads(line)
            previous = records.get(token)
            if phase == "pending" and previous is None and not details:
                records[token] = ("pending",)
            elif phase == "paths" and previous == ("pending",) and len(details) == 2:
                paths = tuple(Path(value) for value in details)
                if not all(path.is_absolute() for path in paths):
                    return False
                records[token] = ("paths", *paths)
            elif (phase == "removed" and previous and previous[0] == "paths"
                  and len(details) == 1
                  and (details[0] is None or type(details[0]) is int)):
                records[token] = ("removed", *previous[1:])
            else:
                return False
        if not all(remaining(deadline) and record[0] == "removed"
                   and all(_absent(path) for path in record[1:]) for record in records.values()):
            return False
        os.fsync(stream.fileno())
        return bool(remaining(deadline))


def _absent(path):
    try:
        path.lstat()
    except FileNotFoundError:
        return True
    return False


def _scan_clean(directory, deadline, *, parent=None):
    if not remaining(deadline):
        return False
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
    try:
        with os.scandir(fd) as entries:
            for entry in entries:
                if not remaining(deadline) or entry.name in ("data", "postmaster.pid"):
                    return False
                mode = entry.stat(follow_symlinks=False).st_mode
                if stat.S_ISLNK(mode):
                    return False
                if stat.S_ISDIR(mode) and not _scan_clean(entry.name, deadline, parent=fd):
                    return False
        return os.path.samestat(os.fstat(fd), os.stat(directory, dir_fd=parent, follow_symlinks=False))
    finally:
        os.close(fd)


def recover(directory, journal, inode, deadline):
    """Wait only for evidence. Data and marker observations never select a send."""
    while remaining(deadline):
        try:
            if (_records_settled(journal, inode, deadline)
                    and _scan_clean(directory, deadline) and remaining(deadline)):
                st = journal.lstat()
                return (st.st_dev, st.st_ino) == inode
        except (OSError, TypeError, ValueError):
            return False
        pause(deadline)
    return False


class Postgres:
    """F1/F2 custody of the original foreground postmaster."""
    def __init__(self, record):
        self.record = record
        self.launch_uncertain = False
        self.child = None
        self.closed = False
        self.ready = False
        self.close_deadline = None
        self.close_fault = None

    def _limit(self, seconds):
        outer = os.environ.get(DEADLINE_ENV)
        local = time.monotonic() + seconds
        return local if outer is None else min(local, float(outer))

    def command_timeout(self, seconds):
        limit = remaining(self._limit(seconds)) if DEADLINE_ENV in os.environ else seconds
        if not limit:
            raise LaunchRefused("postgres_command_deadline")
        return limit

    def _ready(self, data, socket):
        # The private data/socket path and PID in PostgreSQL's native status
        # are veto-only. Compare the executing inode and confirm it is live.
        try:
            marker = data / "postmaster.pid"
            if not stat.S_ISREG(marker.lstat().st_mode):
                return False
            lines = marker.read_text().splitlines()
            if (len(lines) < 8 or lines[0] != str(self.child.pid)
                    or Path(lines[1]).resolve() != data.resolve()
                    or not lines[4] or (data / lines[4]).resolve() != socket.resolve()
                    or lines[5] or lines[7].strip() != "ready"
                    or not lines[3].isdigit()):
                return False
            sock = socket / (".s.PGSQL." + lines[3])
            native = os.stat(f"/proc/{self.child.pid}/exe")
            return (stat.S_ISSOCK(sock.lstat().st_mode)
                    and (native.st_dev, native.st_ino) == self.child.executable
                    and self.child.observe() is None)
        except FileNotFoundError:
            return False

    def start(self, pg_bin, root, data, socket):
        deadline = self._limit(PG_SECONDS)
        try:
            server_data = data.resolve(strict=True)
            server_socket = socket.resolve(strict=True)
            if not (server_data.is_dir() and server_socket.is_dir()
                    and server_data.parent == server_socket.parent and server_data != server_socket):
                raise LaunchRefused("postgres_paths")
        except OSError as error:
            raise LaunchRefused("postgres_paths") from error
        # PostgreSQL changes to PGDATA before binding. Use a short socket path
        # from there so the server can also unlink it after the runner alias dies.
        socket_setting = f"../{server_socket.name}"
        command = [str(pg_bin / "postgres"), "-D", str(server_data),
                   "-c", "listen_addresses=", "-c", f"unix_socket_directories={socket_setting}",
                   "-c", "shared_buffers=64MB"]
        with (root / "start.log").open("w") as start, (root / "server.log").open("w") as server:
            self.launch_uncertain = True
            try:
                self.child = launch("postgres", command, None, os.environ, deadline,
                                    stdout=server, stderr=subprocess.STDOUT)
            except LaunchHandoffError as error:
                self.child = error.child
                raise
            except (OSError, LaunchRefused):
                self.launch_uncertain = False
                raise
            self.launch_uncertain = False
            while remaining(deadline):
                report = self.child.launch_report()
                if report in (b"S", b"E"):
                    reason = "postgres_setup" if report == b"S" else "postgres_exec"
                    start.write(reason + "\n")
                    raise LaunchRefused(reason)
                if report == b"C":
                    self.child.deny("postgres_report")
                if self.child.observe() is not None:
                    raise LaunchRefused("postgres_exit")
                if report == b"" and self._ready(server_data, server_socket) and remaining(deadline):
                    self.ready = True
                    start.write("ready\n")
                    return
                pause(deadline)
            raise LaunchRefused("postgres_start_deadline")

    def close(self, root, data, keep):
        if self.closed:
            return
        if self.close_deadline is None:
            self.close_deadline = self._limit(PG_SECONDS)
        child = self.child
        if child is not None:
            if child.wait_lost:
                self.close_fault = self.close_fault or "postgres_close_unresolved"
            elif not child.reaped:
                self._stop(root, child)
        if self.close_fault is not None:
            raise RunnerError(self.close_fault)
        if self.launch_uncertain:
            raise RunnerError("postgres_close_unresolved")
        try:
            self._dispose(root, data, keep)
        except BaseException as error:
            self.close_fault = str(error) if isinstance(error, RunnerError) else "postgres_disposition"
            raise
        self.closed = True

    def _stop(self, root, child):
        deadline = self.close_deadline
        if not remaining(deadline):
            self.close_fault = self.close_fault or "reap_deadline"
            return
        stop = None
        interrupted = None
        try:
            stop = (root / "stop.log").open("w")
        except BaseException as error:
            self.close_fault = self.close_fault or "postgres_stop_log"
            if not isinstance(error, Exception):
                interrupted = error
        try:
            status = self._stop_child(child, deadline)
            report = child.launch_report()
            if report in (b"S", b"E"):
                if status != (125 if report == b"S" else 126):
                    raise RunnerError("postgres_refusal_status")
            elif status != 0 or not self.ready:
                raise RunnerError("postgres_stop_status")
        except BaseException as error:
            if self.close_fault is not None:
                raise RunnerError(self.close_fault) from error
            self.close_fault = str(error) if isinstance(error, RunnerError) else "postgres_stop"
            raise
        finally:
            try:
                if stop is not None:
                    with stop:
                        if child.status is not None:
                            stop.write(f"exit_status={child.status}\n")
            except BaseException as error:
                self.close_fault = self.close_fault or "postgres_stop_log"
                if interrupted is None and not isinstance(error, Exception):
                    interrupted = error
            try:
                if child.reaped or child.wait_lost:
                    child.close_report()
            except OSError:
                self.close_fault = self.close_fault or "postgres_stop"
        if interrupted is not None:
            raise interrupted

    @staticmethod
    def _stop_child(child, deadline):
        try:
            if (not child.refused and remaining(deadline) and child.observe() is None
                    and child.launch_report() not in (b"S", b"E")
                    and signal.SIGINT not in child.sent and remaining(deadline)):
                child.send(signal.SIGINT, deadline, group=False)
        except BaseException as error:
            child.refused = True
            if not child.wait_lost:
                try:
                    child.collect(deadline)
                except BaseException as reap_error:
                    raise error from reap_error
            raise
        return child.collect(deadline)

    def _dispose(self, root, data, keep):
        if not self.record.bound:
            self.record.bind(root, data)
        if not _absent(data / "postmaster.pid"):
            raise RunnerError("postgres_remaining_marker")
        if keep:
            print("Synthetic fixture logs retained", root)
        else:
            shutil.rmtree(root)
            if not (_absent(root) and _absent(data)):
                raise RunnerError("postgres_remaining_data")
            self.record.finish(self.child.status if self.child is not None else None)


if __name__ == "__main__":
    kind, parent, death_signal, interpreter, target, writer, deadline, *command = sys.argv[1:]
    os.close(int(interpreter))
    sys.exit(bootstrap(kind, int(parent), int(death_signal), int(target),
                       int(writer), float(deadline), command))
