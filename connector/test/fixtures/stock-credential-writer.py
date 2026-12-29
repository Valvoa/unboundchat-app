# SPDX-License-Identifier: MIT
"""Live stock pool snapshot, driven through a local service lifecycle double.

Only the service manager and status-file boundary are doubled. Pool loading,
status updates and all auth.json locking/merge/write code are unmodified stock.
"""
import os
import json
import signal
import time
from pathlib import Path
from agent.credential_pool import load_pool

home = Path(os.environ['HERMES_HOME'])
state = home / 'writer.json'
pool = load_pool('openrouter')
running = True

def stop(signum, frame):
    global running
    running = False

signal.signal(signal.SIGTERM, stop)
pending = home / 'writer.pending'
pending.write_text(json.dumps({'pid': os.getpid(), 'gateway_state': 'running'}))
pending.replace(state)
try:
    while running:
        # A real gateway persists its stale pool after an inference cooldown or
        # status change. Retain that snapshot across connector key rotation.
        pool._persist()
        (home / 'writer-ticks').write_text(str(time.monotonic_ns()))
        time.sleep(0.02)
    pool._persist()
finally:
    if state.exists() and json.loads(state.read_text())['pid'] == os.getpid():
        state.unlink()
