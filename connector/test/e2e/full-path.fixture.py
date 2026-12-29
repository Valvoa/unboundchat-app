# SPDX-License-Identifier: MIT
"""Real stock adapter; the app, mailbox and SAS live in the TypeScript parent."""
import asyncio
import contextlib
import io
import json
import logging
import os
from pathlib import Path
import sys
import traceback

def loopback_only(event, args):
    if event == "socket.connect" and (not isinstance(args[1], tuple) or args[1][0] not in ("127.0.0.1", "::1")):
        raise AssertionError("external_socket_refused")
    if event == "socket.getaddrinfo" and args[0] not in ("127.0.0.1", "::1", "localhost"):
        raise AssertionError("external_dns_refused")

sys.addaudithook(loopback_only)
logging.disable(logging.CRITICAL)

async def run():
    from dotenv import load_dotenv
    from gateway.config import PlatformConfig
    from gateway.platform_registry import platform_registry
    from gateway.relay import register_relay_adapter
    from hermes_cli.config import get_env_path, save_env_value
    from hermes_cli.gateway_enroll import _post_enroll
    from tools import clarify_gateway
    seed = json.loads(sys.stdin.readline())
    result = await asyncio.to_thread(_post_enroll, connector_base_url=seed["base"], access_token="", enrollment_token=seed["token"], gateway_id=seed["binding"])
    for key, value in {"GATEWAY_RELAY_ID": result["gatewayId"], "GATEWAY_RELAY_SECRET": result["secret"], "GATEWAY_RELAY_URL": seed["base"]}.items():
        save_env_value(key, value)
    load_dotenv(get_env_path(), override=True)
    assert register_relay_adapter()
    adapter = platform_registry.create_adapter("relay", PlatformConfig(enabled=True, extra={"text_batch_delay_seconds": 0, "text_batch_split_delay_seconds": 0}))
    failures = []
    waiters = []
    async def handler(event):
        try:
            metadata = {"thread_id": event.source.thread_id, "user_id": event.source.user_id}
            if event.text == "question":
                from gateway.session import build_session_key
                session = build_session_key(event.source)
                clarify_gateway.register("full-path", session, "Choose", ["Yes", "No"])
                waiter = asyncio.create_task(asyncio.to_thread(clarify_gateway.wait_for_response, "full-path", 0))
                waiters.append((session, waiter))
                result = await adapter.send_clarify(event.source.chat_id, "Choose", ["Yes", "No"], "full-path", session, metadata=metadata)
            elif event.media_urls:
                path = Path(event.media_urls[0])
                assert path.is_relative_to(Path(os.environ["TMPDIR"]))
                assert path.read_bytes() == b"full-path-private-file-canary"
                result = await adapter.send_document(event.source.chat_id, str(path), caption="file-echo", file_name="echo.txt", metadata=metadata)
            else:
                result = await adapter.send(event.source.chat_id, "echo:" + event.text, metadata=metadata)
            assert result.success
        except BaseException as error:
            failures.append(error)
            raise
    adapter.set_message_handler(handler)
    assert await adapter.connect()
    print('{"state":"ready"}', flush=True)
    try:
        while True:
            command = json.loads(await asyncio.to_thread(sys.stdin.readline))
            if command["op"] == "idle":
                assert await adapter._transport.go_idle()
                print('{"state":"idle"}', flush=True)
            elif command["op"] == "done":
                for session, waiter in waiters:
                    assert await asyncio.wait_for(asyncio.shield(waiter), 5) == "Yes"
                if failures:
                    raise failures[0]
                print('{"state":"PASS"}', flush=True)
                return
    finally:
        for session, waiter in waiters:
            clarify_gateway.clear_session(session)
        await adapter.disconnect()

if __name__ == "__main__":
    try:
        asyncio.run(run())
    except BaseException as error:
        print(json.dumps({"errorType": type(error).__name__, "locations": [f"{Path(f.filename).name}:{f.lineno}:{f.name}" for f in traceback.extract_tb(error.__traceback__)]}), file=sys.stderr)
        sys.exit(1)
