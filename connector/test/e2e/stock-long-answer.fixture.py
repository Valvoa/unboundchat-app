# SPDX-License-Identifier: MIT
"""Stock GatewayRunner and relay adapter answering with long finals; only inference is doubled."""
import asyncio
import contextlib
import importlib.util
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import logging
import os
from pathlib import Path
import sys
import threading
import traceback


def local_only(event, args):
    if event == "socket.connect":
        address = args[1]
        if isinstance(address, tuple):
            assert address[0] in ("127.0.0.1", "::1"), "external_socket_refused"
        else:
            assert Path(address).resolve().is_relative_to(Path.cwd()), "external_unix_socket_refused"
    if event == "socket.getaddrinfo" and args[0] not in ("127.0.0.1", "::1", "localhost"):
        raise AssertionError("external_dns_refused")
    if event == "open":
        path, _mode, flags = args
        if isinstance(path, (str, bytes)) and flags & (os.O_WRONLY | os.O_RDWR | os.O_CREAT):
            assert os.fsdecode(path) == os.devnull or Path(os.fsdecode(path)).resolve().is_relative_to(Path.cwd()), "write_outside_fixture"
    if event == "subprocess.Popen" and Path(os.fsdecode(args[0])).name in {
        "git", "bd", "pip", "pip3", "uv", "curl", "wget"
    }:
        raise FileNotFoundError("unapproved_child_command_refused")


sys.addaudithook(local_only)
logging.disable(logging.CRITICAL)
output = sys.stdout
seed = json.loads(sys.stdin.readline())
os.environ.update(seed["env"])
os.environ["HERMES_GATEWAY_SESSION"] = "1"


def ascii_answer(total):
    """Paragraphs, a fenced block longer than one part, then END-<total> as the last characters."""
    code = "\n".join(f"    value_{i:03d} = compute({i})  # {'x' * 40}" for i in range(80))
    text = "## Long answer\n\n" + "\n\n".join(
        f"Paragraph {i}: " + " ".join(f"word{(i * 31 + j) % 997}" + ("." if j % 9 == 8 else "") for j in range(150))
        for i in range(3)) + "\n\n```python\n" + code + "\n```\n\n"
    marker = f"END-{total}"
    i = 3
    while len(text) < total - len(marker) - 400:
        text += f"Paragraph {i}: " + " ".join(f"word{(i * 31 + j) % 997}" for j in range(40)) + ".\n\n"
        i += 1
    text += "z" * (total - len(marker) - 1 - len(text)) + " " + marker
    assert len(text) == total, "ascii_fixture_length"
    return text


def cyrillic_answer(total):
    """Russian-like prose: every letter is non-ASCII, so stock escapes it to six bytes."""
    words, i = [], 0
    while sum(len(w) + 1 for w in words) < total + 20:
        words.append("".join(chr(0x430 + (i * 7 + k * 3) % 32) for k in range(3 + i % 6)) + ("." if i % 12 == 11 else ""))
        i += 1
    marker = "END-" + chr(0x436) * 3
    text = " ".join(words)[: total - len(marker) - 1].rstrip() + " "
    text += chr(0x434) * (total - len(marker) - len(text)) + marker
    assert len(text) == total, "cyrillic_fixture_length"
    return text


ANSWERS = {"stock-long-ascii": ascii_answer(20070), "stock-long-cyrillic": cyrillic_answer(15000)}


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        return

    def do_POST(self):
        size = int(self.headers.get("content-length", "0"))
        assert 0 < size < 4 * 1024 * 1024, "model_request_size"
        request = json.loads(self.rfile.read(size))
        text = str(next(m["content"] for m in reversed(request["messages"]) if m["role"] == "user"))
        content = next((answer for key, answer in ANSWERS.items() if key in text), "Local long-answer test")
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"id": "local", "object": "chat.completion", "created": 1,
            "model": "stock-long-local", "choices": [{"index": 0, "message": {"role": "assistant", "content": content},
            "finish_reason": "stop"}], "usage": {"prompt_tokens": 10, "completion_tokens": 10, "total_tokens": 20}}).encode())


async def run():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Model)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    config = {
        "model": {"default": "stock-long-local", "provider": "custom",
            "base_url": f"http://127.0.0.1:{server.server_port}/v1", "api_key": "synthetic-loopback-only",
            "api_mode": "chat_completions", "streaming": False},
        "agent": {"max_turns": 2}, "platform_toolsets": {"relay": []},
        "tools": {"tool_search": {"enabled": "off"}}, "streaming": {"enabled": False},
        "memory": {"memory_enabled": False, "user_profile_enabled": False},
        "compression": {"enabled": False}, "gateway": {"multiplex_profiles": False},
    }
    Path(os.environ["HERMES_HOME"], "config.yaml").write_text(json.dumps(config))
    from gateway.config import Platform, PlatformConfig, GatewayConfig
    from gateway.platform_registry import platform_registry
    from gateway.relay import register_relay_adapter
    from gateway.run import GatewayRunner

    register_relay_adapter()
    adapter = platform_registry.create_adapter("relay", PlatformConfig(enabled=True, extra={"text_batch_delay_seconds": 0, "text_batch_split_delay_seconds": 0}))
    runner = GatewayRunner(GatewayConfig(platforms={Platform.RELAY: adapter.config}, multiplex_profiles=False, stt_enabled=False))
    runner.adapters[Platform.RELAY] = adapter
    if seed["native"]:
        from gateway.run_runtime import initialize_gateway_runtime, publish_gateway_runtime_ready
        if importlib.util.find_spec("gateway.run_runtime_listener"):
            from gateway.run_runtime_listener import start_gateway_runtime_api
        else:
            from gateway.run_runtime import start_gateway_runtime_api
        from gateway.run_bootstrap import _start_gateway_start_control_socket
        from gateway.runtime_ownership import process_ownership
        from gateway.run_api import stop_gateway_api
        process_ownership.reserve([Path(os.environ["HERMES_HOME"])])
        await initialize_gateway_runtime(runner)
        control = await _start_gateway_start_control_socket(runner)
        assert control is not None, "control_start_failed"
        await start_gateway_runtime_api(runner)
    else:
        runner._gateway_loop = asyncio.get_running_loop()
    adapter.set_message_handler(runner._primary_message_handler())
    runner._running = True
    if seed["native"]:
        publish_gateway_runtime_ready(runner)
    assert await adapter.connect(), "connect"
    print(json.dumps({"ready": True, "answers": ANSWERS}), file=output, flush=True)
    try:
        while await asyncio.to_thread(sys.stdin.readline):
            pass
    finally:
        await adapter.disconnect()
        if seed["native"]:
            await stop_gateway_api(runner.session_api)
            await control.stop()
            process_ownership.close()
        runner.session_store._db.close()
        server.shutdown()
        server.server_close()


try:
    # Stock console output is private; keep harness output to its JSON protocol.
    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        asyncio.run(run())
except Exception as error:
    print(json.dumps({"failed": type(error).__name__, "locations": [
        f"{Path(f.filename).name}:{f.lineno}" for f in traceback.extract_tb(error.__traceback__)]}), file=output, flush=True)
    sys.exit(1)
