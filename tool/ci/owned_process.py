# SPDX-License-Identifier: MIT
"""Linux quality-gate launch and reap owner."""

from collections import deque
import errno
import os
import select
import signal
import struct
import subprocess
import sys
import time

MINIMUM_PYTHON = (3, 6)
CHUNK_SIZE = 16384
TERM_GRACE = 2
INTERRUPT_LIMIT = 4


def identity(pid):
    """Inspect only the direct, unreaped child named by Popen."""
    try:
        with open(f"/proc/{pid}/stat", "rb") as stat:
            fields = stat.read().rsplit(b")", 1)[1].split()
        return (*map(int, fields[1:4]), int(fields[19]), fields[0])
    except (OSError, ValueError, IndexError):
        return None


def send_group(child, launch, requested):
    current = identity(child.pid)
    if current is None or current[:4] != launch:
        return False
    try:
        os.killpg(child.pid, requested)
    except OSError as error:
        return error.errno == errno.ESRCH
    return True


def observe_exit(pid):
    status = os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT | os.WNOHANG)
    if status is None or not status.si_pid:
        return None
    return status.si_status if status.si_code == os.CLD_EXITED else -status.si_status


def reap_child(child, observed):
    # WNOWAIT already established exit. Reject ECHILD or any disagreement
    # instead of letting Popen.wait assume a status on an external reap.
    pid, status = os.waitpid(child.pid, os.WNOHANG)
    if pid != child.pid:
        return False
    if os.WIFEXITED(status):
        child.returncode = os.WEXITSTATUS(status)
    elif os.WIFSIGNALED(status):
        child.returncode = -os.WTERMSIG(status)
    return child.returncode == observed


def frame(kind, payload=b""):
    return struct.pack("!cI", kind, len(payload)) + payload


def control_ready():
    return bool(select.select([0], [], [], 0)[0])


def status_closed():
    poll = select.poll()
    # POLLERR is reported even without write interest when the reader closes.
    poll.register(1, 0)
    return bool(poll.poll(0))


class Owner:
    def __init__(self, child):
        self.child = child
        self.inherited = (os.getpgrp(), os.getsid(0))
        self.launch = None
        self.no_group = False
        self.status = None
        self.control = True
        self.transport = True
        self.output = True
        self.pending = deque()
        self.interrupted = None
        self.escalated = False
        self.term_sent = False
        self.kill_sent = False
        self.malformed = False
        self.release = False

    def publish(self, kind, payload=b""):
        if self.transport:
            self.pending.append(memoryview(frame(kind, payload)))

    def close_output(self):
        if self.output:
            self.output = False
            self.child.stdout.close()
            self.publish(b"D")

    def withdraw(self):
        self.release = False
        if self.interrupted is None:
            self.interrupted = time.monotonic()

    def read_control(self):
        requests = os.read(0, 16)
        if not requests:
            self.control = False
            if not self.release:
                self.withdraw()
            return
        if any(request not in b"TKL" for request in requests) or requests.count(b"L") > 1:
            self.malformed = True
            self.control = False
            self.withdraw()
            return
        if b"T" in requests or b"K" in requests:
            self.withdraw()
        if b"K" in requests:
            self.escalated = True
        if requests == b"L" and self.interrupted is None:
            # Release is legal only after both the exit and drain indicators.
            if self.status is None or self.output or self.pending:
                self.malformed = True
                self.withdraw()
            else:
                self.release = True

    def lose_transport(self):
        self.transport = False
        self.pending.clear()
        if not self.release:
            self.withdraw()

    def write_frame(self):
        try:
            written = os.write(1, self.pending[0])
        except BlockingIOError:
            return
        except OSError:
            self.lose_transport()
            return
        remaining = self.pending.popleft()[written:]
        if remaining:
            self.pending.appendleft(remaining)

    def observe_launch(self):
        current = identity(self.child.pid)
        if current is None or current[0] != os.getpid():
            return False
        if current[1:3] == (self.child.pid, self.child.pid):
            # setsid established a session with this child as its leader.
            # WNOWAIT keeps the identity reserved until all signals are done.
            self.launch = current[:4]
            self.publish(b"R")
        elif current[1:3] != self.inherited:
            return False
        elif current[4] == b"Z":
            # setsid can exit without creating its session (e.g. --help).
            self.no_group = True
        return True

    def settle_interruption(self):
        elapsed = time.monotonic() - self.interrupted
        if self.no_group:
            # No established group is available to retire.
            return False
        if self.launch is not None:
            if not self.term_sent:
                if not send_group(self.child, self.launch, signal.SIGTERM):
                    return False
                self.term_sent = True
            if not self.kill_sent and (self.escalated or elapsed >= TERM_GRACE):
                if not send_group(self.child, self.launch, signal.SIGKILL):
                    return False
                self.kill_sent = True
                self.close_output()
            self.release = self.kill_sent
        return elapsed < INTERRUPT_LIMIT

    def run(self):
        output = self.child.stdout.fileno()
        os.set_blocking(output, False)
        os.set_blocking(1, False)
        while True:
            # Consume withdrawal before acting on launch, status or release.
            if self.control and control_ready():
                self.read_control()
            if self.transport and status_closed():
                self.lose_transport()
            if self.launch is None and not self.no_group and not self.observe_launch():
                return 127
            if self.status is None and (self.launch is not None or self.no_group):
                self.status = observe_exit(self.child.pid)
                if self.status is not None:
                    self.publish(b"S", str(self.status).encode("ascii"))
            if self.interrupted is not None and not self.settle_interruption():
                return 127
            if self.release and self.status is not None:
                break

            # At most one output chunk is queued, plus finite protocol events.
            # A stalled output consumer never prevents reading withdrawal.
            readers = [0] if self.control else []
            if self.output and not self.pending:
                readers.append(output)
            ready, writable, _ = select.select(
                readers, [1] if self.pending else [], [], 0.02
            )
            if 0 in ready:
                self.read_control()
            if writable and self.pending:
                self.write_frame()
            if output in ready:
                data = os.read(output, CHUNK_SIZE)
                if data:
                    self.publish(b"O", data)
                else:
                    self.close_output()

        # No group signal is permitted after this wait consumes the child.
        if not reap_child(self.child, self.status) or self.malformed:
            return 127
        self.publish(b"A")
        return self.flush_ack()

    def flush_ack(self):
        # Drain the last frames in order. Interruption retains its original
        # bound even if the gate closes or stops consuming the status pipe.
        while self.pending:
            limit = None
            if self.interrupted is not None:
                limit = max(0, self.interrupted + INTERRUPT_LIMIT - time.monotonic())
            readers = [0] if self.control and self.interrupted is None else []
            ready, writable, _ = select.select(readers, [1], [], limit)
            if ready:
                # Reap already won. Close/withdrawal can only bound delivery.
                self.control = False
                self.interrupted = time.monotonic()
            if not ready and not writable:
                return 127
            if writable:
                self.write_frame()
        return 0 if self.transport else 127


def decline_launch():
    os.write(1, frame(b"D") + frame(b"N") + frame(b"A"))
    return 0


def run(command):
    signal.signal(signal.SIGCHLD, signal.SIG_DFL)
    os.write(1, frame(b"B"))
    permission = os.read(0, 16)
    if permission in (b"T", b"K", b"TK", b"GT", b"GTK"):
        return decline_launch()
    if permission != b"G":
        return 127
    # Preserve the original exec environment, including locale values that
    # Python may have changed at interpreter startup.
    with open("/proc/self/environ", "rb") as inherited:
        environment = dict(
            entry.split(b"=", 1) for entry in inherited.read().split(b"\0") if entry
        )

    # The last control check is the launch commit. No asynchronous handoff
    # intervenes before Popen. Once committed, only this owner can settle it.
    if status_closed():
        return 127
    if control_ready():
        if os.read(0, 16) not in (b"", b"T", b"TK", b"K"):
            return 127
        return decline_launch()
    try:
        # Retain util-linux exec behaviour. stdin stays open without input,
        # stdout gets its own pipe, and only stderr is inherited by the child.
        child = subprocess.Popen(
            ["setsid", *command],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            env=environment,
            close_fds=True,
        )
    except OSError as error:
        failure = frame(b"E", error.strerror.encode("utf-8"))
        os.write(1, failure + frame(b"D") + frame(b"A"))
        return 0

    os.close(2)
    with child.stdin, child.stdout:
        return Owner(child).run()


def main(args):
    if sys.version_info < MINIMUM_PYTHON or not hasattr(os, "WNOWAIT"):
        return 127
    if args == ["--check-version"]:
        print("Python {}.{}.{}; minimum {}.{}".format(
            *sys.version_info[:3], *MINIMUM_PYTHON
        ))
        return 0
    if len(args) < 2 or args[0] != "--":
        return 127
    try:
        return run(args[1:])
    except OSError:
        # Missing settlement on the inherited pipe is the gate's failure
        # evidence. A closed reader precludes any further acknowledgement.
        return 127


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
