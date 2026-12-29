# SPDX-License-Identifier: MIT
"""Unmodified stock relay adapter and clarify tool. No external model or sockets."""
import asyncio
import json
import logging
import os
import re
from pathlib import Path
import sys
import traceback
import threading
from types import SimpleNamespace

OWNED = Path(sys.argv[1]).resolve()


def require_owned(path):
    if path == os.devnull:
        return  # Discarding output creates no file or private state.
    if isinstance(path, (str, bytes, os.PathLike)) and not Path(os.fsdecode(path)).resolve().is_relative_to(OWNED):
        raise AssertionError("outside_owned_state_refused")


def loopback_only(event, args):
    if event == "socket.connect" and (not isinstance(args[1], tuple) or args[1][0] not in ("127.0.0.1", "::1")):
        raise AssertionError("external_socket_refused")
    if event == "socket.getaddrinfo" and args[0] not in ("127.0.0.1", "::1", "localhost"):
        raise AssertionError("external_dns_refused")
    if event == "socket.bind" and (not isinstance(args[1], tuple) or args[1][0] not in ("127.0.0.1", "::1")):
        raise AssertionError("external_listener_refused")
    if event == "subprocess.Popen":
        executable = Path(os.fsdecode(args[0])).name
        if executable in {"git", "bd", "pip", "pip3", "uv", "npm", "npx", "bun", "wrangler", "curl", "wget"}:
            # Stock's optional provenance probes handle an unavailable binary.
            # Refuse before exec, without turning that optional probe into a
            # requirement to run Git against the read-only upstream checkout.
            raise FileNotFoundError("unapproved_child_command_refused")
    if event == "os.system":
        raise AssertionError("shell_child_refused")
    if event == "open" and args[2] & (os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_TRUNC | os.O_APPEND):
        require_owned(args[0])
    if event in {"os.mkdir", "os.remove", "os.rmdir", "os.chmod"}:
        require_owned(args[0])
    if event in {"os.rename", "os.link", "os.symlink"}:
        require_owned(args[0])
        require_owned(args[1])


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

    root = Path(sys.argv[1])
    info = json.loads((root / "connector.json").read_text())
    base = f"http://127.0.0.1:{sys.argv[2]}"
    if not get_env_path().exists():
        result = await asyncio.to_thread(_post_enroll, connector_base_url=base, access_token="", enrollment_token=info["enrollmentToken"], gateway_id=info["binding"]["id"])
        for key, value in {"GATEWAY_RELAY_ID": result["gatewayId"], "GATEWAY_RELAY_SECRET": result["secret"], "GATEWAY_RELAY_URL": base}.items():
            save_env_value(key, value)
    load_dotenv(get_env_path(), override=True)
    assert register_relay_adapter()
    adapter = platform_registry.create_adapter("relay", PlatformConfig(enabled=True, extra={"text_batch_delay_seconds": 0, "text_batch_split_delay_seconds": 0}))
    saved = json.loads((root / "effects.json").read_text()) if (root / "effects.json").exists() else {}
    counts = saved.get("counts", {})
    tool_counts = saved.get("tools", {})
    waiters = []
    failures = list(saved.get("errorLocations", []))
    status_lock = threading.Lock()

    def status():
        # IDs and counts only. Synthetic content never enters this receipt.
        with status_lock:
            state = {"counts": dict(counts), "tools": dict(tool_counts), "answers": saved.get("answers", 0) + sum(w.done() and not w.cancelled() and w.exception() is None and w.result() == "Yes" for _, w in waiters), "errors": len(failures), "gatewayRequests": gateway.requests, "gatewayTrace": list(gateway.trace), "errorLocations": list(failures)}
            temporary = root / "effects.new"
            with temporary.open("w") as stream:
                json.dump(state, stream)
                stream.flush()
                os.fsync(stream.fileno())
            temporary.replace(root / "effects.json")

    full_gateway = os.environ.get("CROSS_STACK_FULL_GATEWAY") == "1"
    if full_gateway:
        from scripted_gateway import ScriptedGateway
        gateway = ScriptedGateway(root, adapter, status, tool_counts)
        gateway.requests = saved.get("gatewayRequests", 0)
    else:
        gateway = SimpleNamespace(requests=0, trace=[], close=lambda: None)

    async def handler(event):
        try:
            identity = str(event.message_id)
            assert identity not in ("None", "")
            counts[identity] = counts.get(identity, 0) + 1
            assert counts[identity] == 1
            status()
            metadata = {"thread_id": event.source.thread_id, "user_id": event.source.user_id}
            if event.text == "question":
                from gateway.session import build_session_key
                session = build_session_key(event.source)
                clarify_gateway.register("cross-stack", session, "Choose", ["Yes", "No"])
                waiter = asyncio.create_task(asyncio.to_thread(clarify_gateway.wait_for_response, "cross-stack", 0))
                waiters.append((session, waiter))
                reply = await adapter.send_clarify(event.source.chat_id, "Choose", ["Yes", "No"], "cross-stack", session, metadata=metadata)
                async def settle():
                    await waiter
                    status()
                asyncio.create_task(settle())
            elif event.text == "preview":
                reply = await adapter.send(event.source.chat_id, json.loads((root / "preview-rules.json").read_text())["source"], metadata=metadata)
            elif event.text == "partial":
                # The negotiated stock descriptor has draft streaming disabled.
                # Use its supported send/edit lane with the connector's existing
                # open-stream metadata; never pretend the draft op was offered.
                reply = await adapter.send(event.source.chat_id, "cross-stack-private-partial", metadata={**metadata, "streaming": True})
            elif event.text == "/stop":
                reply = await adapter.send(event.source.chat_id, "stopped", metadata=metadata)
            elif event.media_urls:
                path = Path(event.media_urls[0])
                assert path.is_relative_to(Path(os.environ["TMPDIR"]))
                assert path.read_bytes() == b"cross-stack-private-file-canary"
                reply = await adapter.send_document(event.source.chat_id, str(path), caption="file-echo", file_name="echo.txt", metadata=metadata)
            else:
                if full_gateway:
                    return await gateway.turn(event)
                reply = await adapter.send(event.source.chat_id, "echo:" + event.text, metadata=metadata)
            assert reply.success
        except BaseException as error:
            code = str(error) if isinstance(error, AssertionError) and re.fullmatch(r"[a-z_]+", str(error)) else "stock_handler_error"
            failures.append({"type": type(error).__name__, "code": code, "locations": [f"{Path(f.filename).name}:{f.lineno}:{f.name}" for f in traceback.extract_tb(error.__traceback__)]})
            status()
            raise

    adapter.set_message_handler(handler)
    assert await adapter.connect()
    status()
    (root / "stock-ready").write_text("ready\n")
    try:
        await asyncio.Event().wait()
    finally:
        for session, waiter in waiters:
            clarify_gateway.clear_session(session)
        await adapter.disconnect()
        gateway.close()


if __name__ == "__main__":
    try:
        if sys.argv[2] == "--check-gateway":
            from scripted_gateway import missing_gateway_modules
            print(json.dumps(missing_gateway_modules()))
        else:
            asyncio.run(run())
    except BaseException as error:
        code = str(error) if isinstance(error, AssertionError) and re.fullmatch(r"[a-z_]+", str(error)) else "stock_startup_error"
        print(json.dumps({"errorType": type(error).__name__, "code": code, "locations": [f"{Path(f.filename).name}:{f.lineno}:{f.name}" for f in traceback.extract_tb(error.__traceback__)]}), file=sys.stderr)
        sys.exit(1)
