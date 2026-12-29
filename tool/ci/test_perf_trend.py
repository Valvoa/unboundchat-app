# SPDX-License-Identifier: MIT
"""Offline trend contracts, including bounded sleeping process-tree probes."""
import contextlib
import ctypes
import io
import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
import time
import traceback
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import perf_trend as trend


class OwnedChild:
    """The command-facing view of a child registered with the fixture."""

    def __init__(self, process, close_channel, cleanup_timeout, stderr_capture):
        self._process = process
        self.close_channel = close_channel
        self.cleanup_timeout = cleanup_timeout
        self.stderr_capture = stderr_capture
        self.retirement_started = False
        self.pid = process.pid
        self.output = None
        self.sent = []

    @property
    def returncode(self):
        return self._process.returncode

    def poll(self):
        return self._process.poll()

    def communicate(self, *, timeout):
        if self.output is None:
            out, err = self._process.communicate(timeout=timeout)
            self.output = (out, err if self.stderr_capture is None else self.captured_stderr())
        return self.output

    def captured_stderr(self):
        fd = self.stderr_capture.fileno()
        # Read independently of the verifier's write offset, even on drain timeout.
        return os.pread(fd, os.fstat(fd).st_size, 0).decode(errors='replace')

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        # The owner drains and reaps even if the command fails before waiting.
        return False


class ProcessOwner:
    """Synchronous owner of all local Popen operations and signal traps."""

    def __init__(self):
        self._popen = subprocess.Popen
        self._send_pid = getattr(os, 'kill', None)
        self._close_fd = os.close
        self.children = []
        self.group = None
        self.group_requests = []
        self.raw_requests = []
        self.scanner = None
        self.tokens = {}

    def launch(self, *args, close_channel=None, cleanup_timeout=None, stderr_capture=None, **kwargs):
        if cleanup_timeout is None:
            cleanup_timeout = trend.TERM_GRACE_SECONDS
        if stderr_capture is not None:
            kwargs['stderr'] = stderr_capture
        child = OwnedChild(
            self._popen(*args, **kwargs), close_channel, cleanup_timeout, stderr_capture)
        self.children.append(child)
        return child

    def launch_command(self, *args, **kwargs):
        child = self.launch(*args, **kwargs)
        self.group = child
        return child

    def send(self, child, sig):
        if child not in self.children:
            raise AssertionError('unregistered child')
        if child.poll() is not None:
            raise ProcessLookupError(child.pid)
        if os.name == 'posix':
            # Signal only child._process, the owned Popen captured in launch().
            self._send_pid(child._process.pid, sig)
        else:
            # child._process owns the native process handle captured in launch().
            child._process.kill()
        child.sent.append(sig)

    def raw(self, operation, *args, **kwargs):
        self.raw_requests.append((operation, args, kwargs))
        raise AssertionError(f'unexpected {operation} request')

    def group_signal(self, pid, sig):
        self.group_requests.append((pid, sig))
        child = self.group
        if child is None or pid != child.pid or sig not in (signal.SIGTERM, signal.SIGKILL):
            self.raw('killpg', pid, sig)
        if isinstance(child, VerifierRoot):
            child.request_signal(sig)
        else:
            self.send(child, sig)

    def open_token(self, pid, *args, **kwargs):
        scanner = self.scanner
        if scanner is None or pid != scanner.candidate.pid or args or kwargs:
            self.raw('pidfd_open', pid, *args, **kwargs)
        token = -1000 - len(self.tokens)
        self.tokens[token] = scanner
        scanner.events.append(('open', pid))
        return token

    def send_token(self, token, sig, *args, **kwargs):
        scanner = self.tokens.get(token)
        if scanner is None or scanner is not self.scanner or sig != signal.SIGKILL or args or kwargs:
            self.raw('pidfd_send_signal', token, sig, *args, **kwargs)
        scanner.events.append(('kill', sig))
        scanner.dispatch()

    def close_fd(self, fd):
        if fd not in self.tokens:
            return self._close_fd(fd)
        scanner = self.tokens[fd]
        if scanner is None:
            self.raw('close', fd)
        self.tokens[fd] = None
        scanner.events.append(('close', scanner.candidate.pid))

    @contextlib.contextmanager
    def launch_scope(self):
        first = len(self.children)
        with contextlib.ExitStack() as cleanup:
            try:
                yield
            finally:
                for child in self.children[first:]:
                    cleanup.callback(self.retire, child)

    def retire(self, child):
        if child.output is not None or child.retirement_started:
            return
        if child.close_channel is not None:
            child.retirement_started = True
            child.close_channel()
            try:
                child.communicate(timeout=child.cleanup_timeout)
                return
            except subprocess.TimeoutExpired:
                pass  # The verifier did not exit on EOF. Retire its own handle.
        with contextlib.suppress(ProcessLookupError):
            self.send(child, getattr(signal, 'SIGKILL', signal.SIGTERM))
        try:
            child.communicate(timeout=child.cleanup_timeout)
        except subprocess.TimeoutExpired as failure:
            if child.stderr_capture is None:
                raise
            raise AssertionError(
                f'verifier final drain timed out: {failure}\n{child.captured_stderr()}') from failure


@contextlib.contextmanager
def owned_processes(launch_command=None):
    owner = ProcessOwner()
    with contextlib.ExitStack() as stack:
        stack.enter_context(patch.object(os, 'kill', lambda *a, **kw: owner.raw('kill', *a, **kw),
                                         create=True))
        stack.enter_context(patch.object(os, 'killpg', owner.group_signal, create=True))
        stack.enter_context(patch.object(os, 'pidfd_open', owner.open_token, create=True))
        stack.enter_context(patch.object(signal, 'pidfd_send_signal', owner.send_token, create=True))
        stack.enter_context(patch.object(os, 'close', owner.close_fd))
        stack.enter_context(owner.launch_scope())
        launch = owner.launch_command if launch_command is None else launch_command(owner)
        stack.enter_context(patch.object(subprocess, 'Popen', launch))
        yield owner


COOPERATIVE = """import os, pathlib, signal, sys, time
def close(*args):
    pathlib.Path(sys.argv[2]).write_text('closed')
    sys.exit(0)
signal.signal(signal.SIGTERM, close)
if len(sys.argv) > 3:
    print(os.environ['PERF_TREND_RUN'], flush=True)
pathlib.Path(sys.argv[1]).touch()
time.sleep(30)
"""

STUBBORN = """import os, pathlib, signal, socket, sys
signal.signal(signal.SIGTERM, signal.SIG_IGN)
with socket.socket(fileno=int(sys.argv[2])) as lifeline:
    lifeline.settimeout(30)
    pathlib.Path(sys.argv[1]).write_text(str(os.getpid()))
    lifeline.sendall(b'ready')
    if lifeline.recv(16) == b'ack':
        try:
            lifeline.recv(16)
        except TimeoutError:
            pass
"""


def ready_command(owner, ready):
    def launch(*args, **kwargs):
        child = owner.launch_command(*args, **kwargs)
        deadline = time.monotonic() + trend.SURVIVOR_CLEANUP_SECONDS
        while not ready.exists():
            if child.poll() is not None or time.monotonic() >= deadline:
                raise AssertionError('command did not become ready')
            time.sleep(.01)
        return child
    return launch


def scan_after_exit(test, owner, original_scan, marker, deadline):
    child = owner.group
    test.assertEqual(child.returncode, 0)
    test.assertIsNotNone(child.output)
    test.assertEqual(child.sent, [signal.SIGTERM])
    test.assertEqual(owner.group_requests, [
        (child.pid, signal.SIGTERM), (child.pid, signal.SIGKILL)])
    if sys.platform != 'linux':
        return original_scan(marker, deadline)
    with patch.object(trend, 'Path', side_effect=lambda path: (
            SimpleNamespace(iterdir=lambda: iter(())) if path == '/proc' else Path(path))):
        return original_scan(marker, deadline)


class ScanCandidate:
    def __init__(self, scanner, pid):
        self.scanner = scanner
        self.pid = pid
        self.name = str(pid)
        self.path = Path('/proc') / self.name

    def stat(self):
        self.scanner.events.append(('uid', self.pid))
        return self.path.stat()

    def __truediv__(self, name):
        if name != 'environ':
            raise AssertionError(name)
        return self

    def read_bytes(self):
        self.scanner.events.append(('marker', self.pid))
        return (self.path / 'environ').read_bytes()


class ScanView:
    def __init__(self, pid, dispatch):
        self.candidate = ScanCandidate(self, pid)
        self.dispatch = dispatch
        self.events = []
        self.retired = False

    def path(self, name):
        if name != '/proc':
            return Path(name)
        return self

    def iterdir(self):
        if not self.retired:
            yield self.candidate

    def assert_order(self, test, repeats=False):
        pid = self.candidate.pid
        scan = [('uid', pid), ('open', pid), ('marker', pid),
                ('kill', signal.SIGKILL), ('close', pid)]
        test.assertGreaterEqual(len(self.events), len(scan))
        test.assertEqual(self.events, scan * (len(self.events) // len(scan)))
        if not repeats:
            test.assertEqual(self.events, scan)


def send_frame(channel, value):
    channel.sendall(json.dumps(value).encode())


def receive_frame(channel):
    data = channel.recv(65536)
    return json.loads(data) if data else None


FIXTURE_MAIN = (
    'import runpy, sys; from pathlib import Path; '
    'sys.path.insert(0, str(Path(sys.argv[1]).parent)); '
    'runpy.run_path(sys.argv[1])[sys.argv[2]](*sys.argv[3:])')


def run_detached_root(marker, root_fd, child_fd):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    with socket.socket(fileno=int(root_fd)) as root_channel, owned_processes() as owner:
        with socket.socket(fileno=int(child_fd)) as inherited:
            child_marker = Path(marker).with_name('child')
            detached = owner.launch(
                [sys.executable, '-c', STUBBORN, str(child_marker), str(inherited.fileno())],
                pass_fds=(inherited.fileno(),), start_new_session=True,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        # Transfer reaping responsibility to the verifier. Keep the Popen
        # referenced and bypass its destructor so this root leaves it unreaped.
        try:
            Path(marker).write_text(str(os.getpid()))
            send_frame(root_channel, ['registered', detached.pid])
            root_channel.settimeout(30)
            root_channel.recv(16)
        except BaseException:
            traceback.print_exc()
            os._exit(1)
        os._exit(0)


def private_channel(lifelines, inherited):
    local, remote = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    lifelines.enter_context(local)
    inherited.enter_context(remote)
    local.settimeout(trend.SURVIVOR_CLEANUP_SECONDS)
    return local, remote.fileno()


def reap_adopted(statuses, deadline):
    """The verifier is the sole waiter once the root has been reaped."""
    while True:
        try:
            pid, status = os.waitpid(-1, os.WNOHANG)
        except ChildProcessError:
            return
        if pid:
            statuses[pid] = os.waitstatus_to_exitcode(status)
        else:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise AssertionError('adopted workloads did not retire')
            time.sleep(min(.01, remaining))


def verify_detached(fd, command_json):
    command = json.loads(command_json)
    root = detached_pid = None
    statuses = {}
    with socket.socket(fileno=int(fd)) as channel:
        # Subreaper status must precede the launch of the root, our direct child.
        signal.signal(signal.SIGCHLD, signal.SIG_DFL)
        libc = ctypes.CDLL(None, use_errno=True)
        set_child_subreaper = 36
        if libc.prctl(set_child_subreaper, 1, 0, 0, 0) != 0:
            raise OSError(ctypes.get_errno(), 'prctl(PR_SET_CHILD_SUBREAPER)')
        try:
            with owned_processes() as owner, contextlib.ExitStack() as lifelines:
                try:
                    with contextlib.ExitStack() as inherited:
                        root_channel, root_fd = private_channel(lifelines, inherited)
                        detached_channel, child_fd = private_channel(lifelines, inherited)
                        fds = (root_fd, child_fd)
                        root = owner.launch(
                            [*command, *map(str, fds)], pass_fds=fds, start_new_session=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                            cleanup_timeout=trend.SURVIVOR_CLEANUP_SECONDS)
                    _, detached_pid = require_frame(
                        receive_frame(root_channel), 'registered', int)
                    if detached_channel.recv(16) != b'ready':
                        raise AssertionError('detached child readiness frame missing')
                    detached_channel.sendall(b'ack')
                    send_frame(channel, ['ready', root.pid, detached_pid])
                    channel.settimeout(30)
                    while (request := receive_frame(channel)) is not None:
                        send_frame(channel, verifier_reply(
                            owner, root, detached_pid, detached_channel, statuses, request))
                finally:
                    # Close all workload lifelines before waiting on the root.
                    # The root and adopted reaps share one survivor grace.
                    cleanup_deadline = time.monotonic() + trend.SURVIVOR_CLEANUP_SECONDS
        finally:
            if root is not None:
                try:
                    if root.returncode is not None:
                        reap_adopted(statuses, cleanup_deadline)
                finally:
                    if root.output is not None and root.output[1]:
                        print(root.output[1], file=sys.stderr, end='')
                    print(json.dumps(
                        ['retired', root.returncode, statuses.get(detached_pid)]), flush=True)


def verifier_reply(owner, root, detached_pid, detached_channel, statuses, request):
    action, value = request
    if action == 'communicate':
        try:
            output = root.communicate(timeout=value)
        except subprocess.TimeoutExpired:
            return ['timeout']
        return ['output', root.returncode, output]
    if action == 'root-signal':
        if value not in (signal.SIGTERM, signal.SIGKILL):
            raise AssertionError(value)
        owner.send(root, value)
        if value == signal.SIGTERM:
            return ['sent']
        output = root.communicate(timeout=trend.SURVIVOR_CLEANUP_SECONDS)
        return ['output', root.returncode, output]
    if action != 'detached-release' or root.returncode != -signal.SIGKILL:
        raise AssertionError(request)
    # A missing subreaper makes this wait fail with ECHILD before release.
    if os.waitid(os.P_PID, detached_pid, os.WEXITED | os.WNOHANG | os.WNOWAIT) is not None:
        raise AssertionError('adopted detached child exited before dispatch')
    # EOF releases the child. The registered PID is used only for wait status.
    detached_channel.close()
    reap_adopted(statuses, value)
    return ['reaped', statuses[detached_pid]]


def require_frame(frame, kind, *fields):
    if (not isinstance(frame, list) or len(frame) != len(fields) + 1 or frame[0] != kind
            or any(type(value) is not field for value, field in zip(frame[1:], fields))):
        raise AssertionError(f'expected {kind} frame, received {frame!r}')
    return frame


class VerifierRoot:
    def __init__(self, verifier, command, root_pid, detached_pid):
        self.verifier = verifier
        self.command = command
        self.pid = root_pid
        self.detached_pid = detached_pid
        self.returncode = None
        self.output = None

    def communicate(self, *, timeout):
        if self.output is None:
            if self.verifier.request('communicate', timeout, timeout,
                                     'output', int, list, may_timeout=True) == ['timeout']:
                raise subprocess.TimeoutExpired(self.command, timeout)
        return self.output

    def request_signal(self, sig):
        allowance = trend.SURVIVOR_CLEANUP_SECONDS
        if sig == signal.SIGKILL:
            self.verifier.request('root-signal', sig, allowance, 'output', int, list)
        else:
            self.verifier.request('root-signal', sig, allowance, 'sent')

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


class DetachedVerifier:
    def __init__(self, owner, resources):
        self.owner = owner
        self.resources = resources

    def launch(self, command, *, stdout, stderr, text, start_new_session, env):
        with contextlib.ExitStack() as inherited:
            self.channel, fd = private_channel(self.resources, inherited)
            stderr_capture = self.resources.enter_context(tempfile.TemporaryFile())
            self.process = self.owner.launch(
                [sys.executable, '-c', FIXTURE_MAIN, str(Path(__file__).resolve()),
                 'verify_detached', str(fd), json.dumps(command)],
                pass_fds=(fd,), stdout=stdout, stderr_capture=stderr_capture, text=text, env=env,
                start_new_session=start_new_session, close_channel=self.channel.close)
        _, root_pid, detached_pid = self.exchange(
            None, time.monotonic() + trend.TERM_GRACE_SECONDS, 'ready', (int, int))
        self.root = VerifierRoot(self, command, root_pid, detached_pid)
        self.owner.group = self.root
        return self.root

    def request(self, action, value, allowance, kind, *fields, may_timeout=False):
        deadline = time.monotonic() + allowance + trend.SURVIVOR_CLEANUP_SECONDS
        return self.exchange([action, value], deadline,
                             kind, fields, may_timeout=may_timeout)

    def exchange(self, request, deadline, kind, fields, *, may_timeout=False):
        try:
            if request is not None:
                self.channel.settimeout(max(0, deadline - time.monotonic()))
                send_frame(self.channel, request)
            self.channel.settimeout(max(0, deadline - time.monotonic()))
            frame = receive_frame(self.channel)
            if may_timeout and frame == ['timeout']:
                return frame
            require_frame(frame, kind, *fields)
            if kind == 'output':
                _, returncode, output = frame
                if len(output) != 2 or any(not isinstance(stream, str) for stream in output):
                    raise AssertionError(f'invalid root output frame: {frame!r}')
                self.root.returncode, self.root.output = returncode, output
            return frame
        except (AssertionError, OSError, ValueError) as failure:
            try:
                self.owner.retire(self.process)
            except AssertionError as drain_failure:
                raise AssertionError(
                    f'verifier failed during {kind}: {failure}\n{drain_failure}') from drain_failure
            out, err = self.process.output
            raise AssertionError(
                f'verifier failed during {kind}: {failure}\n{err}{out}') from failure

    def finish(self, test):
        out, err = self.process.output
        test.assertEqual(self.process.poll(), 0, err or out)
        test.assertEqual(err, '')
        test.assertEqual(out.splitlines(), [json.dumps(
            ['retired', -signal.SIGKILL, 0])])


def report(day, value, valid=True):
    return {'date': day, 'valid': valid, 'cpu_model': 'cpu', 'host': 'host',
            'manifest_hash': 'hash', 'measurements': [
                {'id': 'bench', 'p95': value, 'max': value, 'valid': True,
                 'unit': 'ms', 'target': None}]}


class TrendTest(unittest.TestCase):
    @unittest.skipUnless(sys.platform == 'linux', 'requires Linux procfs')
    def test_timeout_dispatches_new_session_descendant_cleanup(self):
        with tempfile.TemporaryDirectory(dir='test/cross_stack') as scratch, owned_processes() as owner:
            self.exercise_detached(owner, Path(scratch).resolve())

    def exercise_detached(self, owner, path):
        started = time.monotonic()
        original_scan = trend.kill_survivors
        scan = None
        with contextlib.ExitStack() as resources:
            verifier = DetachedVerifier(owner, resources)

            def scan_detached(marker, deadline):
                nonlocal scan
                root = verifier.root
                self.assertEqual(root.returncode, -signal.SIGKILL)

                def dispatch():
                    reply = verifier.exchange(
                        ['detached-release', deadline], deadline, 'reaped', (int,))
                    self.assertEqual(reply, ['reaped', 0])
                    scan.retired = True

                scan = ScanView(root.detached_pid, dispatch)
                owner.scanner = scan
                with patch.object(trend, 'Path', side_effect=scan.path):
                    return original_scan(marker, deadline)

            with owner.launch_scope(), patch.object(subprocess, 'Popen', verifier.launch), patch.object(
                    trend, 'kill_survivors', side_effect=scan_detached):
                row = trend.measure({'id': 'tree', 'command': [
                    sys.executable, '-c', FIXTURE_MAIN, str(Path(__file__).resolve()),
                    'run_detached_root', str(path / 'parent')],
                    'parser': {'kind': 'wall_ms'}, 'repetitions': 0, 'timeout_seconds': 1})
            self.assertFalse(row['valid'])
            self.assertIn('timed out', row['runs'][0]['error'])
            self.assertEqual(row['runs'][0]['cleanup'], '1 survivors killed')
            scan.assert_order(self)
            self.assertTrue(all(value is None for value in owner.tokens.values()))
            self.assertEqual(owner.group_requests, [
                (verifier.root.pid, signal.SIGTERM), (verifier.root.pid, signal.SIGKILL)])
            self.assertEqual((path / 'parent').read_text(), str(verifier.root.pid))
            self.assertEqual((path / 'child').read_text(), str(verifier.root.detached_pid))
            self.assertFalse(owner.raw_requests)
            verifier.finish(self)
            self.assertLess(time.monotonic() - started, 6)

    def test_perf_failure_cleanup_refuses_forged_file_pid(self):
        class InjectedFailure(Exception):
            pass

        sentinel = InjectedFailure()
        with tempfile.TemporaryDirectory(dir='test/cross_stack') as scratch, owned_processes() as owner:
            path = Path(scratch).resolve()
            sleep = [sys.executable, '-c', 'import time; time.sleep(30)']
            witness = owner.launch(sleep)
            partial = None

            def fail_measure(spec):
                nonlocal partial
                parent_marker = Path(spec['command'][-1])
                partial = owner.launch(sleep)
                parent_marker.write_text(str(witness.pid))
                raise sentinel

            with patch.object(trend, 'measure', side_effect=fail_measure):
                with self.assertRaises(InjectedFailure) as caught:
                    self.exercise_detached(owner, path)
            self.assertIs(caught.exception, sentinel)
            self.assertEqual((path / 'parent').read_text(), str(witness.pid))
            stop_signal = getattr(signal, 'SIGKILL', signal.SIGTERM)
            self.assertEqual(partial.returncode, -stop_signal if os.name == 'posix' else 1)
            self.assertEqual(partial.sent, [stop_signal])
            self.assertIsNone(witness.poll())
            self.assertFalse(witness.sent)
            self.assertFalse(owner.raw_requests)
            self.assertFalse(owner.group_requests)
            self.assertFalse(owner.tokens)

    @unittest.skipUnless(sys.platform == 'linux', 'requires Linux procfs')
    def test_scan_refuses_matching_marker_on_live_witness(self):
        marker = 'fixture-witness'
        with tempfile.TemporaryDirectory(dir='test/cross_stack') as scratch, owned_processes() as owner:
            path = Path(scratch).resolve()
            witness = owner.launch(
                [sys.executable, '-c', 'import time; time.sleep(30)'],
                env=dict(os.environ, PERF_TREND_RUN=marker))

            def refuse():
                raise PermissionError('witness belongs to another command')

            scan = ScanView(witness.pid, refuse)
            owner.scanner = scan
            ready = path / 'ready'
            original_scan = trend.kill_survivors

            def scan_witness(marker, deadline):
                self.assertEqual(owner.group.returncode, 0)
                self.assertIsNotNone(owner.group.output)
                with patch.object(trend, 'Path', side_effect=scan.path):
                    return original_scan(marker, deadline)

            with patch.object(subprocess, 'Popen', ready_command(owner, ready)), patch.object(
                    trend.uuid, 'uuid4', return_value=SimpleNamespace(hex=marker)), patch.object(
                    trend, 'kill_survivors', side_effect=scan_witness):
                with self.assertRaisesRegex(TimeoutError, 'cleanup incomplete after killing 0 survivors'):
                    trend.run_command([sys.executable, '-c', COOPERATIVE,
                                       str(ready), str(path / 'closed')], 1)
            scan.assert_order(self, repeats=True)
            self.assertTrue(all(value is None for value in owner.tokens.values()))
            self.assertIsNone(witness.poll())
            self.assertFalse(witness.sent)
            self.assertFalse(owner.raw_requests)

    def test_timeout_allows_cooperative_cleanup(self):
        with tempfile.TemporaryDirectory(dir='test/cross_stack') as scratch:
            path = Path(scratch).resolve()
            ready = path / 'ready'
            closed = path / 'closed'
            original_scan = trend.kill_survivors
            with owned_processes(lambda owner: ready_command(owner, ready)) as owner:
                with patch.object(trend, 'kill_survivors', side_effect=lambda marker, deadline:
                                  scan_after_exit(self, owner, original_scan, marker, deadline)) as scan:
                    row = trend.measure({'id': 'cooperative', 'command': [sys.executable,
                        '-c', COOPERATIVE, str(ready), str(closed)], 'parser': {'kind': 'wall_ms'},
                        'repetitions': 0, 'timeout_seconds': 1})
                    scan.assert_called_once()
                self.assertEqual(owner.group.returncode, 0)
                self.assertEqual(closed.read_text(), 'closed')
                self.assertEqual(row['runs'][0]['cleanup'], '0 survivors killed')
                self.assertIn('timed out', row['runs'][0]['error'])
                self.assertFalse(row['valid'])
                self.assertFalse(owner.raw_requests)
                self.assertFalse(owner.tokens)

    def test_each_command_overrides_inherited_marker_with_unique_value(self):
        command = [sys.executable, '-c', "import os; print(os.environ['PERF_TREND_RUN'])"]
        with tempfile.TemporaryDirectory() as scratch, owned_processes() as owner, patch.dict(
                os.environ, {'PERF_TREND_RUN': 'outer-run'}):
            first = trend.run_command(command, 2)
            self.assertEqual(first.returncode, 0)
            if os.name == 'posix':
                ready = Path(scratch) / 'ready'
                closed = Path(scratch) / 'closed'
                original_scan = trend.kill_survivors

                with patch.object(subprocess, 'Popen', ready_command(owner, ready)), patch.object(
                        trend, 'kill_survivors', side_effect=lambda marker, deadline:
                        scan_after_exit(self, owner, original_scan, marker, deadline)) as scan:
                    with self.assertRaises(subprocess.TimeoutExpired) as timed_out:
                        trend.run_command([sys.executable, '-c', COOPERATIVE,
                                           str(ready), str(closed), 'print-marker'], 2)
                scan.assert_called_once()
                self.assertEqual(timed_out.exception.cleanup, '0 survivors killed')
                self.assertEqual(owner.group.returncode, 0)
                self.assertEqual(closed.read_text(), 'closed')
                second_marker, _ = owner.group.output
            else:
                second = trend.run_command(command, 2)
                self.assertEqual(second.returncode, 0)
                second_marker = second.stdout
            values = [first.stdout.strip(), second_marker.strip()]
            self.assertEqual(len(set(values + ['outer-run'])), 3)
            self.assertTrue(all(values))
            self.assertFalse(owner.raw_requests)
            self.assertFalse(owner.tokens)

    def test_cleanup_reserve_is_required_before_starting(self):
        spec = {'id': 'bench', 'repetitions': 1, 'timeout_seconds': 10}
        with patch.object(trend.time, 'monotonic', return_value=0), patch.object(
                trend, 'measure') as measure:
            rows = trend.measure_with_budget([spec], deadline=20)
        measure.assert_not_called()
        self.assertEqual(rows[0]['invalid_reason'], 'budget')

    def test_parsing(self):
        self.assertEqual(trend.parse_samples({'kind': 'wall_ms'}, '', 42), [42])
        self.assertEqual(trend.parse_samples(
            {'kind': 'regex', 'pattern': r'us=(\d+)', 'scale': .001},
            'us=1000 us=2000', 0), [1, 2])
        with self.assertRaises(ValueError):
            trend.parse_samples({'kind': 'regex', 'pattern': r'x=(\d+)'}, '', 0)

    def test_percentiles(self):
        values = list(range(1, 21))
        self.assertEqual(trend.percentile(values, .5), 10)
        self.assertEqual(trend.percentile(values, .95), 19)
        self.assertEqual(trend.percentile(values, 1), 20)

    def test_two_nights_uses_original_baseline(self):
        first = report('2026-11-01', 100)
        second = report('2026-11-02', 121)
        self.assertEqual(trend.compare(second, first), [])
        third = report('2026-11-03', 122)
        self.assertIn('two valid nights', trend.compare(third, second)[0])
        recovered = report('2026-11-03', 120)
        self.assertEqual(trend.compare(recovered, second), [])
        self.assertEqual(recovered['measurements'][0]['growth_streak'], 0)
        same_day = report('2026-11-02', 150)
        self.assertEqual(trend.compare(same_day, second), [])

    def test_invalid_host_and_samples_preserve_streak_and_targets(self):
        prior = report('2026-11-01', 100)
        prior['measurements'][0].update(growth_streak=1, baseline_p95=80)
        for invalid in ['host', 'sample', 'cpu', 'manifest']:
            current = report('2026-11-02', 200)
            current['measurements'][0]['target'] = 50
            if invalid == 'host':
                current['valid'] = False
            elif invalid == 'sample':
                current['measurements'][0]['valid'] = False
                current['measurements'][0].pop('max')
            elif invalid == 'cpu':
                current['cpu_model'] = 'new'
                current['valid'] = not trend.host_validity(0, 1, 'new', prior)
            else:
                current['manifest_hash'] = 'new'
                current['measurements'][0]['target'] = None
            self.assertEqual(trend.compare(current, prior), [])
            self.assertEqual(current['measurements'][0]['growth_streak'],
                             0 if invalid in ['cpu', 'manifest'] else 1)
        self.assertTrue(trend.host_validity(2, 1, 'cpu', prior))
        self.assertEqual(trend.host_validity(1, 1, 'cpu', prior), [])

    def chain(self, *runs):
        previous = None
        results = []
        for current in runs:
            warnings = trend.compare(current, previous)
            # Exercise the artifact boundary, not shared mutable Python objects.
            previous = json.loads(json.dumps(current))
            results.append(warnings)
        return results

    def test_same_date_rerun_keeps_pre_regression_baseline(self):
        first = report('2026-11-01', 100)
        second = report('2026-11-02', 121)
        rerun = report('2026-11-02', 122)
        third = report('2026-11-03', 123)
        warnings = self.chain(first, second, rerun, third)
        self.assertEqual(warnings[:3], [[], [], []])
        self.assertEqual(rerun['measurements'][0]['growth_streak'], 1)
        self.assertEqual(rerun['measurements'][0]['baseline_p95'], 100)
        self.assertIn('two valid nights', warnings[3][0])

    def test_lower_rerun_replaces_regression(self):
        rerun = report('2026-11-02', 90)
        third = report('2026-11-03', 110)
        warnings = self.chain(report('2026-11-01', 100),
                              report('2026-11-02', 121), rerun, third,
                              report('2026-11-04', 111))
        self.assertEqual(warnings[:4], [[], [], [], []])
        self.assertEqual(rerun['measurements'][0]['growth_streak'], 0)
        self.assertNotIn('baseline_p95', rerun['measurements'][0])
        self.assertEqual(third['measurements'][0]['baseline_p95'], 90)
        self.assertIn('two valid nights', warnings[4][0])

    def test_lower_rerun_still_above_baseline_warns(self):
        rerun = report('2026-11-03', 122)
        warnings = self.chain(report('2026-11-01', 100),
                              report('2026-11-02', 121),
                              report('2026-11-03', 150), rerun)
        self.assertTrue(any('two valid nights' in w for w in warnings[3]))
        self.assertEqual(rerun['measurements'][0]['growth_streak'], 2)

    def test_invalid_run_does_not_advance_or_reset(self):
        for sample_invalid in [False, True]:
            with self.subTest(sample_invalid=sample_invalid):
                busy = report('2026-11-03', 1, valid=sample_invalid)
                busy['measurements'][0]['valid'] = not sample_invalid
                warnings = self.chain(report('2026-11-01', 100),
                                      report('2026-11-02', 121), busy,
                                      report('2026-11-04', 123))
                self.assertEqual(warnings[:3], [[], [], []])
                self.assertEqual(busy['measurements'][0]['growth_streak'], 1)
                self.assertIn('two valid nights', warnings[3][0])

    def test_gap_counts_distinct_valid_nights(self):
        warnings = self.chain(report('2026-11-01', 100),
                              report('2026-11-05', 121),
                              report('2026-11-12', 123))
        self.assertEqual(warnings[:2], [[], []])
        self.assertIn('two valid nights', warnings[2][0])

    def test_invalid_same_date_rerun_keeps_checkpoint_for_replacement(self):
        busy = report('2026-11-02', 1, valid=False)
        recovered = report('2026-11-02', 90)
        warnings = self.chain(report('2026-11-01', 100),
                              report('2026-11-02', 121), busy, recovered,
                              report('2026-11-03', 110),
                              report('2026-11-04', 111))
        self.assertEqual(warnings[:5], [[], [], [], [], []])
        self.assertEqual(busy['measurements'][0]['growth_streak'], 1)
        self.assertEqual(recovered['measurements'][0]['growth_streak'], 0)
        self.assertIn('two valid nights', warnings[5][0])

    def test_checkpoints_are_bounded_and_keep_older_baseline(self):
        runs = [report('2026-11-01', 100)] + [
            report(f'2026-11-{day:02d}', 121) for day in range(2, 10)]
        rerun = report('2026-11-09', 122)
        self.chain(*runs, rerun)
        history = rerun['trend_history']['bench']
        self.assertEqual([night['date'] for night in history],
                         ['2026-11-08', '2026-11-09'])
        self.assertEqual(history[-1]['p95'], 122)
        self.assertEqual(history[-1]['growth_streak'], 8)
        self.assertEqual(history[-1]['baseline_p95'], 100)

    def test_changed_host_starts_fresh_history(self):
        current = report('2026-11-03', 200)
        current['host'] = 'different-host'
        warnings = self.chain(report('2026-11-01', 100),
                              report('2026-11-02', 121), current)
        self.assertEqual(warnings, [[], [], []])
        self.assertEqual(current['measurements'][0]['growth_streak'], 0)
        self.assertEqual(len(current['trend_history']['bench']), 1)

    def test_regression_main_exits_zero_and_emits_warning(self):
        with tempfile.TemporaryDirectory(dir='build') as scratch:
            path = Path(scratch)
            spec = {'id': 'bench', 'command': ['unused'], 'parser': {'kind': 'wall_ms'},
                    'repetitions': 3, 'unit': 'ms', 'target': 1}
            (path / 'manifest.json').write_text(json.dumps(
                {'max_start_load': 1, 'measurements': [spec]}))
            row = dict(spec, valid=True, samples=[2], p50=2, p95=2, max=2, runs=[])
            output = io.StringIO()
            with patch.object(trend, 'measure', return_value=row), patch.object(
                    trend.os, 'getloadavg', return_value=(0, 0, 0)), patch.object(
                    trend.subprocess, 'check_output', return_value='fixture'), patch.dict(
                    trend.os.environ, {'GITHUB_STEP_SUMMARY': str(path / 'summary.md')}), contextlib.redirect_stdout(output):
                code = trend.main(['--manifest', str(path / 'manifest.json'), '--out', str(path / 'out')])
            self.assertEqual(code, 0)
            artifact = json.loads(next((path / 'out').glob('*.json')).read_text())
            self.assertEqual(artifact['trend_history']['bench'][0]['p95'], 2)
            self.assertIn('::warning::bench: product target', output.getvalue())
            self.assertIn('Warning:', (path / 'summary.md').read_text())
            output = io.StringIO()
            with patch.object(trend, 'measure', return_value=row), patch.object(
                    trend.os, 'getloadavg', return_value=(2, 0, 0)), patch.object(
                    trend.subprocess, 'check_output', return_value='fixture'), patch.dict(
                    trend.os.environ, {'GITHUB_STEP_SUMMARY': str(path / 'summary.md')}), contextlib.redirect_stdout(output):
                self.assertEqual(trend.main(['--manifest', str(path / 'manifest.json'), '--out', str(path / 'out')]), 0)
            self.assertIn('::notice::measurement invalid', output.getvalue())
            self.assertNotIn('::warning::', output.getvalue())

    def test_over_budget_manifest_exits_zero_with_invalid_notice(self):
        with tempfile.TemporaryDirectory(dir='build') as scratch:
            path = Path(scratch)
            spec = {'id': 'bench', 'command': ['unused'], 'parser': {'kind': 'wall_ms'},
                    'repetitions': 2, 'timeout_seconds': 20, 'unit': 'ms', 'target': None}
            # 60s including warm-up cannot fit in 59s; later tiny commands must
            # also be skipped, rather than silently changing the planned order.
            later = dict(spec, id='later', repetitions=1, timeout_seconds=1)
            (path / 'manifest.json').write_text(json.dumps(
                {'max_start_load': 1, 'measurement_budget_seconds': 59,
                 'measurements': [spec, later]}))
            output = io.StringIO()
            with patch.object(trend, 'measure') as measure, patch.object(
                    trend.os, 'getloadavg', return_value=(0, 0, 0)), patch.object(
                    trend.subprocess, 'check_output', return_value='fixture'), patch.dict(
                    trend.os.environ, {'GITHUB_STEP_SUMMARY': str(path / 'summary.md')}), contextlib.redirect_stdout(output):
                # A buggy runner actually executing the over-budget spec would
                # receive a valid row, making the missing budget notice fail.
                measure.return_value = dict(spec, valid=True, samples=[2],
                                            p50=2, p95=2, max=2, runs=[])
                self.assertEqual(trend.main(['--manifest', str(path / 'manifest.json'),
                                             '--out', str(path / 'out')]), 0)
            self.assertIn('measurement invalid: budget', output.getvalue())
            measure.assert_not_called()
            artifact = json.loads(next((path / 'out').glob('*.json')).read_text())
            self.assertEqual([r['invalid_reason'] for r in artifact['measurements']],
                             ['budget', 'budget'])
            self.assertEqual(artifact['warnings'], [])
            self.assertIn('measurement invalid: budget', (path / 'summary.md').read_text())

    def test_elapsed_time_reserves_remaining_ceiling(self):
        specs = [{'id': name, 'repetitions': 1, 'timeout_seconds': 10}
                 for name in ['first', 'second', 'third']]
        with patch.object(trend.time, 'monotonic', side_effect=[0, 21]), patch.object(
                trend, 'measure', return_value={'id': 'first', 'valid': True}) as measure:
            rows = trend.measure_with_budget(specs, deadline=40)
        self.assertEqual(measure.call_count, 1)
        self.assertEqual([row.get('invalid_reason') for row in rows],
                         [None, 'budget', 'budget'])

    def test_expired_job_deadline_and_admission_timeout_skip_commands(self):
        with tempfile.TemporaryDirectory(dir='build') as scratch:
            path = Path(scratch)
            spec = {'id': 'bench', 'command': ['unused'], 'parser': {'kind': 'wall_ms'},
                    'repetitions': 1, 'unit': 'ms', 'target': None}
            (path / 'manifest.json').write_text(json.dumps(
                {'max_start_load': 1, 'measurements': [spec]}))
            for flags in [['--deadline-epoch', '0'], ['--exclusive-admission']]:
                with self.subTest(flags=flags), patch.object(
                        trend, 'measure') as measure, patch.object(
                        trend, 'acquire_admission', return_value=False), patch.object(
                        trend.os, 'getloadavg', return_value=(0, 0, 0)), patch.object(
                        trend.subprocess, 'check_output', return_value='fixture'), patch.dict(
                        trend.os.environ, {'GITHUB_STEP_SUMMARY': str(path / 'summary.md')}), contextlib.redirect_stdout(io.StringIO()) as output:
                    self.assertEqual(trend.main(['--manifest', str(path / 'manifest.json'),
                                                 '--out', str(path / 'out'), *flags]), 0)
                measure.assert_not_called()
                self.assertIn('measurement invalid: budget', output.getvalue())

    def test_admission_timeout_cancels_timer_and_restores_handler(self):
        with patch.object(trend.host_admission, 'acquire', side_effect=TimeoutError), patch.object(
                trend.signal, 'signal', return_value='previous') as handler, patch.object(
                trend.signal, 'setitimer') as timer:
            self.assertFalse(trend.acquire_admission(30))
        self.assertEqual(timer.call_args_list[0].args, (trend.signal.ITIMER_REAL, 30))
        self.assertEqual(timer.call_args_list[-1].args, (trend.signal.ITIMER_REAL, 0))
        self.assertEqual(handler.call_args_list[-1].args, (trend.signal.SIGALRM, 'previous'))

    def test_manifest_ceilings_fit_measurement_budget(self):
        manifest = json.loads(Path('tool/ci/perf_trend_manifest.json').read_text())
        ceilings = sum((s['repetitions'] + 1) * s['timeout_seconds']
                       for s in manifest['measurements'])
        self.assertEqual(ceilings, 750)
        cleanup = sum(s['repetitions'] + 1 for s in manifest['measurements']) * trend.TIMEOUT_CLEANUP_SECONDS
        self.assertEqual(cleanup, 24)
        self.assertLessEqual(ceilings + cleanup, manifest['measurement_budget_seconds'])
        self.assertLessEqual(ceilings + 30, manifest['measurement_budget_seconds'])
        self.assertLess(ceilings + 180 + 60 + 60 + 30 + 60, 20 * 60)

    def test_timeout_is_recorded_and_warning_only(self):
        spec = {'id': 'x', 'command': ['fake'], 'parser': {'kind': 'wall_ms'},
                'repetitions': 1}
        with patch.object(trend, 'run_command', side_effect=trend.subprocess.TimeoutExpired('fake', 1)):
            row = trend.measure(spec)
        self.assertFalse(row['valid'])
        current = report('2026-11-01', 1)
        current['measurements'] = [row]
        self.assertIn('benchmark command failed', trend.compare(current, None)[0])
        current['valid'] = False
        self.assertEqual(trend.compare(current, None), [])

    def test_warmup_excluded_and_failed_command_preserved(self):
        spec = {'id': 'x', 'command': ['fake'], 'parser': {'kind': 'wall_ms'},
                'repetitions': 3}
        with patch.object(trend, 'run_command') as run:
            run.return_value = trend.subprocess.CompletedProcess(['fake'], 1, '', 'failed')
            row = trend.measure(spec)
        self.assertEqual(run.call_count, 4)
        self.assertEqual(len(row['samples']), 3)
        self.assertFalse(row['valid'])
        current = report('2026-11-01', 1)
        current['measurements'] = [dict(row, p95=1, max=1, unit='ms')]
        self.assertIn('benchmark command failed', trend.compare(current, None)[0])
        self.assertEqual(row['runs'][0]['exit_code'], 1)


if __name__ == '__main__':
    unittest.main()
