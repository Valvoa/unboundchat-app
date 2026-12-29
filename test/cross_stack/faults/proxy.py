# SPDX-License-Identifier: MIT
"""Bounded loopback TLS/WS fault link. Never retain payloads in receipts."""
import asyncio
import json
import random
import ssl
import struct
import threading

LIMIT = 4 * 1024 * 1024
MODES = {'drop', 'delay', 'duplicate', 'reorder', 'cut', 'close', 'abort', 'slow_loris', 'partition', 'hold'}


def frame(payload, opcode=1, mask=None):
    size = len(payload)
    prefix = bytes([0x80 | opcode, (0x80 if mask else 0) | (size if size < 126 else 126 if size < 65536 else 127)])
    if size >= 126:
        prefix += struct.pack('!H' if size < 65536 else '!Q', size)
    if mask:
        return prefix + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    return prefix + payload


async def read_frame(reader):
    head = await reader.readexactly(2)
    size = head[1] & 127
    extra = await reader.readexactly(2 if size == 126 else 8 if size == 127 else 0)
    if extra:
        size = int.from_bytes(extra, 'big')
    if size > LIMIT:
        raise ValueError('proxy_frame_limit')
    mask = await reader.readexactly(4 if head[1] & 128 else 0)
    payload = await reader.readexactly(size)
    plain = bytes(b ^ mask[i % 4] for i, b in enumerate(payload)) if mask else payload
    return head + extra + mask + payload, plain, head[0] & 15, mask


class FaultProxy:
    def __init__(self, upstream_port, seed, cert=None, key=None):
        self.upstream_port = upstream_port
        self.random = random.Random(seed)
        self.cert, self.key = cert, key
        self.rule = None
        self.inbound_ids = {}
        self.inbound_counts = {}
        self.partition_until = 0
        self.hits = 0
        self.connections = set()
        self.errors = []
        self.frames = 0
        self.upgrades = 0
        self.http_requests = 0
        self.upgrade_headers = 0
        self.loop = asyncio.new_event_loop()
        self.thread = threading.Thread(target=self.loop.run_forever, daemon=True)
        self.thread.start()
        self.call(self.start())

    def call(self, coroutine):
        return asyncio.run_coroutine_threadsafe(coroutine, self.loop).result(timeout=10)

    async def start(self):
        context = None
        if self.cert:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(self.cert, self.key)
        self.server = await asyncio.start_server(self.handle, '127.0.0.1', 0, ssl=context)
        self.port = self.server.sockets[0].getsockname()[1]

    def arm(self, mode, direction='down', kind='batch', seconds=None, repeat=False, identity=None, marker=None):
        if mode not in MODES or direction not in ('up', 'down'):
            raise ValueError('invalid_fault_rule')
        async def set_rule():
            if self.rule:
                self.rule['release'].set()
            self.hits = 0
            duration = seconds if seconds is not None else self.random.uniform(.05, .15)
            if not 0 <= duration <= 3:
                raise ValueError('unbounded_fault_duration')
            self.partition_until = self.loop.time() + duration if mode == 'partition' else 0
            self.rule = dict(mode=mode, direction=direction, kind=kind, seconds=duration,
                             repeat=repeat, release=asyncio.Event(), used=False, identity=identity, marker=marker)
            return {'armed': mode, 'seconds': duration}
        return self.call(set_rule())

    def clear(self, disconnect=False):
        async def reset():
            if self.rule:
                self.rule['release'].set()
            self.rule = None
            self.partition_until = 0
            if disconnect:
                for writer in list(self.connections):
                    writer.close()
            return {'hits': self.hits, 'errors': list(self.errors), 'frames': self.frames, 'upgrades': self.upgrades, 'http': self.http_requests, 'upgradeHeaders': self.upgrade_headers, 'inboundActions': len(self.inbound_counts), 'maxInboundCopies': max(self.inbound_counts.values(), default=0)}
        return self.call(reset())

    def status(self):
        async def read():
            return {'hits': self.hits, 'errors': list(self.errors), 'frames': self.frames, 'upgrades': self.upgrades, 'http': self.http_requests, 'upgradeHeaders': self.upgrade_headers, 'inboundActions': len(self.inbound_counts), 'maxInboundCopies': max(self.inbound_counts.values(), default=0)}
        return self.call(read())

    async def partition(self):
        remaining = self.partition_until - self.loop.time()
        if remaining > 0:
            if self.rule and not self.rule['used']:
                self.rule['used'] = True
                self.hits += 1
            await asyncio.sleep(remaining)

    async def body(self, reader, writer, header, response=False):
        fields = {line.split(b':', 1)[0].strip().lower(): line.split(b':', 1)[1].strip().lower() for line in header.split(b'\r\n') if b':' in line}
        if fields.get(b'transfer-encoding') == b'chunked':
            total = 0
            while True:
                line = await reader.readuntil(b'\r\n')
                size = int(line.split(b';')[0].strip(), 16)
                total += size
                if total > LIMIT:
                    raise ValueError('proxy_http_limit')
                writer.write(line)
                if size == 0:
                    while True:
                        trailer = await reader.readuntil(b'\r\n')
                        writer.write(trailer)
                        if trailer == b'\r\n':
                            break
                    break
                writer.write(await reader.readexactly(size + 2))
                await writer.drain()
        elif b'content-length' in fields:
            remaining = int(fields[b'content-length'])
            if not 0 <= remaining <= LIMIT:
                raise ValueError('proxy_http_limit')
            while remaining:
                chunk = await reader.readexactly(min(remaining, 65536))
                writer.write(chunk)
                await writer.drain()
                remaining -= len(chunk)
        elif response:
            while chunk := await reader.read(65536):
                writer.write(chunk)
                await writer.drain()
        await writer.drain()

    async def pump(self, reader, writer, direction):
        while True:
            raw, payload, opcode, mask = await read_frame(reader)
            self.frames += 1
            await self.partition()
            rule = self.rule
            value = None
            if opcode == 1:
                try:
                    value = json.loads(payload)
                except (ValueError, UnicodeError):
                    value = None  # Opaque or fragmented frames still travel unchanged.
            if isinstance(value, dict) and direction == 'down' and value.get('type') == 'inbound':
                identity = str(value.get('event', {}).get('message_id'))
                self.inbound_ids[value.get('bufferId')] = identity
                self.inbound_counts[identity] = self.inbound_counts.get(identity, 0) + 1
            match = isinstance(value, dict) and rule and rule['direction'] == direction and (rule['repeat'] or not rule['used'])
            if match:
                kind = rule['kind']
                match = value.get('type') == kind or kind == 'reply' and value.get('type') == 'outbound' and 'echo:cross-stack-private-' in json.dumps(value.get('action', {}))
                if rule['identity'] and kind == 'inbound_ack':
                    match = match and self.inbound_ids.get(value.get('bufferId')) == rule['identity']
                if rule['marker'] and kind == 'reply':
                    match = match and ('echo:' + rule['marker']) in json.dumps(value.get('action', {}))
                if kind == 'batch':
                    match = match and bool(value.get('envelopes'))
            if not match:
                writer.write(raw)
                await writer.drain()
                continue
            rule['used'] = True
            self.hits += 1
            mode = rule['mode']
            if mode == 'hold':
                await asyncio.wait_for(rule['release'].wait(), 40)
            elif mode == 'delay':
                await asyncio.sleep(rule['seconds'])
            elif mode == 'drop':
                if value.get('type') == 'batch':
                    value['envelopes'] = []
                    raw = frame(json.dumps(value, separators=(',', ':'), sort_keys=True, ensure_ascii=False).encode(), mask=mask)
                else:
                    continue
            elif mode in ('duplicate', 'reorder'):
                # Change delivery order/occurrence, never the signed envelope bytes.
                if value.get('type') == 'batch':
                    rows = value['envelopes']
                    value['envelopes'] = [rows[0], *rows] if mode == 'duplicate' else list(reversed(rows))
                    raw = frame(json.dumps(value, separators=(',', ':'), sort_keys=True, ensure_ascii=False).encode(), mask=mask)
                elif mode == 'duplicate':
                    raw += raw
                else:
                    next_raw, *_ = await read_frame(reader)
                    raw = next_raw + raw
            elif mode == 'cut':
                writer.write(raw[:max(2, len(raw) // 2)])
                await writer.drain()
                writer.transport.abort()
                return
            elif mode in ('close', 'abort'):
                if mode == 'close':
                    writer.write(frame(struct.pack('!H', 1012), opcode=8, mask=mask))
                    await writer.drain()
                    writer.close()
                else:
                    writer.transport.abort()
                return
            elif mode == 'slow_loris':
                # A real partial frame header and body, bounded by elapsed time.
                for size in (1, 1, 2, 4):
                    writer.write(raw[:size])
                    raw = raw[size:]
                    await writer.drain()
                    await asyncio.sleep(rule['seconds'] / 4)
            writer.write(raw)
            await writer.drain()

    async def handle(self, reader, writer):
        other = None
        self.connections.add(writer)
        try:
            await self.partition()
            context = ssl.create_default_context(cafile=str(self.cert)) if self.cert else None
            upstream, other = await asyncio.open_connection('127.0.0.1', self.upstream_port, ssl=context)
            self.connections.add(other)
            header = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 10)
            self.http_requests += 1
            self.upgrade_headers += int(b'upgrade' in header.lower())
            is_websocket = any(line.split(b':', 1)[0].strip().lower() == b'upgrade' and line.split(b':', 1)[1].strip().lower() == b'websocket' for line in header.split(b'\r\n') if b':' in line)
            # Keep WS payloads visible to the fault scheduler. Compression would
            # turn JSON frames into opaque deflate bytes before this boundary.
            header = b'\r\n'.join(line for line in header.split(b'\r\n') if not line.lower().startswith(b'sec-websocket-extensions:'))
            if not is_websocket:
                # One HTTP request per tunnel prevents a pooled HTTP connection
                # from upgrading later outside the WS frame scheduler.
                lines = [line for line in header.split(b'\r\n') if line and not line.lower().startswith(b'connection:')]
                header = b'\r\n'.join(lines) + b'\r\nConnection: close\r\n\r\n'
            other.write(header)
            await other.drain()
            if not is_websocket:
                await asyncio.wait_for(self.body(reader, other, header), 15)
                response = await asyncio.wait_for(upstream.readuntil(b'\r\n\r\n'), 15)
                lines = [line for line in response.split(b'\r\n') if line and not line.lower().startswith(b'connection:')]
                writer.write(b'\r\n'.join(lines) + b'\r\nConnection: close\r\n\r\n')
                await writer.drain()
                await asyncio.wait_for(self.body(upstream, writer, response, response=True), 15)
                return
            self.upgrades += 1
            response = await asyncio.wait_for(upstream.readuntil(b'\r\n\r\n'), 10)
            writer.write(response)
            await writer.drain()
            jobs = [asyncio.create_task(self.pump(reader, other, 'up')), asyncio.create_task(self.pump(upstream, writer, 'down'))]
            try:
                done, _pending = await asyncio.wait(jobs, return_when=asyncio.FIRST_COMPLETED)
                for task in done:
                    task.result()
            finally:
                for task in jobs:
                    task.cancel()
                await asyncio.gather(*jobs, return_exceptions=True)
        except (ConnectionError, OSError, asyncio.IncompleteReadError):
            # Disconnect is an injected network outcome, not an execution verdict.
            return
        except (ValueError, asyncio.TimeoutError, asyncio.LimitOverrunError) as error:
            self.errors.append(type(error).__name__)
        finally:
            for connection in (writer, other):
                if connection:
                    self.connections.discard(connection)
                    connection.close()

    def close(self):
        async def shutdown():
            self.server.close()
            for writer in list(self.connections):
                writer.close()
            tasks = [t for t in asyncio.all_tasks() if t is not asyncio.current_task()]
            for task in tasks:
                task.cancel()
            if tasks:
                await asyncio.wait(tasks, timeout=2)
            await asyncio.wait_for(self.server.wait_closed(), 2)
        self.call(shutdown())
        self.loop.call_soon_threadsafe(self.loop.stop)
        self.thread.join(timeout=5)
        self.loop.close()
