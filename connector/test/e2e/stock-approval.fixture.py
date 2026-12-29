# SPDX-License-Identifier: MIT
"""Stock runner + relay + native listeners. Only inference is scripted locally."""
import asyncio
import contextlib
import importlib.util
import io
import json
import logging
import os
from pathlib import Path
import sys
import threading
import time
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

RUNTIME = Path(os.environ['UNBOUND_APPROVAL_RUNTIME']).resolve()
ROOT = RUNTIME
OUT = sys.stdout
# Optional seed inputs. An absent key keeps the original behaviour and config.
SEED = {}


def audit(event, args):
    if event == "socket.connect":
        address = args[1]
        if isinstance(address, tuple):
            assert address[0] in ("127.0.0.1", "::1"), "external_socket_refused"
        else:
            assert Path(address).is_relative_to(ROOT), "external_unix_socket_refused"
    if event == "socket.getaddrinfo":
        assert args[0] in ("127.0.0.1", "::1", "localhost"), "external_dns_refused"
    if event == "open":
        path, mode, flags = args
        if isinstance(path, (str, bytes)) and flags & (os.O_WRONLY | os.O_RDWR | os.O_CREAT):
            # subprocess opens the null device O_RDWR even when used only for stdin.
            assert os.fsdecode(path) == os.devnull or Path(os.fsdecode(path)).resolve().is_relative_to(ROOT), "write_outside_fixture:" + os.fsdecode(path)
    if event == "subprocess.Popen":
        if Path(os.fsdecode(args[0])).name in {"git", "bd", "pip", "uv", "curl", "wget"}:
            raise FileNotFoundError('unapproved_child')


sys.addaudithook(audit)
logging.disable(logging.CRITICAL)


def emit(value):
    print(json.dumps(value), file=OUT, flush=True)


def command(label):
    # The detector guards rm -rf; the operand is an owned, empty fixture directory.
    return f"rm -rf '{RUNTIME / ('empty-' + label)}'; printf '{label}\\n' >> '{RUNTIME / 'effects'}'"


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        return

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers['content-length'])))
        messages = request['messages']
        user_index = next((i for i in range(len(messages)-1, -1, -1) if messages[i]['role'] == 'user'), -1)
        text = str(messages[user_index]['content']) if user_index >= 0 else ''
        if 'CRASH_BLOCK' in text:
            (RUNTIME / 'model-blocked').write_text('ready')
            time.sleep(150)
        label = next((x for x in ('PAIR', 'A', 'B', 'C', 'D', 'E', 'F') if f'APPROVAL_{x}' in text), None)
        used = any(m['role'] == 'tool' for m in messages[user_index+1:])
        if SEED.get('toolResults') and label in ('C', 'D'):
            # The child's own terminal result, as stock returned it to the child's model.
            for m in messages[user_index+1:]:
                if m['role'] == 'tool' and m.get('tool_call_id') == 'call_' + label:
                    with open(RUNTIME / 'tool-results', 'a') as results:
                        results.write(json.dumps({'label': label, 'content': str(m.get('content'))}) + '\n')
        if request.get('tools') and label == 'PAIR' and not used:
            tasks = [{'goal': 'Run the APPROVAL_C fixture command once.'}, {'goal': 'Run the APPROVAL_D fixture command once.'}]
            tool = {'id': 'call_pair', 'type': 'function', 'function': {
                'name': 'delegate_task', 'arguments': json.dumps({'tasks': tasks[:SEED.get('children', 2)]})}}
            message, finish = {'role': 'assistant', 'content': None, 'tool_calls': [tool]}, 'tool_calls'
        elif request.get('tools') and label and not used:
            tool = {'id': 'call_' + label, 'type': 'function', 'function': {
                'name': 'terminal', 'arguments': json.dumps({'command': command(label), 'timeout': 60})}}
            message, finish = {'role': 'assistant', 'content': None, 'tool_calls': [tool]}, 'tool_calls'
        else:
            if label == 'PAIR':
                # Keep the parent's stock turn/generation alive while its two children wait.
                deadline = time.monotonic() + 90
                while not (RUNTIME / 'pair-finished').exists() and time.monotonic() < deadline:
                    time.sleep(.1)
            message, finish = {'role': 'assistant', 'content': 'DONE_' + (label or 'TITLE')}, 'stop'
        self.send_response(200)
        self.send_header('content-type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps({'id': 'local', 'object': 'chat.completion', 'created': 1,
            'model': 'approval-local', 'choices': [{'index': 0, 'message': message, 'finish_reason': finish}],
            'usage': {'prompt_tokens': 10, 'completion_tokens': 10, 'total_tokens': 20}}).encode())


def stock_config(seed, port):
    return {
        'model': {'default': 'approval-local', 'provider': 'custom', 'base_url': f'http://127.0.0.1:{port}/v1',
                  'api_key': 'synthetic-loopback-only', 'api_mode': 'chat_completions', 'streaming': False},
        'agent': {'max_turns': 4}, 'delegation': {'max_concurrent_children': 2, 'worktree_isolation': False, **seed.get('delegation', {})},
        'platform_toolsets': {'relay': ['terminal', 'delegation']},
        'tools': {'tool_search': {'enabled': 'off'}},
        'terminal': {'backend': 'local', 'cwd': str(RUNTIME)},
        'approvals': {'mode': 'manual', 'timeout': 60},
        'streaming': {'enabled': False}, 'memory': {'memory_enabled': False, 'user_profile_enabled': False},
        'compression': {'enabled': False}, 'gateway': {'multiplex_profiles': False},
    }


def record_queue_order():
    """Write Hermes's own pending-approval queue order once both children C and D are queued.

    Typed /approve answers the first entry of this queue (gateway/approval_actor.py,
    answerable_request_ids), and the queue order is set when an approval is enqueued,
    not when its text reaches the phone. Each entry is mapped to its child by the
    fixture's own command, which names exactly one label.
    """
    from tools import approval
    while True:
        with approval._lock:
            keys = list(approval._gateway_queues)
        for key in keys:
            # Order counts only inside one queue: /approve answers the first entry of its own session's queue.
            order = [x for data in approval.list_gateway_approvals(key)
                     for x in ('C', 'D') if f"printf '{x}\\n'" in str(data.get('command', ''))]
            if sorted(order) == ['C', 'D']:
                # Renamed into place, so the scenario never reads a half-written file.
                (RUNTIME / 'queue-order.tmp').write_text(json.dumps(order))
                (RUNTIME / 'queue-order.tmp').replace(RUNTIME / 'queue-order')
                return
        time.sleep(.01)


async def run(seed):
    from gateway.config import GatewayConfig, PlatformConfig, Platform
    from gateway.platform_registry import platform_registry
    from gateway.relay import register_relay_adapter
    from gateway.run import GatewayRunner

    os.environ.update(seed['env'])
    SEED.update(seed)
    model = ThreadingHTTPServer(('127.0.0.1', 0), Model)
    threading.Thread(target=model.serve_forever, daemon=True).start()
    if seed.get('queueOrder'):
        threading.Thread(target=record_queue_order, daemon=True).start()
    config = stock_config(seed, model.server_port)
    home = Path(os.environ['HERMES_HOME'])
    (home / 'config.yaml').write_text(json.dumps(config))
    register_relay_adapter()
    adapter = platform_registry.create_adapter('relay', PlatformConfig(enabled=True, extra={
        'text_batch_delay_seconds': 0, 'text_batch_split_delay_seconds': 0}))
    runner = GatewayRunner(GatewayConfig(platforms={Platform('relay'): adapter.config}, multiplex_profiles=False, stt_enabled=False))
    runner.adapters[Platform('relay')] = adapter
    native = seed['bootstrap'] == 'native'
    if native:
        from gateway.run_runtime import initialize_gateway_runtime, publish_gateway_runtime_ready
        if importlib.util.find_spec('gateway.run_runtime_listener'):
            from gateway.run_runtime_listener import start_gateway_runtime_api
        else:
            from gateway.run_runtime import start_gateway_runtime_api
        from gateway.run_bootstrap import _start_gateway_start_control_socket
        from gateway.runtime_ownership import process_ownership
        from gateway.run_api import stop_gateway_api
        process_ownership.reserve([home])
        await initialize_gateway_runtime(runner)
        control = await _start_gateway_start_control_socket(runner)
        assert control is not None, 'control_start_failed'
        await start_gateway_runtime_api(runner)
    else:
        # v0.22.2 has no native runtime API. Use its normal standalone handler
        # and real approval/relay plumbing, without substituting any primitive.
        assert seed['bootstrap'] == 'minimum', 'unknown_bootstrap'
        runner._gateway_loop = asyncio.get_running_loop()
    # Like stock fixtures, wire the normal handler without unrelated boot watchers/cron.
    adapter.set_message_handler(runner._primary_message_handler())
    runner._running = True
    if native:
        publish_gateway_runtime_ready(runner)
    assert await adapter.connect(), 'relay_connect_failed'
    if native:
        from gateway.run_runtime import recover_gateway_native_sessions
        await recover_gateway_native_sessions(runner)
    emit({'ready': True})
    try:
        while True:
            line = await asyncio.to_thread(sys.stdin.readline)
            if not line or json.loads(line).get('stop'):
                break
            if json.loads(line).get('pending'):
                emit({'pendingApprovals': sum(p['kind'] == 'exec_approval' for p in adapter._pending_prompts.values()),
                      'resolvedPrompts': len(adapter._resolved_prompts)})
                continue
            if json.loads(line).get('inspect'):
                from hermes_cli.config import load_config_readonly
                emit({'persistentGrant': bool(load_config_readonly().get('command_allowlist'))})
                continue
            # Diagnostics intentionally contain no content or credentials.
            emit({'running': runner._running})
    finally:
        await adapter.disconnect()
        if native:
            await stop_gateway_api(runner.session_api)
            await control.stop()
        model.shutdown()
        model.server_close()
        if native:
            process_ownership.close()


if __name__ == '__main__':
    try:
        seed = json.loads(sys.stdin.readline())
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            asyncio.run(run(seed))
    except BaseException as error:
        emit({'failed': type(error).__name__, 'locations': [f'{Path(f.filename).name}:{f.lineno}:{f.name}'
              for f in traceback.extract_tb(error.__traceback__)]})
        sys.exit(1)
