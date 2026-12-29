# SPDX-License-Identifier: MIT
import os
import select
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

import run as runner

# The leader exits at once on SIGTERM. A member of the same group ignores
# SIGTERM and sleeps in signal.pause(), so it outlives the leader on its own
# and only SIGKILL ends it.
LEADER = r'''
import os, signal, subprocess, sys
member = subprocess.Popen([sys.executable, "-c", """
import os, signal
signal.signal(signal.SIGTERM, signal.SIG_IGN)
os.write(1, b"m")
while True:
    signal.pause()
"""], stdout=1)
open(sys.argv[1], "w").write(str(member.pid))
signal.signal(signal.SIGTERM, lambda *a: os._exit(0))
os.write(1, b"l")
while True:
    signal.pause()
'''

BUDGET = 1


def alive(pid):
    try:
        return Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()[0] != 'Z'
    except FileNotFoundError:
        return False


class StopWaitsForGroup(unittest.TestCase):
    def wait_ready(self, reader):
        got = b''
        deadline = time.monotonic() + 10
        while not (b'l' in got and b'm' in got):  # both handlers installed
            left = deadline - time.monotonic()
            self.assertGreater(left, 0, 'fixture did not become ready')
            if not select.select([reader], [], [], left)[0]: continue
            chunk = os.read(reader, 2)
            self.assertTrue(chunk, 'fixture exited early')
            got += chunk

    def stop_with_lingering_member(self, hard):
        with tempfile.TemporaryDirectory() as tmp:
            world = runner.World.__new__(runner.World)
            world.children = {}
            world.shutdown_seconds = BUDGET
            pidfile = Path(tmp) / 'member.pid'
            reader, writer = os.pipe()
            leader = subprocess.Popen([sys.executable, '-c', LEADER, str(pidfile)],
                                      stdout=writer, start_new_session=True)
            os.close(writer)
            member = None
            try:
                self.wait_ready(reader)
                member = int(pidfile.read_text())
                world.children['relay'] = leader
                started = time.monotonic()
                world.stop('relay', hard=hard)
                elapsed = time.monotonic() - started
                lingering = alive(member)
            finally:
                os.close(reader)
                try: os.killpg(leader.pid, 9)
                except ProcessLookupError: pass
                leader.wait()
                if member is not None and alive(member): os.kill(member, 9)
            self.assertFalse(lingering, 'a group member survived stop()')
            self.assertLess(elapsed, 3, 'stop() exceeded budget plus the SIGKILL reap')
            if not hard:
                # The member ignores SIGTERM, so only the SIGKILL fallback
                # after the budget can have removed it.
                self.assertGreaterEqual(elapsed, BUDGET * 0.9, 'SIGKILL path did not run')

    def test_member_ignoring_sigterm_is_gone_when_stop_returns(self):
        self.stop_with_lingering_member(hard=False)

    def test_hard_stop_leaves_no_member(self):
        self.stop_with_lingering_member(hard=True)


if __name__ == '__main__':
    unittest.main()
