# SPDX-License-Identifier: MIT
"""Stock gateway, native cron tool/tick and relay ACKs; only inference is doubled."""
import asyncio
import contextlib
import importlib.util
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import logging
import os
from pathlib import Path
import re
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
# GatewayRunner.run() normally publishes this before constructing toolsets.
os.environ["HERMES_GATEWAY_SESSION"] = "1"
created = {}
scheduled = {}
diagnostics = []


def model_response(request):
    messages = request["messages"]
    diagnostics.append({"tools": [t.get("function", {}).get("name") for t in request.get("tools", [])],
                        "roles": [m["role"] for m in messages]})
    text = str(next(m["content"] for m in reversed(messages) if m["role"] == "user"))
    marker = re.search(r"stock-cron-(create|due)-(omitted|origin|explicit)", text)
    if not marker:
        return {"role": "assistant", "content": "Local cron test"}, "stop"
    stage, mode = marker.groups()
    if stage == "due":
        scheduled[mode] = scheduled.get(mode, 0) + 1
        return {"role": "assistant", "content": f"stock-cron-delivered-{mode}"}, "stop"
    tool = next((m for m in reversed(messages) if m["role"] == "tool"), None)
    if tool and f"stock-cron-{mode}" in str(tool["content"]):
        result = json.loads(tool["content"])
        assert result["success"], "native_cron_create_failed"
        created[mode] = result["job_id"]
        return {"role": "assistant", "content": f"stock-cron-saved-{mode}"}, "stop"
    available = {t.get("function", {}).get("name") for t in request.get("tools", [])}
    assert "cronjob_manage" in available, "native_cron_tool_missing"
    args = {"action": "create", "name": f"stock-cron-{mode}", "schedule": "in 1h",
            "prompt": f"stock-cron-due-{mode}", "repeat": 1, "enabled_toolsets": []}
    if mode == "origin":
        args["deliver"] = "origin"
    elif mode == "explicit":
        args["deliver"] = f"relay:{seed['channel']}:{seed['conversation']}"
        # Explicit generic-relay destinations are unsupported. Stock needs a
        # usable failure lane too; origin is its supported same-chat route.
        args["failure_deliver"] = "origin"
    return {"role": "assistant", "content": None, "tool_calls": [{
        "id": f"call_{mode}", "type": "function", "function": {
            "name": "cronjob_manage", "arguments": json.dumps(args)}}]}, "tool_calls"


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        return

    def do_POST(self):
        size = int(self.headers.get("content-length", "0"))
        assert 0 < size < 4 * 1024 * 1024, "model_request_size"
        message, finish = model_response(json.loads(self.rfile.read(size)))
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"id": "local", "object": "chat.completion", "created": 1,
            "model": "stock-cron-local", "choices": [{"index": 0, "message": message,
            "finish_reason": finish}], "usage": {"prompt_tokens": 10, "completion_tokens": 10,
            "total_tokens": 20}}).encode())


async def run():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Model)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    config = {
        "model": {"default": "stock-cron-local", "provider": "custom",
            "base_url": f"http://127.0.0.1:{server.server_port}/v1", "api_key": "synthetic-loopback-only",
            "api_mode": "chat_completions", "streaming": False},
        "agent": {"max_turns": 4}, "platform_toolsets": {"relay": ["cronjob"]},
        "tools": {"tool_search": {"enabled": "off"}}, "streaming": {"enabled": False},
        "memory": {"memory_enabled": False, "user_profile_enabled": False},
        "compression": {"enabled": False}, "gateway": {"multiplex_profiles": False},
        "cron": {"max_parallel_jobs": 1},
    }
    Path(os.environ["HERMES_HOME"], "config.yaml").write_text(json.dumps(config))
    # Exercise the connector's exact stock-config writer before the gateway
    # loads its platform config. No patching of the stock first-contact path.
    home_scope = {}
    exec(seed['homeTargetConfiguration'], home_scope)
    assert home_scope['reconcile_home_target'](seed['channel']) == 'configured', 'home_not_configured'
    assert home_scope['reconcile_home_target']('must-not-replace') == 'preserved', 'home_not_idempotent'
    from gateway.config import Platform, PlatformConfig, GatewayConfig, load_gateway_config
    from gateway.platform_registry import platform_registry
    from gateway.relay import register_relay_adapter
    from gateway.run import GatewayRunner
    from cron.jobs import get_job, trigger_job
    from cron.scheduler import tick, drain_delivery_queue

    register_relay_adapter()
    platform_config = load_gateway_config().platforms[Platform.RELAY]
    assert platform_config.home_channel.chat_id == seed['channel'], 'home_wrong_channel'
    platform_config.extra.update(text_batch_delay_seconds=0, text_batch_split_delay_seconds=0)
    adapter = platform_registry.create_adapter("relay", platform_config)
    runner = GatewayRunner(GatewayConfig(platforms={Platform.RELAY: adapter.config},
        multiplex_profiles=False, stt_enabled=False))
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
    handler = runner._primary_message_handler()
    sources = []

    async def turn(event):
        sources.append({"platform": event.source.platform.value, "chat_id": event.source.chat_id,
                        "thread_id": event.source.thread_id})
        reply = await handler(event)
        diagnostics.append({"reply_words": [word for word in ["auth", "model", "provider", "credential", "failed", "error", "pair", "busy"] if word in str(reply).lower()]})
        return reply

    adapter.set_message_handler(turn)
    runner._running = True
    if seed["native"]:
        publish_gateway_runtime_ready(runner)
    assert await adapter.connect(), "connect"
    print(json.dumps({"ready": True}), file=output, flush=True)
    async def tick_and_drain():
        loop = asyncio.get_running_loop()
        count = await asyncio.to_thread(tick, verbose=False, adapters=runner.adapters, loop=loop)
        # Stock housekeeping drains restart-safe worker results separately from
        # the ticker. Exercise that same send/ACK/bookkeeping lane, on both versions.
        await asyncio.to_thread(drain_delivery_queue, runner.adapters, loop)
        return count

    try:
        while True:
            line = await asyncio.to_thread(sys.stdin.readline)
            if not line:
                break
            command = json.loads(line)
            if command.get("inspect"):
                print(json.dumps({"diagnostics": diagnostics[-10:], "created": list(created), "sources": sources}), file=output, flush=True)
                continue
            mode = command.get("mode")
            if mode:
                job_id = created[mode]
                job = get_job(job_id)
                assert trigger_job(job_id), "stock_run_now_refused"
                # A real gateway tick must run off the event loop: live-adapter
                # delivery waits for that loop to send and receive the connector ACK.
                count = await tick_and_drain()
                after = get_job(job_id)
                print(json.dumps({"mode": mode, "count": count, "origin": job["origin"],
                    "deliver": job["deliver"], "last_status": after["last_status"],
                    "last_error": after.get("last_error"),
                    "last_delivery_error": after.get("last_delivery_error"),
                    "scheduled_calls": scheduled.get(mode, 0), "sources": sources, "diagnostics": diagnostics[-10:]}), file=output, flush=True)
            else:
                count = await tick_and_drain()
                print(json.dumps({"idle_count": count, "scheduled_calls": scheduled}), file=output, flush=True)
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
