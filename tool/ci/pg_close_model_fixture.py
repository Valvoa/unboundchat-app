# SPDX-License-Identifier: MIT
"""Offline byte transport and observation adapters for the positive-close contract."""

from collections.abc import Callable
from dataclasses import dataclass
import io
from pathlib import Path
import re
import shutil
import tempfile
from unittest import TestCase
from unittest.mock import Mock, patch


REQUEST, ACK, COMMIT, TERMINAL_ACK = b"REQ 1\n", b"ACK 1\n", b"COMMIT\n", b"COMMIT_ACK\n"
MARKER = b"positive-close scratch marker\n"


class Pipe:
    def __init__(self):
        self.queue = bytearray()
        self.closed = False

    def write(self, data):
        if self.closed:
            raise BrokenPipeError
        self.queue.extend(data)

    def close(self):
        self.closed = True

    def read(self, size=None):
        """Return None while empty and open, and EOF only after draining."""
        data = bytes(self.queue[:size])
        del self.queue[:len(data)]
        if data or self.closed:
            return data


class Exchange:
    """The owner and CLI each read their own input end of a duplex."""

    def __init__(self):
        self.requests, self.replies = Pipe(), Pipe()
        self.owner_buffer, self.cli_buffer = b"", b""
        self.ledger, self.journal = {}, []
        self.refusal = self.cli = self.exit_status = None

    def request(self):
        self.requests.write(REQUEST)

    def admit(self):
        if self.refusal is None and self.ledger.get(1) == "pending":
            self.ledger[1] = "admitted"

    def retire(self):
        if self.refusal is None and self.ledger.get(1) == "admitted":
            self.ledger[1] = "retired"

    def owner_read(self, size=None):
        data = self.requests.read(size)
        if data is None or self.refusal or "eof" in self.journal:
            return
        if data == b"":
            self.journal.append("eof")
            if self.owner_buffer:
                self.refusal = "incomplete_frame"
            elif "commit_received" not in self.journal:
                self.refusal = "missing_commit"
            return
        if "commit_received" in self.journal:
            self.refusal = "duplicate_commit" if data == COMMIT else "trailing_bytes"
            return
        self.owner_buffer += data
        while b"\n" in self.owner_buffer:
            word, self.owner_buffer = self.owner_buffer.split(b"\n", 1)
            frame = word + b"\n"
            if frame == REQUEST and not self.ledger:
                self.ledger[1] = "pending"
                self.replies.write(ACK)
            elif frame == COMMIT:
                self.journal.append("commit_received")
                if self.owner_buffer:
                    self.refusal = "trailing_bytes"
                elif self.cli != "ordinary_ack_read":
                    self.refusal = "premature_commit"
                elif self.ledger.get(1) != "retired":
                    self.refusal = "pending" if self.ledger.get(1) == "pending" else "unretired"
                return
            else:
                self.refusal = "invalid_frame"
                return

    def write_terminal_ack(self):
        if (self.refusal or "commit_received" not in self.journal
                or "ack_written" in self.journal):
            return
        try:
            self.replies.write(TERMINAL_ACK)
        except BrokenPipeError:
            self.refusal = "ack_write"
        else:
            self.journal.append("ack_written")

    def cli_read(self, size=None):
        if self.cli in ("ack_read", "interrupted", "missing_ack", "invalid_ack"):
            return
        terminal = "commit_written" in self.journal
        data = self.replies.read(size)
        if data == b"" and terminal:
            self.cli = "missing_ack"
        if not data:
            return
        self.cli_buffer += data
        if b"\n" not in self.cli_buffer:
            return
        expected = TERMINAL_ACK if terminal else ACK
        if self.cli_buffer == expected:
            self.cli = "ack_read" if terminal else "ordinary_ack_read"
            self.journal.append(self.cli)
        else:
            self.cli = "invalid_ack"
        self.cli_buffer = b""

    def complete(self, body):
        """Normal return and SystemExit(0) converge on the same COMMIT write."""
        try:
            body()
        except SystemExit as exc:
            if exc.code != 0:
                raise
        if self.cli == "ordinary_ack_read" and "commit_written" not in self.journal:
            self.requests.write(COMMIT)
            self.journal.append("commit_written")

    def close_cli(self):
        if self.cli in (None, "ordinary_ack_read"):
            self.cli = "interrupted"
        self.requests.close()

    def verdict(self):
        if self.exit_status is None:
            return None
        if self.exit_status != 0:
            return "test_exit"
        if self.refusal:
            return self.refusal
        if "eof" in self.journal:
            if self.cli != "ack_read":
                return "missing_ack"
            if "ack_written" in self.journal and self.ledger == {1: "retired"}:
                return "committed"
        return None

    def snapshot(self):
        return (dict(self.ledger), self.cli, self.cli_buffer, self.owner_buffer,
                bytes(self.requests.queue), bytes(self.replies.queue), tuple(self.journal),
                self.requests.closed, self.replies.closed, self.refusal, self.exit_status)


@dataclass(frozen=True)
class Scenario:
    trace: Callable[[TestCase, int], Exchange]
    status: int = 0
    cleanup_ok: bool = True


@dataclass(frozen=True)
class Observation:
    output: str
    file_line: str
    summary: str
    reason: str | None
    counts: tuple
    rc: int
    scratch: Path
    scratch_exists: bool
    marker: bytes | None
    owner: str | None
    cli: str | None
    journal: tuple | None


def observe(output, rc, scratch, owner=None, cli=None, journal=None):
    lines = output.splitlines()
    file_line, = [line for line in lines if "test=synthetic.py" in line]
    summary, = [line for line in lines if line.startswith("PostgreSQL gate: ")]
    file_match = re.fullmatch(r"(?:PASS|FAIL reason=([a-z_]+)) test=synthetic\.py elapsed_ms=\d+", file_line)
    totals = re.fullmatch(
        r"PostgreSQL gate: (?:PASS|FAIL) \(passed=(\d+) failed=(\d+) timed_out=(\d+) elapsed_ms=\d+\)",
        summary,
    )
    if file_match is None or totals is None:
        raise AssertionError("invalid result format")
    scratch_exists = scratch.exists()
    marker = (scratch / "marker").read_bytes() if scratch_exists else None
    return Observation(output, file_line, summary, file_match[1], tuple(map(int, totals.groups())),
                       rc, scratch, scratch_exists, marker, owner, cli, journal)


def run_model(test, scenario):
    with tempfile.TemporaryDirectory() as directory:
        scratch = Path(directory) / "scratch"
        scratch.mkdir()
        (scratch / "marker").write_bytes(MARKER)
        exchange = scenario.trace(test, scenario.status)
        owner = exchange.verdict()
        test.assertIsNotNone(owner, "scenario ended without a verdict")
        passed = owner == "committed"
        status = "PASS" if passed else "FAIL"
        file_status = status if passed else f"FAIL reason={owner}"
        output = (f"{file_status} test=synthetic.py elapsed_ms=0\n"
                  f"PostgreSQL gate: {status} (passed={int(passed)} failed={int(not passed)} "
                  "timed_out=0 elapsed_ms=0)\n")
        if passed:
            shutil.rmtree(scratch)
        return observe(output, int(not passed), scratch, owner, exchange.cli, tuple(exchange.journal))


def run_base(test, scenario, gate):
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory).resolve()
        output = io.StringIO()
        child = Mock(pid=4242)
        child.wait.return_value = scenario.status
        scratch = None

        def launch(*args, env, **kwargs):
            nonlocal scratch
            alias = Path(env["TMPDIR"])
            test.assertRegex(str(alias), r"^/proc/[0-9]+/fd/[0-9]+$")
            scratch = alias.resolve(strict=True)
            test.assertEqual(scratch.parent, root / "build")
            (scratch / "marker").write_bytes(MARKER)
            return child

        with (patch.object(gate.subprocess, "Popen", side_effect=launch) as popen,
              patch.object(gate, "stop_child") as stop_child,
              patch.object(gate, "stop_clusters", return_value=scenario.cleanup_ok) as stop_clusters):
            rc = gate.run_suite(root, (root / "unused", "unused"), {}, output, tests=("synthetic.py",))
        popen.assert_called_once()
        child.wait.assert_called_once_with(timeout=180)
        stop_child.assert_called_once_with(child)
        stop_clusters.assert_called_once_with(scratch, root / "unused", popen.call_args.kwargs["env"])
        return observe(output.getvalue(), rc, scratch)


def normal_return():
    return None


def system_exit():
    raise SystemExit(0)


def prepare(test, exchange, ledger="retired", fragmented=False, consume=True):
    exchange.request()
    if fragmented:
        for size, prefix in ((2, b"RE"), (3, b"REQ 1")):
            exchange.owner_read(size)
            test.assertEqual(exchange.owner_buffer, prefix)
            test.assertFalse(exchange.ledger)
            test.assertFalse(exchange.replies.queue)
            test.assertIsNone(exchange.verdict())
    exchange.owner_read()
    test.assertEqual(exchange.ledger, {1: "pending"})
    test.assertIsNone(exchange.verdict())
    if ledger != "pending":
        exchange.admit()
        test.assertIsNone(exchange.verdict())
    if ledger == "retired":
        exchange.retire()
    test.assertEqual(exchange.ledger, {1: ledger})
    test.assertIsNone(exchange.verdict())
    if consume:
        exchange.cli_read()
        test.assertEqual(exchange.cli, "ordinary_ack_read")


def finish(test, exchange, body, fragmented):
    exchange.complete(body)
    test.assertIsNone(exchange.verdict())
    if fragmented:
        for size, prefix in ((2, b"CO"), (4, b"COMMIT")):
            exchange.owner_read(size)
            exchange.write_terminal_ack()
            test.assertEqual(exchange.owner_buffer, prefix)
            test.assertNotIn("commit_received", exchange.journal)
            test.assertFalse(exchange.replies.queue)
            test.assertIsNone(exchange.verdict())
    exchange.owner_read()
    test.assertIn("commit_received", exchange.journal)
    test.assertIsNone(exchange.verdict())
    exchange.write_terminal_ack()
    exchange.write_terminal_ack()
    test.assertEqual(exchange.replies.queue, TERMINAL_ACK)
    test.assertEqual(exchange.journal.count("ack_written"), 1)
    test.assertIsNone(exchange.verdict())
    if fragmented:
        for size, prefix in ((3, b"COM"), (7, b"COMMIT_ACK")):
            exchange.cli_read(size)
            test.assertEqual(exchange.cli_buffer, prefix)
            test.assertNotIn("ack_read", exchange.journal)
            test.assertIsNone(exchange.verdict())
    exchange.cli_read()
    test.assertEqual(exchange.cli, "ack_read")
    test.assertIsNone(exchange.verdict())
    exchange.owner_read()
    test.assertNotIn("eof", exchange.journal)
    test.assertIsNone(exchange.verdict())
    exchange.close_cli()
    test.assertIsNone(exchange.verdict())
    exchange.owner_read()
    test.assertIn("eof", exchange.journal)


def full_exchange(test, status, *, body=normal_return, fragmented=False):
    exchange = Exchange()
    if status == 0:
        exchange.exit_status = status
    prepare(test, exchange, fragmented=fragmented)
    test.assertIsNone(exchange.verdict())
    finish(test, exchange, body, fragmented)
    if status != 0:
        exchange.exit_status = status
    return exchange


def interrupted(test, status):
    exchange = Exchange()
    prepare(test, exchange)
    exchange.close_cli()
    exchange.owner_read()
    test.assertIn("eof", exchange.journal)
    test.assertNotIn("commit_received", exchange.journal)
    exchange.exit_status = status
    return exchange


def ack_fault(test, status, *, lose_after_write):
    exchange = Exchange()
    prepare(test, exchange)
    exchange.complete(normal_return)
    exchange.owner_read()
    if lose_after_write:
        exchange.write_terminal_ack()
        test.assertEqual(exchange.replies.queue, TERMINAL_ACK)
        exchange.replies.queue.clear()
        exchange.replies.close()
        test.assertIn("ack_written", exchange.journal)
    else:
        exchange.replies.close()
        exchange.write_terminal_ack()
        test.assertNotIn("ack_written", exchange.journal)
    exchange.cli_read()
    test.assertNotIn("ack_read", exchange.journal)
    exchange.close_cli()
    exchange.owner_read()
    if lose_after_write:
        test.assertIn("eof", exchange.journal)
    exchange.exit_status = status
    return exchange


def check_latched(test, exchange, *, terminal_writes=0):
    ledger, refusal = dict(exchange.ledger), exchange.refusal
    replies = bytes(exchange.replies.queue)
    test.assertIsNotNone(refusal)
    if exchange.requests.closed:
        with test.assertRaises(BrokenPipeError):
            exchange.requests.write(REQUEST)
    else:
        exchange.requests.write(REQUEST)
    exchange.owner_read()
    exchange.admit()
    exchange.retire()
    exchange.write_terminal_ack()
    test.assertEqual(exchange.ledger, ledger)
    test.assertEqual(exchange.refusal, refusal)
    test.assertEqual(exchange.replies.queue, replies)
    test.assertEqual(exchange.journal.count("ack_written"), terminal_writes)
    test.assertNotIn("ack_read", exchange.journal)


def framing_fault(test, status, *, fault):
    exchange = Exchange()
    exchange.exit_status = status
    if fault == "incomplete_frame":
        exchange.requests.write(b"REQ 1")
        exchange.close_cli()
        exchange.owner_read()
        test.assertEqual(exchange.owner_buffer, b"REQ 1")
        test.assertNotIn("eof", exchange.journal)
        test.assertIsNone(exchange.verdict())
    elif fault == "invalid_frame":
        exchange.requests.write(b"BAD-canary\n")
    elif fault == "foreign_id":
        exchange.request()
        exchange.owner_read()
        test.assertEqual(exchange.replies.queue, ACK)
        exchange.replies.queue[4] = ord("2")
        exchange.cli_read()
        exchange.close_cli()
    elif fault == "premature_commit":
        prepare(test, exchange, consume=False)
        test.assertEqual(exchange.replies.queue, ACK)
        exchange.requests.write(COMMIT)  # Fault injection bypasses the CLI finalizer.
    else:
        prepare(test, exchange)
        exchange.complete(normal_return)
        if fault == "coalesced_tail":
            exchange.requests.write(b"BAD-canary")
        else:
            exchange.owner_read()
            if fault == "duplicate_commit":
                exchange.requests.write(COMMIT)
            elif fault == "late_tail":
                exchange.write_terminal_ack()
                test.assertEqual(exchange.replies.queue, TERMINAL_ACK)
                exchange.requests.write(b"BAD-canary")
            else:
                raise ValueError(fault)
    exchange.owner_read()
    if fault in ("incomplete_frame", "invalid_frame"):
        test.assertFalse(exchange.ledger)
    check_latched(test, exchange, terminal_writes=int(fault == "late_tail"))
    return exchange


def ledger_fault(test, status, *, ledger):
    exchange = Exchange()
    exchange.exit_status = status
    prepare(test, exchange, ledger=ledger)
    exchange.complete(normal_return)
    exchange.owner_read()
    test.assertEqual(exchange.ledger, {1: ledger})
    check_latched(test, exchange)
    return exchange


def isolation(test, status, *, other_ledger):
    exchange, other = Exchange(), Exchange()
    exchange.exit_status = status
    prepare(test, other, ledger=other_ledger, consume=False)
    before = other.snapshot()
    if other_ledger == "retired":
        prepare(test, exchange, ledger="admitted")
        exchange.complete(normal_return)
        exchange.owner_read()
        check_latched(test, exchange)
    else:
        prepare(test, exchange)
        finish(test, exchange, normal_return, fragmented=False)
    test.assertEqual(other.snapshot(), before)
    return exchange
