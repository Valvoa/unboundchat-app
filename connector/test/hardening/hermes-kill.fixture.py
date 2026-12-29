# SPDX-License-Identifier: MIT
"""Observe stock function boundaries without replacing any Hermes primitive."""
import asyncio
import contextlib
import dis
import io
import json
import os
from pathlib import Path
import runpy
import sys
import threading

seed = json.loads(sys.stdin.readline())
fixture = runpy.run_path(str(Path(__file__).parent.parent / 'e2e/stock-approval.fixture.py'))
runtime = Path(os.environ['UNBOUND_APPROVAL_RUNTIME'])
boundary = seed['boundary']
armed = False
fired = False
lock = threading.Lock()


def barrier(name):
    global fired
    if not armed or boundary != name:
        return
    with lock:
        if fired:
            return
        fired = True
    (runtime / 'boundary').write_text(name)
    fixture['emit']({'boundary': name})
    threading.Event().wait()


def observe(frame, event, result):
    function = frame.f_code.co_name
    if function not in ('admit_session_input', 'append_message', 'append_messages_batch', '_send', 'terminal_tool'):
        return
    file = frame.f_code.co_filename.rsplit('/', 1)[-1]
    if file == 'terminal_tool.py' and function == 'terminal_tool' and event == 'return' and (runtime / 'effects').exists():
        barrier('effect_before_save')
    if file == 'hermes_state_runtime.py' and function == 'admit_session_input':
        if event == 'call':
            barrier('admission_before_commit')
        elif event == 'return' and isinstance(result, dict):
            barrier('admission_after_commit')
    if file == 'hermes_state_messages.py' and event == 'return' and result is not None:
        if function == 'append_message':
            role = frame.f_locals.get('role')
            if role in ('user', 'assistant', 'tool'):
                barrier(role + '_saved')
            if role == 'assistant' and frame.f_locals.get('content') == 'FAULT_DONE':
                barrier('final_saved')
        if function == 'append_messages_batch':
            roles = [m.get('role') for m in frame.f_locals.get('messages', [])]
            if 'user' in roles:
                barrier('user_saved')
            if 'assistant' in roles:
                barrier('assistant_saved')
            if 'tool' in roles:
                barrier('tool_saved')
            if any(m.get('role') == 'assistant' and m.get('content') == 'FAULT_DONE' for m in frame.f_locals.get('messages', [])):
                barrier('final_saved')
    if file == 'ws_transport.py' and function == '_send':
        # Profiling reports a coroutine suspension as return too. Only a real
        # RETURN opcode proves the awaited socket write finished.
        if event == 'return' and not dis.opname[frame.f_code.co_code[frame.f_lasti]].startswith('RETURN'):
            return
        wire = frame.f_locals.get('frame', {})
        if wire.get('type') == 'inbound_ack':
            barrier('ack_before_send' if event == 'call' else 'ack_after_send')
        if wire.get('type') == 'outbound' and wire.get('action', {}).get('op') == 'send' and wire['action'].get('content') == 'FAULT_DONE':
            barrier('reply_before_send' if event == 'call' else 'reply_after_send')


class CountingModel(fixture['Model']):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers['content-length'])))
        messages = request['messages']
        used = any(m['role'] == 'tool' for m in messages)
        if used:
            barrier('effect_after_commit')
        if request.get('tools') and not used:
            action = seed['actionId']
            command = f"printf '{action}\\n' >> '{runtime / 'effects'}'"
            message = {'role': 'assistant', 'content': None, 'tool_calls': [{'id': 'count_once', 'type': 'function', 'function': {'name': 'terminal', 'arguments': json.dumps({'command': command, 'timeout': 5})}}]}
            finish = 'tool_calls'
        else:
            message, finish = {'role': 'assistant', 'content': 'FAULT_DONE'}, 'stop'
        self.send_response(200)
        self.send_header('content-type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps({'id': 'local', 'object': 'chat.completion', 'created': 1, 'model': 'approval-local', 'choices': [{'index': 0, 'message': message, 'finish_reason': finish}], 'usage': {'prompt_tokens': 10, 'completion_tokens': 10, 'total_tokens': 20}}).encode())


def emit(message):
    global armed
    # Publish ready before any worker can announce its armed boundary.
    with lock:
        if message.get('ready'):
            armed = True
        fixture['emit'](message)


run = fixture['run']
run.__globals__['Model'] = CountingModel
run.__globals__['emit'] = emit
# A process-wide profiler makes lazy imports and recovery consume the boundary
# deadline under gate load. Observe only the stock primitive for this cell;
# model-handler barriers and the unarmed restart need no observer at all.
codes = []
if boundary.startswith('admission_'):
    from hermes_state_runtime import admit_session_input
    codes = [admit_session_input.__code__]
elif boundary.endswith('_saved'):
    from hermes_state_messages import SessionMessagesMixin
    codes = [SessionMessagesMixin.append_message.__code__, SessionMessagesMixin.append_messages_batch.__code__]
elif boundary.startswith(('ack_', 'reply_')):
    from gateway.relay.ws_transport import WebSocketRelayTransport
    codes = [WebSocketRelayTransport._send.__code__]
elif boundary == 'effect_before_save':
    from tools.terminal_tool import terminal_tool
    codes = [terminal_tool.__code__]
close_observer = None
if codes:
    observe_functions = runpy.run_path(str(Path(__file__).with_name('hermes-boundary-observer.fixture.py')))['observe_functions']
    close_observer = observe_functions(codes, observe, threads=not boundary.startswith(('ack_', 'reply_')))
try:
    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        asyncio.run(run(seed))
except BaseException as error:
    fixture['emit']({'failed': type(error).__name__})
    raise
finally:
    if close_observer:
        close_observer()
