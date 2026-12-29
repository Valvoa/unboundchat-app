# SPDX-License-Identifier: MIT
"""Optional stock /api/display/ws loopback smoke. Fake Xvnc, real ticket/filter/lease/bridge."""
import asyncio
import contextlib
import logging
import os
from pathlib import Path
import socket
import sys


def local_only(event, args):
    if event == 'socket.connect':
        address = args[1]
        if isinstance(address, tuple) and address[0] not in ('127.0.0.1', '::1'):
            raise AssertionError('external_socket_refused')
        if isinstance(address, str) and not Path(address).is_relative_to(Path(os.environ['HERMES_HOME'])):
            raise AssertionError('foreign_unix_socket_refused')
    if event == 'socket.getaddrinfo' and args[0] not in ('127.0.0.1', '::1', 'localhost'):
        raise AssertionError('external_dns_refused')


sys.addaudithook(local_only)
logging.disable(logging.CRITICAL)


async def run():
    import uvicorn
    from fastapi import FastAPI
    from websockets.asyncio.client import connect
    from websockets.exceptions import ConnectionClosed
    from hermes_cli.web_routers.display import router
    from hermes_cli.dashboard_auth.ws_tickets import mint_ticket
    from tools.bot_desktop import lease, runtime

    # The test owns a Unix RFB socket, not a terminal sandbox. Keep runtime probing local.
    runtime.sandbox_screen_running = lambda: False
    app = FastAPI()
    app.include_router(router)
    root = Path(os.environ['HERMES_HOME']) / 'bot-desktop'
    root.mkdir(parents=True, exist_ok=True)
    received = bytearray()
    async def fake_rfb(reader, writer):
        writer.write(b'RFB 003.008\n')
        await writer.drain()
        try:
            while chunk := await reader.read(65536):
                received.extend(chunk)
        finally:
            writer.close()
            await writer.wait_closed()
    rfb = await asyncio.start_unix_server(fake_rfb, path=str(root / 'rfb.sock'))
    sock = socket.socket()
    sock.bind(('127.0.0.1', 0))
    port = sock.getsockname()[1]
    config = uvicorn.Config(app, host='127.0.0.1', port=port, log_level='critical', access_log=False)
    server = uvicorn.Server(config)
    task = asyncio.create_task(server.serve(sockets=[sock]))
    viewer = 'public-stock-live-viewer'
    def ticket():
        return mint_ticket(user_id=f'display:{viewer}', provider='bot-desktop',
                           extra={'hermes_home': os.environ['HERMES_HOME'], 'viewer_id': viewer})
    async def until(predicate):
        async with asyncio.timeout(5):
            while not predicate():
                await asyncio.sleep(.01)
    try:
        await until(lambda: server.started)
        credential = ticket()
        uri = f'ws://127.0.0.1:{port}/api/display/ws?display_ticket={credential}'
        async with connect(uri, proxy=None) as ws:
            assert await ws.recv() == b'RFB 003.008\n', 'stock_banner'
            await ws.send(b'RFB 003.008\n\x01\x01')
            await until(lambda: len(received) == 14)
            key = bytes.fromhex('0401000000000041')
            await ws.send(key)
            await asyncio.sleep(.1)
            assert len(received) == 14, 'stock_watch_drops_input'
            lease.acquire(viewer)
            # A different-process lease refresh is bounded to .25 seconds.
            await asyncio.sleep(.3)
            await ws.send(key)
            await until(lambda: len(received) == 22)
            await ws.close(code=1011)
        await asyncio.sleep(.1)
        assert lease.human_holds(), 'abnormal_close_must_keep_lease'
        async with connect(uri, proxy=None) as used:
            try:
                await used.recv()
                raise AssertionError('ticket_reused')
            except ConnectionClosed as error:
                assert error.rcvd.code == 4401, 'ticket_reuse_close'
        lease.release(viewer)
        assert not lease.human_holds(), 'handback_releases'
        print('STOCK_DISPLAY_LIVE_PASS watch=blocked control=allowed drop=held handback=released ticket=single_use')
    finally:
        server.should_exit = True
        await task
        rfb.close()
        await rfb.wait_closed()


try:
    asyncio.run(run())
except Exception as error:
    # Codes and exception types only. URLs may carry tickets, so never print str(error).
    print('STOCK_DISPLAY_LIVE_FAILED ' + type(error).__name__)
    sys.exit(1)
