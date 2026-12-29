# SPDX-License-Identifier: MIT
"""A real stock GatewayRunner turn with a loopback scripted model and test tool."""
import asyncio
import contextlib
import io
import importlib
import json
import logging
import os
from pathlib import Path
import re
import threading
import time
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def missing_gateway_modules():
    missing = set()
    # Top-level imports succeed even when a lazy tool-round import will fail.
    # Probe that real path before spending the Dart client's reply deadline.
    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        for module in ("run_agent", "gateway.run_turn", "gateway.run", "hermes_cli.main", "agent.tool_call_batches"):
            try:
                importlib.import_module(module)
            except ModuleNotFoundError as error:
                if not error.name or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_.]*", error.name):
                    raise
                missing.add(error.name)
    return sorted(missing)


def model_response(request, actions):
    if not request.get("tools"):
        # Stock also calls this endpoint for auxiliary session titles. Those
        # requests have no tools and must never execute the counting action.
        return {"role": "assistant", "content": "Local test"}, "stop"
    messages = request["messages"]
    user = next(m for m in reversed(messages) if m["role"] == "user")
    marker = re.search(r"cross-stack-private-(?:fault[0-9]+[ab]?|runtime[0-9]+|joined|A|B|crash|outage|offline)\b", json.dumps(user["content"]))
    if marker is None or marker.group() not in actions:
        raise ValueError("unowned_model_request")
    text = marker.group()
    action_id = actions[text]
    used = any(m["role"] == "tool" and action_id in str(m.get("content")) for m in messages)
    if used:
        return {"role": "assistant", "content": "echo:" + text}, "stop"
    available = {t.get("function", {}).get("name") for t in request["tools"]}
    if "cross_stack_count" not in available:
        raise ValueError("counting_tool_not_offered")
    return {"role": "assistant", "content": None, "tool_calls": [{"id": "call_" + action_id.replace("-", ""), "type": "function", "function": {"name": "cross_stack_count", "arguments": json.dumps({"action_id": action_id})}}]}, "tool_calls"


class ScriptedGateway:
    def __init__(self, root, adapter, status, tool_counts):
        self.actions = {}
        self.requests = 0
        self.trace = []
        self.tool_counts = tool_counts
        self.status = status
        owner = self

        class Model(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                return

            def do_POST(self):
                size = int(self.headers.get("content-length", "0"))
                if not 0 < size < 4 * 1024 * 1024:
                    self.send_error(413)
                    return
                request = json.loads(self.rfile.read(size))
                try:
                    message, finish = model_response(request, owner.actions)
                except ValueError:
                    self.send_error(422)
                    return
                if request.get("tools"):
                    owner.requests += 1
                self.send_response(200)
                if request.get("stream"):
                    self.send_header("content-type", "text/event-stream")
                    self.end_headers()
                    delta = dict(message)
                    if "tool_calls" in delta:
                        delta["tool_calls"] = [{"index": 0, **delta["tool_calls"][0]}]
                    for chunk in [{"id": "local", "object": "chat.completion.chunk", "model": "cross-stack-local", "choices": [{"index": 0, "delta": delta, "finish_reason": None}]}, {"id": "local", "object": "chat.completion.chunk", "model": "cross-stack-local", "choices": [{"index": 0, "delta": {}, "finish_reason": finish}]}]:
                        self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode())
                    self.wfile.write(b"data: [DONE]\n\n")
                else:
                    self.send_header("content-type", "application/json")
                    self.end_headers()
                    data = json.dumps({"id": "local", "object": "chat.completion", "created": 1, "model": "cross-stack-local", "choices": [{"index": 0, "message": message, "finish_reason": finish}], "usage": {"prompt_tokens": 10, "completion_tokens": 10, "total_tokens": 20}}).encode()
                    if (root / "model-arm").exists() and request.get("tools") and finish == "stop" and owner.actions.get(message.get("content", "").removeprefix("echo:")) == json.loads((root / "model-arm").read_text())["actionId"]:
                        # Pause a real HTTP response mid-body, after the counting
                        # tool committed. The controller kills only its own PID.
                        half = len(data) // 2
                        self.wfile.write(data[:half])
                        self.wfile.flush()
                        (root / "model-held").write_text("held")
                        end = time.monotonic() + 35
                        while (root / "model-arm").exists() and time.monotonic() < end:
                            time.sleep(.025)
                        if (root / "model-arm").exists():
                            raise TimeoutError("model_barrier_unknown")
                        data = data[half:]
                    self.wfile.write(data)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Model)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        config = {
            "model": {"default": "cross-stack-local", "provider": "custom", "base_url": f"http://127.0.0.1:{self.server.server_port}/v1", "api_key": "synthetic-loopback-only", "api_mode": "chat_completions", "streaming": False},
            "agent": {"max_turns": 4},
            "platform_toolsets": {"relay": ["terminal"]},
            # Stock defers extension tools behind its search bridge by default.
            # This fixed script needs its one counting tool offered directly.
            "tools": {"tool_search": {"enabled": "off"}},
            "terminal": {"backend": "local", "cwd": str(root)},
            "streaming": {"enabled": False},
            "memory": {"memory_enabled": False, "user_profile_enabled": False},
            "compression": {"enabled": False},
            "gateway": {"multiplex_profiles": False},
        }
        Path(os.environ["HERMES_HOME"], "config.yaml").write_text(json.dumps(config))
        # Use the normal extension API, not a patched agent/tool dispatch path.
        from tools.registry import registry

        def count(args, **_kwargs):
            identity = args["action_id"]
            if identity not in self.actions.values():
                raise AssertionError("unowned_test_tool_action")
            tool_counts[identity] = tool_counts.get(identity, 0) + 1
            status()
            if tool_counts[identity] != 1:
                raise AssertionError("duplicate_test_tool_effect")
            return json.dumps({"action_id": identity, "count": 1})

        registry.register(name="cross_stack_count", toolset="terminal", schema={"name": "cross_stack_count", "description": "Record one local test effect.", "parameters": {"type": "object", "properties": {"action_id": {"type": "string"}}, "required": ["action_id"]}}, handler=count)
        from gateway.run import GatewayRunner
        from gateway.config import GatewayConfig, Platform
        self.runner = GatewayRunner(GatewayConfig(platforms={Platform("relay"): adapter.config}, multiplex_profiles=False, stt_enabled=False))
        self.runner.adapters[Platform("relay")] = adapter
        self.handler = self.runner._primary_message_handler()

    async def turn(self, event):
        self.actions[event.text] = str(event.message_id)
        owner = self
        class Trace(logging.Handler):
            def emit(self, record):
                owner.trace.append(f"{Path(record.pathname).name}:{record.lineno}:{record.funcName}:{record.levelname}")
                if record.exc_info:
                    owner.trace.append(type(record.exc_info[1]).__name__)
                    owner.trace.extend(f"{Path(f.filename).name}:{f.lineno}:{f.name}" for f in traceback.extract_tb(record.exc_info[2]))
                owner.trace = owner.trace[-40:]
        logger = logging.getLogger("gateway.run")
        trace = Trace()
        logger.addHandler(trace)
        previous = logger.level
        logger.setLevel(logging.DEBUG)
        # Stock can print a turn to its console. Keep that private output out of
        # harness logs; diagnostics below contain types/locations only.
        try:
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                logging.disable(logging.NOTSET)
                reply = await self.handler(event)
        finally:
            logging.disable(logging.CRITICAL)
            logger.setLevel(previous)
            logger.removeHandler(trace)
        if self.tool_counts.get(str(event.message_id)) != 1 or reply not in (None, "echo:" + event.text):
            words = [word for word in ["auth", "model", "provider", "credential", "failed", "error", "pair", "busy"] if word in str(reply).lower()]
            raise AssertionError("gateway_turn_result_mismatch_" + "_".join(words))
        # The tool callback precedes the final model call. Publish that completed
        # call too, so the supervisor never judges a finished turn by old counts.
        self.status()
        return reply

    def close(self):
        self.server.shutdown()
        self.server.server_close()
