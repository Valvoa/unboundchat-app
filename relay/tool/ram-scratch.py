# SPDX-License-Identifier: MIT
"""Aggregate tmpfs admission. Locks live on the admitted filesystem, across jobs.

Each live pipe owner reserves 2 GiB and 64,000 inodes. Admission deliberately
counts both outstanding reservations and current usage (conservative headroom).
No stale PID ledger: kernel flocks and pipe EOF retire crashed owners. Never
unlink these persistent lock inodes while other relay invocations may run.
"""
import fcntl
import os
from pathlib import Path
import select
import sys
import time

BYTES = 2 * 1024**3
INODES = 64_000


def reserve(base: Path, timeout: float = 120):
    locks = base / ".unboundchat-relay-admission"
    locks.mkdir(mode=0o700, exist_ok=True)
    deadline = time.monotonic() + timeout
    with (locks / "allocator.lock").open("a+") as allocator:
        while True:
            with_lock = []
            chosen = None
            try:
                fcntl.flock(allocator, fcntl.LOCK_EX)
                capacity = os.statvfs(base)
                slots = min(capacity.f_blocks * capacity.f_frsize // BYTES,
                            capacity.f_files // INODES)
                if slots < 1:
                    raise RuntimeError("relay_test_tmp_capacity_refused")
                active = 0
                for index in range(slots):
                    slot = (locks / f"slot-{index}.lock").open("a+")
                    with_lock.append(slot)
                    try:
                        fcntl.flock(slot, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        if chosen is None:
                            chosen = slot
                    except BlockingIOError:
                        active += 1
                # Creating previously unused lock inodes also consumes space.
                capacity = os.statvfs(base)
                if (chosen is not None
                        and capacity.f_bavail * capacity.f_frsize >= (active + 1) * BYTES
                        and capacity.f_ffree >= (active + 1) * INODES):
                    with_lock.remove(chosen)
                    return chosen
            finally:
                for slot in with_lock:
                    slot.close()
                fcntl.flock(allocator, fcntl.LOCK_UN)
            if time.monotonic() >= deadline:
                raise RuntimeError("relay_test_tmp_admission_timed_out")
            # A cancelled parent closes stdin even while waiting for admission.
            if select.select([sys.stdin], [], [], 0.1)[0]:
                raise RuntimeError("relay_test_tmp_admission_cancelled")


def main():
    try:
        # The runner opens its FIFO reader nonblocking to bootstrap the writer.
        # Wait for actual EOF after every inherited writer has closed.
        os.set_blocking(sys.stdin.fileno(), True)
        with reserve(Path(sys.argv[1])):
            print("READY", flush=True)
            sys.stdin.buffer.read()
    except Exception as error:
        code = str(error) if isinstance(error, RuntimeError) else "relay_test_tmp_admission_failed"
        print(code, file=sys.stderr, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
