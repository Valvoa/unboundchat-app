# SPDX-License-Identifier: MIT
import asyncio
import json
import socket
import struct
import unittest

from faults.proxy import FaultProxy, frame, read_frame
from faults.suite import CASES, select_cases


class ProxyTests(unittest.TestCase):
    def setUp(self):
        # An actual loopback WS peer, so cut/close/partial-header cases exercise
        # real socket bytes rather than asserting the fault implementation.
        self.target = FaultProxy.__new__(FaultProxy)
        import threading
        self.target.loop = asyncio.new_event_loop()
        self.target.thread = threading.Thread(target=self.target.loop.run_forever, daemon=True)
        self.target.thread.start()
        self.target.connections = set()

        async def handle(reader, writer):
            self.target.connections.add(writer)
            try:
                await reader.readuntil(b'\r\n\r\n')
                writer.write(b'HTTP/1.1 101 Switching Protocols\r\nUpgrade:websocket\r\nConnection: Upgrade\r\n\r\n')
                while True:
                    _raw, payload, _opcode, _mask = await read_frame(reader)
                    request = json.loads(payload)
                    value = {'type': 'batch', 'envelopes': [{'seq': 1}, {'seq': 2}]}
                    if request.get('type') == 'inject_inbound':
                        value = {'type': 'inbound', 'bufferId': 'new-buffer', 'event': {'message_id': 'wanted'}}
                    writer.write(frame(json.dumps(value).encode()))
                    await writer.drain()
            except (asyncio.IncompleteReadError, ConnectionError):
                return  # A peer disconnect is the tested outcome.
            finally:
                self.target.connections.discard(writer)
                writer.close()

        async def start():
            self.target.server = await asyncio.start_server(handle, '127.0.0.1', 0)
            return self.target.server.sockets[0].getsockname()[1]
        self.proxy = FaultProxy(self.target.call(start()), 123)
        self.client = socket.create_connection(('127.0.0.1', self.proxy.port), timeout=3)
        self.client.sendall(b'GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade:websocket\r\nConnection: Upgrade\r\n\r\n')
        header = b''
        while not header.endswith(b'\r\n\r\n'):
            header += self.client.recv(1)
        self.assertIn(b'101', header)

    def tearDown(self):
        self.client.close()
        self.proxy.close()
        self.target.close()

    def receive(self):
        def exact(count):
            result = b''
            while len(result) < count:
                part = self.client.recv(count - len(result))
                if not part:
                    raise EOFError('partial_frame')
                result += part
            return result
        head = exact(2)
        count = head[1] & 127
        if count == 126:
            count = int.from_bytes(exact(2), 'big')
        payload = exact(count)
        return head[0] & 15, payload

    def send(self):
        self.client.sendall(frame(b'{"type":"fetch"}', mask=b'1234'))

    def test_drop_preserves_pending_and_heal_restores_original_ids(self):
        self.proxy.arm('drop')
        self.send()
        self.assertEqual(json.loads(self.receive()[1])['envelopes'], [])
        self.assertEqual(self.proxy.clear()['hits'], 1)
        self.send()
        self.assertEqual(json.loads(self.receive()[1])['envelopes'], [{'seq': 1}, {'seq': 2}])

    def test_duplicate_and_reorder_are_real_deliveries(self):
        for mode, expected in [('duplicate', [1, 1, 2]), ('reorder', [2, 1])]:
            self.proxy.arm(mode)
            self.send()
            self.assertEqual([r['seq'] for r in json.loads(self.receive()[1])['envelopes']], expected)
            self.assertEqual(self.proxy.status()['hits'], 1)

    def test_slow_loris_completes_one_intact_frame(self):
        self.proxy.arm('slow_loris', seconds=.04)
        self.send()
        self.assertEqual(json.loads(self.receive()[1])['envelopes'], [{'seq': 1}, {'seq': 2}])
        self.assertEqual(self.proxy.status()['hits'], 1)

    def test_close_carries_1012(self):
        self.proxy.arm('close')
        self.send()
        opcode, payload = self.receive()
        self.assertEqual(opcode, 8)
        self.assertEqual(struct.unpack('!H', payload)[0], 1012)

    def test_cut_is_a_truncated_frame_not_a_clean_close(self):
        self.proxy.arm('cut')
        self.send()
        with self.assertRaises(EOFError):
            self.receive()
        self.assertEqual(self.proxy.status()['hits'], 1)

    def test_abort_has_no_close_code(self):
        self.proxy.arm('abort')
        self.send()
        with self.assertRaises(EOFError):
            self.receive()

    def test_partition_holds_then_heals_without_another_request(self):
        self.proxy.arm('partition', seconds=.15)
        self.send()
        self.client.settimeout(.03)
        with self.assertRaises(socket.timeout):
            self.client.recv(1)
        self.client.settimeout(2)
        self.assertEqual(json.loads(self.receive()[1])['envelopes'], [{'seq': 1}, {'seq': 2}])

    def test_ack_barrier_is_bound_to_the_current_action(self):
        self.client.sendall(frame(b'{"type":"inject_inbound"}', mask=b'1234'))
        self.assertEqual(json.loads(self.receive()[1])['bufferId'], 'new-buffer')
        self.proxy.arm('hold', 'up', 'inbound_ack', identity='wanted')
        self.client.sendall(frame(b'{"type":"inbound_ack","bufferId":"old-buffer"}', mask=b'1234'))
        self.assertEqual(json.loads(self.receive()[1])['type'], 'batch')
        self.assertEqual(self.proxy.status()['hits'], 0)
        self.client.sendall(frame(b'{"type":"inbound_ack","bufferId":"new-buffer"}', mask=b'1234'))
        self.client.settimeout(.05)
        with self.assertRaises(socket.timeout):
            self.client.recv(1)
        self.assertEqual(self.proxy.status()['hits'], 1)
        self.proxy.clear()
        self.client.settimeout(2)
        self.assertEqual(json.loads(self.receive()[1])['type'], 'batch')

    def test_delay_seed_reproduces_schedule_and_duration_is_bounded(self):
        first = self.proxy.arm('delay')['seconds']
        other = FaultProxy(self.target.server.sockets[0].getsockname()[1], 123)
        try:
            self.assertEqual(first, other.arm('delay')['seconds'])
        finally:
            other.close()
        with self.assertRaisesRegex(ValueError, 'unbounded'):
            self.proxy.arm('delay', seconds=100)


class ScheduleTests(unittest.TestCase):
    def test_frozen_harness_ids_are_all_real_scenarios(self):
        selected = select_cases(None)
        self.assertEqual(len({c['id'] for c in selected}), len(CASES))
        self.assertEqual([c['id'] for c in select_cases('M04.drop,F_vm_crash')], ['M04.drop', 'F_vm_crash'])
        with self.assertRaisesRegex(ValueError, 'unknown_case_filter'):
            select_cases('not_a_case')

    def test_each_process_has_all_three_boundaries(self):
        for process in ('stock', 'connector', 'relay'):
            self.assertEqual({c['point'] for c in CASES if c.get('process') == process}, {'before_ack', 'after_reply', 'mid_stream'})


class HttpBoundaryTests(unittest.TestCase):
    def test_http_pool_cannot_hide_a_later_websocket_upgrade(self):
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        import threading

        class Peer(BaseHTTPRequestHandler):
            protocol_version = 'HTTP/1.1'
            def log_message(self, *_args):
                return
            def do_GET(self):
                self.send_response(200)
                self.send_header('Content-Length', '2')
                self.send_header('Connection', 'keep-alive')
                self.end_headers()
                self.wfile.write(b'{}')
        server = ThreadingHTTPServer(('127.0.0.1', 0), Peer)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        proxy = FaultProxy(server.server_port, 123)
        try:
            with socket.create_connection(('127.0.0.1', proxy.port), timeout=2) as client:
                client.sendall(b'GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n')
                response = b''
                while chunk := client.recv(4096):
                    response += chunk
                self.assertIn(b'Connection: close\r\n', response)
                self.assertTrue(response.endswith(b'\r\n\r\n{}'))
        finally:
            proxy.close()
            server.shutdown()
            server.server_close()


class ControlChannelTests(unittest.TestCase):
    def test_chunked_body_is_consumed_before_reply_and_next_request(self):
        import http.client
        import threading
        from http.server import ThreadingHTTPServer
        from faults.control import ControlHandler

        class Peer(ControlHandler):
            def do_POST(self):
                self.json_response(200, {'id': self.read_json()['id']})
        server = ThreadingHTTPServer(('127.0.0.1', 0), Peer)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        client = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=2)
        try:
            for identity in ('one', 'two'):
                client.request('POST', '/', body=iter([b'{"id":', json.dumps(identity).encode(), b'}']), encode_chunked=True)
                response = client.getresponse()
                self.assertEqual(response.status, 200)
                self.assertEqual(response.getheader('Connection'), 'close')
                self.assertEqual(json.loads(response.read()), {'id': identity})
        finally:
            client.close()
            server.shutdown()
            server.server_close()

    def test_known_failure_and_timeout_are_never_reported_as_passed(self):
        import run as runner
        from pathlib import Path
        import tempfile
        parent = runner.REPO / 'build/cross-stack'
        parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=parent) as root:
            path = Path(root) / 'result.json'
            cases = [{'id': 'F_clock_skew', 'status': 'known_failure', 'reason': 'exact_product_mechanism'}]
            runner.write_report(path, True, [], False, seed=23, fault_cases=cases, base_ran=False)
            receipt = json.loads(path.read_text())
            self.assertEqual(receipt['caseCounts']['known_failure'], 1)
            self.assertFalse(receipt['fullyQualified'])
            self.assertEqual(receipt['seed'], 23)
            self.assertEqual(receipt['cases'], cases)
            runner.write_report(path, True, [], False, seed=23, fault_cases=[{'id': 'M04', 'status': 'skip', 'reason': 'timeout_UNKNOWN'}], base_ran=False)
            receipt = json.loads(path.read_text())
            self.assertEqual(receipt['status'], 'FAIL')
            self.assertFalse(receipt['fullyQualified'])
