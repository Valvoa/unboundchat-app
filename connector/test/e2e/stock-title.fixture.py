# SPDX-License-Identifier: MIT
"""Real stock runner slash-command dispatch and relay adapter; inference is local."""
import asyncio
import contextlib
import io
import json
import logging
import os
from pathlib import Path
import sqlite3
import sys


def local_only(event, args):
    if event == "socket.connect":
        address = args[1]
        if not isinstance(address, tuple) or address[0] not in ("127.0.0.1", "::1"):
            raise AssertionError("external_socket_refused")
    if event == "subprocess.Popen" and Path(os.fsdecode(args[0])).name in {
        "git", "bd", "pip", "pip3", "uv", "curl", "wget"
    }:
        raise FileNotFoundError("unapproved_child_command_refused")
    if event == "socket.getaddrinfo" and args[0] not in ("127.0.0.1", "::1", "localhost"):
        raise AssertionError("external_dns_refused")


sys.addaudithook(local_only)
logging.disable(logging.CRITICAL)
output = sys.stdout
seed = json.loads(sys.stdin.readline())
os.environ.update(seed["env"])


async def run():
    from gateway.config import PlatformConfig
    from gateway.platform_registry import platform_registry
    from gateway.relay import register_relay_adapter

    register_relay_adapter()
    adapter = platform_registry.create_adapter("relay", PlatformConfig(enabled=True, extra={
        "text_batch_delay_seconds": 0, "text_batch_split_delay_seconds": 0,
    }))
    sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "test/cross_stack"))
    import scripted_gateway
    # Only the HTTP model response is scripted. Session creation, normal turn
    # persistence, slash-command dispatch and the outbound ACK are all stock.
    scripted_gateway.model_response = lambda request, actions: (
        {"role": "assistant", "content": "PONG"}, "stop")
    gateway = scripted_gateway.ScriptedGateway(Path.cwd(), adapter, lambda: None, {})
    diagnostics = []
    class Trace(logging.Handler):
        def emit(self, record):
            diagnostics.append(f"{Path(record.pathname).name}:{record.lineno}:{record.funcName}")
            if record.exc_info:
                diagnostics.append(type(record.exc_info[1]).__name__)
    logging.getLogger("gateway.run").addHandler(Trace())
    async def handler(event):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            logging.disable(logging.NOTSET)
            try:
                reply = await gateway.handler(event)
                diagnostics.append({"pong": reply == "PONG", "none": reply is None,
                    "words": [word for word in ["auth", "model", "provider", "credential", "failed", "error", "pair", "busy"] if word in str(reply).lower()]})
                return reply
            finally:
                logging.disable(logging.CRITICAL)
    adapter.set_message_handler(handler)
    assert await adapter.connect(), "connect"
    print(json.dumps({"ready": True}), file=output, flush=True)
    try:
        while True:
            line = await asyncio.to_thread(sys.stdin.readline)
            if not line or json.loads(line).get("stop"):
                break
            db = sqlite3.connect(Path(os.environ["HERMES_HOME"]) / "state.db")
            db.row_factory = sqlite3.Row
            rows = [dict(row) for row in db.execute(
                "SELECT id,source,chat_id,thread_id,title,title_source FROM sessions ORDER BY started_at,id")]
            db.close()
            print(json.dumps({"sessions": rows, "diagnostics": diagnostics[-20:]}), file=output, flush=True)
    finally:
        await adapter.disconnect()
        gateway.close()
        gateway.runner.session_store._db.close()


try:
    asyncio.run(run())
except Exception as error:
    import traceback
    # Test diagnostics contain only exception type and source locations.
    print(json.dumps({"failed": type(error).__name__, "locations": [
        f"{Path(f.filename).name}:{f.lineno}" for f in traceback.extract_tb(error.__traceback__)]}), file=output, flush=True)
    sys.exit(1)
