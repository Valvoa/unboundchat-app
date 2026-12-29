# SPDX-License-Identifier: MIT
"""Fast regression through stock GatewayRunner, without the other test servers."""
import asyncio
import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import traceback
import unittest

from run import HERMES, PYTHON, REPO


class StockGatewayTests(unittest.TestCase):
    def test_extension_tool_is_offered_and_runs_once_on_each_cached_turn(self):
        parent = REPO / "build/cross-stack"
        parent.mkdir(parents=True, exist_ok=True)
        root = Path(tempfile.mkdtemp(prefix="gateway-test-", dir=parent))
        try:
            env = {"PATH": os.environ["PATH"], "PYTHONDONTWRITEBYTECODE": "1", "NO_PROXY": "*", "no_proxy": "*", "PYTHONPATH": str(HERMES)}
            for name in ("HOME", "TMPDIR", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "HERMES_HOME"):
                directory = root / name
                directory.mkdir(mode=0o700)
                env[name] = str(directory)
            result = subprocess.run([str(PYTHON), "-B", __file__, str(root)], cwd=root, env=env, capture_output=True, text=True, timeout=30)
            # Child diagnostics contain only fixed codes, types and locations.
            receipt = [json.loads(line) for line in result.stdout.splitlines() if line.startswith('{"gatewayCheck":')]
            self.assertEqual(result.returncode, 0, receipt)
            self.assertEqual(receipt, [{"gatewayCheck": "passed", "modelCalls": 4, "toolEffects": 2}])
        finally:
            shutil.rmtree(root)


async def check_turns(root):
    # Importing stock installs the same file/socket/child-process guard as E2E.
    import stock
    from gateway.config import Platform, PlatformConfig
    from gateway.platform_registry import platform_registry
    from gateway.platforms.base import MessageEvent
    from gateway.relay import register_relay_adapter
    from gateway.session import SessionSource
    from scripted_gateway import ScriptedGateway

    os.environ.update(GATEWAY_RELAY_ID="local-check", GATEWAY_RELAY_SECRET="synthetic-loopback-only", GATEWAY_RELAY_URL="http://127.0.0.1:1")
    assert register_relay_adapter()
    adapter = platform_registry.create_adapter("relay", PlatformConfig(enabled=True))
    effects = {}
    receipts = []

    def status():
        receipts.append({"requests": gateway.requests, "effects": dict(effects)})

    gateway = ScriptedGateway(root, adapter, status, effects)
    try:
        source = SessionSource(platform=Platform("relay"), chat_id="local-check", user_id="local-check", thread_id="local-check")
        for identity, text in (("action-a", "cross-stack-private-A"), ("action-crash", "cross-stack-private-crash")):
            reply = await gateway.turn(MessageEvent(text=text, source=source, message_id=identity))
            assert reply == "echo:" + text, "gateway_check_reply_mismatch"
            assert receipts[-1] == {"requests": gateway.requests, "effects": effects}, "gateway_check_stale_receipt"
        assert effects == {"action-a": 1, "action-crash": 1}, "gateway_check_effect_mismatch"
        assert gateway.requests == 4, "gateway_check_request_mismatch"
    finally:
        gateway.close()
    return {"gatewayCheck": "passed", "modelCalls": gateway.requests, "toolEffects": len(effects)}


if __name__ == "__main__":
    if len(sys.argv) == 2:
        try:
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                receipt = asyncio.run(check_turns(Path(sys.argv[1])))
            print(json.dumps(receipt))
        except BaseException as error:
            print(json.dumps({"gatewayCheck": "failed", "type": type(error).__name__, "locations": [f"{Path(frame.filename).name}:{frame.lineno}:{frame.name}" for frame in traceback.extract_tb(error.__traceback__)]}))
            sys.exit(1)
    else:
        unittest.main()
