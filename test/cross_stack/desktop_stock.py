# SPDX-License-Identifier: MIT
"""Fixture Xvnc, stock Hermes RPC handlers, ticket, lease, filter and display bridge."""
import asyncio
import contextvars
import json
import logging
import os
from pathlib import Path
import socket
import sys
import types

logging.disable(logging.CRITICAL)

def local_only(event, args):
    if event == 'socket.connect':
        address = args[1]
        if isinstance(address, tuple) and address[0] not in ('127.0.0.1', '::1'):
            raise AssertionError('external_socket_refused')
        if isinstance(address, str) and not Path(address).is_relative_to(Path(os.environ['HERMES_HOME'])):
            raise AssertionError('foreign_socket_refused')
    if event == 'socket.getaddrinfo' and args[0] not in ('127.0.0.1', '::1', 'localhost'):
        raise AssertionError('external_dns_refused')
sys.addaudithook(local_only)

async def main():
    import uvicorn
    from fastapi import FastAPI, WebSocket
    from hermes_cli.web_routers.display import router
    from tools.bot_desktop import lease, runtime
    from tui_gateway import methods_display

    runtime.sandbox_screen_running = lambda: False
    # Fake Xvnc owns this socket but has no stock desktop launcher process.
    runtime.rfb_socket_path = lambda: Path(os.environ['HERMES_HOME']) / 'bot-desktop' / 'rfb.sock'
    app = FastAPI()
    app.include_router(router)
    methods = {}
    connection = contextvars.ContextVar('fixture_connection')
    # Only transport/profile plumbing is fixture code. These are stock handlers.
    server = types.SimpleNamespace(
        _ok=lambda rid, result: {'jsonrpc': '2.0', 'id': rid, 'result': result},
        _err=lambda rid, code, message, **extra: {'jsonrpc': '2.0', 'id': rid, 'error': {'code': code}},
        _profile_scoped=lambda fn: fn,
        register_method=lambda name, fn: methods.__setitem__(name, fn),
        current_transport=lambda: connection.get(),
        _broadcast_global_event=lambda *args: None,
    )
    methods_display.register(server)
    # There is no real desktop process in this fixture. Keep status probes local.
    server._display_snapshot = lambda: {'lease': lease.public_view(lease.get())}
    class Owner:
        pass
    @app.websocket('/api/ws')
    async def rpc(ws: WebSocket):
        if ws.query_params.get('token') != 'fixture-loopback-token':
            await ws.close(code=4401)
            return
        await ws.accept()
        owner = Owner()
        token = connection.set(owner)
        try:
            while True:
                request = await ws.receive_json()
                if request.get('method') not in ('display.observe', 'display.lease.acquire', 'display.lease.release'):
                    raise ValueError('fixture_method_refused')
                await ws.send_json(methods[request['method']](request['id'], request['params']))
        except Exception as error:
            print(json.dumps({'code': 'stock_control_closed', 'errorType': type(error).__name__}), flush=True)
        finally:
            connection.reset(token)

    received = bytearray()
    async def rfb(reader, writer):
        init = bytearray(24)
        init[0:4] = bytes.fromhex('03200258')
        init[4:8] = bytes.fromhex('20180001')
        init[8:17] = bytes.fromhex('00ff00ff00ff100800')
        # One raw rectangle proves the gates carry framebuffer pixels too.
        rectangle = bytes.fromhex('000000010000000000010001000000003399cc00')
        writer.write(b'RFB 003.008\n\x01\x01' + bytes(4) + init + rectangle)
        await writer.drain()
        try:
            while chunk := await reader.read(65536):
                received.extend(chunk)
        finally:
            writer.close()
            await writer.wait_closed()
    home = Path(os.environ['HERMES_HOME']) / 'bot-desktop'
    home.mkdir(parents=True, exist_ok=True)
    rfb_server = await asyncio.start_unix_server(rfb, path=str(home / 'rfb.sock'))
    @app.get('/state')
    async def state():
        return {'holder': lease.get().holder, 'keyEvents': bytes(received).count(bytes.fromhex('0401000000000041'))}
    listener = socket.socket()
    listener.bind(('127.0.0.1', 0))
    port = listener.getsockname()[1]
    Path(sys.argv[1], 'desktop-stock.json').write_text(json.dumps({'origin': f'http://127.0.0.1:{port}'}))
    server = uvicorn.Server(uvicorn.Config(app, host='127.0.0.1', port=port, log_level='critical', access_log=False))
    try:
        await server.serve(sockets=[listener])
    finally:
        rfb_server.close()
        await rfb_server.wait_closed()
try:
    asyncio.run(main())
except Exception as error:
    print(json.dumps({'code': 'stock_display_failed', 'errorType': type(error).__name__}), flush=True)
    sys.exit(1)
