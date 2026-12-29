# SPDX-License-Identifier: MIT
"""Standard-library real-loop contracts; no SDK, cache, Wrangler or credentials."""
import asyncio
import ast
from concurrent.futures import ThreadPoolExecutor
import contextlib
import io
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import shutil
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
from email.utils import formatdate
import unittest
import urllib.error
from urllib.parse import parse_qs, urlsplit
from unittest.mock import patch

FIXTURE = Path(__file__).with_name('stock-hermes-v2026.8.31.py')
fixture = runpy.run_path(str(FIXTURE), run_name='stock_fixture_contract')
main_globals = fixture['main'].__globals__


class ActualPage:
    def __init__(self, delayed=False, pages=None, status=200, error_body=None):
        self.release = threading.Event()
        self.completed = threading.Event()
        self.received = threading.Event()
        self.client_completed = threading.Event()
        self.handlers = []
        self.errors = []
        self.timer = None
        self.pages = pages
        self.cursors = []
        self.request_error = None
        state = self
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass  # Fixed loopback contract server; no request logs.
            def do_GET(self):
                state.handlers.append(threading.current_thread())
                state.received.set()
                try:
                    if not state.release.wait(6):
                        raise RuntimeError('owned_page_release_deadline')
                    cursor = int(parse_qs(urlsplit(self.path).query).get('after', ['0'])[0])
                    state.cursors.append(cursor)
                    page = ({'kind': 'events', 'events': [{'synthetic': True}], 'nextCursor': 1}
                            if state.pages is None else state.pages(cursor))
                    body = json.dumps(page).encode() if error_body is None else error_body
                    self.send_response(status)
                    self.send_header('Content-Length', str(len(body)))
                    self.send_header('Content-Type', 'application/json')
                    self.end_headers()
                    self.wfile.write(body)
                except (BrokenPipeError, ConnectionResetError) as error:
                    state.errors.append(type(error).__name__)  # Expected late-page client refusal, retained.
                except BaseException as error:
                    state.errors.append(error)
                finally:
                    state.completed.set()
        self.server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.server.daemon_threads = False
        self.serving = threading.Thread(target=self.server.serve_forever, kwargs={'poll_interval': .02})
        self.base = 'http://127.0.0.1:' + str(self.server.server_address[1])
        self.delayed = delayed

    def __enter__(self):
        self.serving.start()
        if self.delayed:
            # Deliberately cross the ORIGINAL 5s oracle, without changing it.
            self.timer = threading.Timer(5.2, self.release.set)
            self.timer.start()
        else:
            self.release.set()
        return self

    async def read(self, remaining, cursor=None):
        def actual():
            try:
                return fixture['request_json'](self.base, '/page' + ('' if cursor is None else '?after=' + str(cursor)), timeout_seconds=min(15, remaining))
            except BaseException as error:
                self.request_error = error
                raise
            finally:
                self.client_completed.set()
        return await asyncio.to_thread(actual)

    def __exit__(self, _type, primary, _traceback):
        failures = []
        self.release.set()
        if self.timer is not None:
            self.timer.cancel()
            self.timer.join(1)
            if self.timer.is_alive():
                failures.append(AssertionError('original_release_timer_join_unknown'))
        self.server.shutdown()
        self.server.server_close()  # Joins the actual standard-library handler threads.
        self.serving.join(1)
        if self.serving.is_alive() or self.server.socket.fileno() != -1:
            failures.append(AssertionError('original_server_join_unknown'))
        if any(thread.is_alive() for thread in self.handlers):
            failures.append(AssertionError('original_handler_join_unknown'))
        if not self.client_completed.is_set() or not self.completed.is_set():
            failures.append(AssertionError('original_request_thread_join_unknown'))
        failures.extend(error for error in self.errors if not isinstance(error, str))
        if failures:
            raise BaseExceptionGroup('actual page cleanup failed', ([primary] if primary is not None else []) + failures)



class TransportServer:
    """A real loopback server with ordered responses and joined request threads."""

    def __init__(self, responses, *, truncate_read=False):
        self.responses = list(responses)
        self.requests = []
        self.request_times = []
        state = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass  # No request paths, credentials, or response content in logs.

            def respond(self):
                body = self.rfile.read(int(self.headers.get('Content-Length', '0')))
                state.requests.append((self.command, self.path, body, self.headers.get('Authorization')))
                state.request_times.append(time.monotonic())
                reply = state.responses.pop(0) if state.responses else (500, b'unexpected request')
                status, value = reply[:2]
                headers = reply[2] if len(reply) == 3 else {}
                raw = value if isinstance(value, bytes) else json.dumps(value).encode()
                self.send_response(status)
                self.send_header('Content-Type', 'text/plain;charset=UTF-8' if isinstance(value, bytes) else 'application/json')
                self.send_header('Content-Length', str(len(raw) + int(truncate_read and self.command == 'GET')))
                for name, value in headers.items():
                    self.send_header(name, value)
                self.close_connection = True
                self.end_headers()
                if self.command != 'HEAD':
                    self.wfile.write(raw)

            do_GET = do_HEAD = do_POST = do_PUT = do_PATCH = do_DELETE = respond

        self.server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.server.daemon_threads = False
        self.serving = threading.Thread(target=self.server.serve_forever, kwargs={'poll_interval': .01})
        self.base = 'http://127.0.0.1:' + str(self.server.server_address[1])

    def __enter__(self):
        self.serving.start()
        return self

    def __exit__(self, *_args):
        self.server.shutdown()
        self.server.server_close()
        self.serving.join(2)
        if self.serving.is_alive() or self.server.socket.fileno() != -1:
            raise AssertionError('transport_server_join_unknown')


class StockRateLimitContracts(unittest.TestCase):
    def test_backoff_caps_client_delay_but_never_truncates_server_wait(self):
        delay = fixture['stock_backoff_seconds']
        self.assertEqual([delay(i) for i in range(7)], [.25, .5, 1, 2, 2, 2, 2])
        for raw in (None, 'invalid', '0', '-1'):
            self.assertEqual(delay(0, raw), .25)
        self.assertEqual(delay(20, '60'), 60)
        self.assertEqual(delay(0, '9999999999999999999999999999999999999999'), 1e40)

    def test_distinct_app_requests_share_pace_and_cannot_spend_past_deadline(self):
        with TransportServer([(200, {'ok': True})] * 3) as server:
            for method in ('GET', 'POST'):
                fixture['request_json'](server.base, '/v1/relay/gateways/owned', method=method)
            self.assertGreaterEqual(server.request_times[1] - server.request_times[0], .59)
            started = time.monotonic()
            with self.assertRaisesRegex(TimeoutError, 'stock_client_pacing_deadline'):
                fixture['request_json'](server.base, '/v1/relay/protocol', timeout_seconds=.01)
            self.assertLess(time.monotonic() - started, .1)
            self.assertEqual(len(server.requests), 2)

    def test_real_requests_retry_429_with_backoff_and_keep_write_identity(self):
        for helper in ('request_json', 'request_json_result'):
            for method in ('GET', 'POST'):
                with self.subTest(helper=helper, method=method), TransportServer([
                    (429, {'error': 'rate_limited'}),
                    (429, {'error': 'rate_limited'}, {'Retry-After': 'invalid'}),
                    (200, {'ok': True}),
                ]) as server:
                    result = fixture[helper](server.base, '/page', method=method,
                        payload={'id': 'same-id'} if method == 'POST' else None)
                    self.assertEqual(result, {'ok': True} if helper == 'request_json' else (200, {'ok': True}))
                    self.assertEqual(len(server.requests), 3)
                    self.assertTrue(all(row == server.requests[0] for row in server.requests))
                    delays = [b - a for a, b in zip(server.request_times, server.request_times[1:])]
                    self.assertGreaterEqual(delays[0], .24)
                    self.assertGreaterEqual(delays[1], .49)

    def test_retry_after_seconds_and_http_date_are_obeyed(self):
        for header in ('1', formatdate(time.time() + 2, usegmt=True)):
            with self.subTest(header=header), TransportServer([
                (429, {'error': 'rate_limited'}, {'Retry-After': header}), (200, {'ok': True}),
            ]) as server:
                before = time.time()
                result = fixture['request_json'](server.base, '/page')
                self.assertEqual(result, {'ok': True})
                elapsed = server.request_times[1] - server.request_times[0]
                if header == '1':
                    self.assertGreaterEqual(elapsed, .99)
                else:
                    from email.utils import parsedate_to_datetime
                    self.assertGreaterEqual(elapsed + before + .02, parsedate_to_datetime(header).timestamp())

    def test_429_outside_original_budget_never_retries_or_passes(self):
        for helper in ('request_json', 'request_json_result'):
            with self.subTest(helper=helper), TransportServer([
                (429, {'error': 'rate_limited'}, {'Retry-After': '60'}), (200, {'ok': True}),
            ]) as server:
                started = time.monotonic()
                metadata = {}
                if helper == 'request_json':
                    with self.assertRaises(urllib.error.HTTPError) as caught:
                        fixture[helper](server.base, '/page', timeout_seconds=.05)
                    self.assertEqual(caught.exception.code, 429)
                    self.assertEqual(caught.exception.headers['Retry-After'], '60')
                else:
                    self.assertEqual(fixture[helper](server.base, '/page', timeout_seconds=.05,
                        response_metadata=metadata), (429, {'error': 'rate_limited'}))
                    self.assertEqual(metadata['retryAfter'], '60')
                self.assertEqual(len(server.requests), 1)
                self.assertLess(time.monotonic() - started, .2)

    def test_repeated_429_cannot_extend_the_request_deadline(self):
        with TransportServer([(429, {'error': 'rate_limited'})] * 20) as server:
            started = time.monotonic()
            with self.assertRaises(urllib.error.HTTPError) as caught:
                fixture['request_json'](server.base, '/page', timeout_seconds=.9)
            self.assertEqual(caught.exception.code, 429)
            self.assertEqual(len(server.requests), 3)
            self.assertLess(time.monotonic() - started, 1)

    def test_real_poll_wait_sleeps_between_nonmatching_reads(self):
        calls = []
        async def read(remaining):
            calls.append(time.monotonic())
            return {'events': [{'match': len(calls) == 4}]}
        result, _ = asyncio.run(fixture['wait_stock_projected'](
            read, lambda event: event['match'], 'missing'))
        self.assertTrue(result['match'])
        delays = [b - a for a, b in zip(calls, calls[1:])]
        for actual, floor in zip(delays, (.25, .5, 1)):
            self.assertGreaterEqual(actual, floor - .01)

    def test_poll_429_retry_uses_its_original_five_second_budget(self):
        with TransportServer([(429, {'error': 'rate_limited'}, {'Retry-After': '60'}),
                              (200, {'events': [{'match': True}]})]) as server:
            async def read(remaining):
                return await asyncio.to_thread(fixture['request_json'], server.base,
                    '/page', timeout_seconds=min(15, remaining))
            with self.assertRaises(urllib.error.HTTPError) as caught:
                asyncio.run(fixture['wait_stock_projected'](read, lambda event: True, 'missing'))
            self.assertEqual(caught.exception.code, 429)
            self.assertEqual(len(server.requests), 1)


class StockTransportContracts(unittest.TestCase):
    def test_v3_action_does_not_spend_a_topology_read_before_submission(self):
        # Run the actual nested helper without importing Hermes or starting
        # Wrangler. The old helper spent a GET here and hit this real HTTP 429.
        tree = ast.parse(FIXTURE.read_text())
        action = next(node for node in ast.walk(tree)
                      if isinstance(node, ast.AsyncFunctionDef) and node.name == 'app_action')
        accepted = {'type': 'message_accepted'}
        with TransportServer([(201, accepted)]) as writes, TransportServer([
                (429, {'error': 'rate_limited'}, {'Retry-After': '60'})]) as reads:
            async def topology():
                return await asyncio.to_thread(fixture['request_json'], reads.base, '/conversations')

            namespace = {**fixture, 'base_url': writes.base, 'action_path': '/actions',
                         'conversation_roots': {'child': 'root'}, 'topology': topology}
            exec(compile(ast.Module(body=[action], type_ignores=[]), str(FIXTURE), 'exec'), namespace)
            with self.assertRaises(urllib.error.HTTPError) as refused:
                asyncio.run(topology())
            self.assertEqual(refused.exception.code, 429)
            payload = {'type': 'send_text', 'channelId': 'child', 'clientMessageId': 'same-id', 'text': 'fixture'}
            result = asyncio.run(namespace['app_action'](payload))
            self.assertEqual(result, (201, accepted))
            self.assertEqual(len(reads.requests), 1)  # Only the explicit negative control.
            self.assertEqual([(method, path) for method, path, *_rest in writes.requests], [('POST', '/actions')])
            self.assertEqual(json.loads(writes.requests[0][2]),
                             {**payload, 'channelId': 'root', 'conversationId': 'child'})
            self.assertEqual(payload['channelId'], 'child')

    loss = (500, b'Error: Network connection lost.\n    at async Object.fetch (core:entry:1:1)')
    gateway = '/v1/relay/gateways/gw-owned'
    channels = gateway + '/channels'
    channel = channels + '/owned-channel'
    devices = gateway + '/devices'
    device_id = '00000000-0000-4000-8000-000000000001'

    def delete(self, server, **kwargs):
        return fixture['request_json_result'](server.base, self.channel, method='DELETE',
            reconcile=fixture['reconcile_channel_delete'](self.channels, 'owned-channel'), **kwargs)

    def register(self, server, *, state_only=False):
        return fixture['request_json_result'](server.base, self.devices, method='POST',
            payload={'deviceId': self.device_id}, bearer='synthetic-bearer',
            reconcile=fixture['reconcile_device_registration'](
                self.gateway, self.device_id, state_only=state_only))

    def actions(self):
        common = {'protocolVersion': 2, 'gatewayId': 'gw-owned', 'channelId': 'owned-channel'}
        receipt = {'bufferId': 'saved-buffer', 'eventId': 'saved-event', 'sequence': 7}
        for action, result, status in [
            ({'type': 'send_text', 'clientMessageId': 'owned-message', 'text': 'synthetic text'},
             {'type': 'message_accepted', 'messageId': 'owned-message', **receipt}, 201),
            ({'type': 'answer_prompt', 'answerId': 'owned-answer', 'promptId': 'owned-prompt',
              'promptMessageId': 'prompt-message', 'optionId': 'c1'},
             {'type': 'prompt_answer_accepted', 'answerId': 'owned-answer', 'promptId': 'owned-prompt',
              'promptMessageId': 'prompt-message', 'optionId': 'c1', 'state': 'submitted', **receipt}, 202),
            ({'type': 'stop_run', 'clientActionId': 'owned-stop'},
             {'type': 'stop_requested', 'clientActionId': 'owned-stop', 'state': 'requested'}, 202),
        ]:
            yield {'channelId': 'owned-channel', **action}, (status, {**common, **result})

    def action(self, server, payload):
        return fixture['stock_app_action'](server.base, self.gateway + '/actions?protocolVersion=2', payload)

    def test_action_applied_then_lost_returns_saved_result_without_replay(self):
        for payload, result in self.actions():
            proof = {'action': payload, 'result': list(result)}
            output = io.StringIO()
            with self.subTest(action=payload['type']), TransportServer([self.loss, (200, proof)]) as server:
                with contextlib.redirect_stdout(output):
                    self.assertEqual(self.action(server, payload), result)
                self.assertEqual([r[0] for r in server.requests], ['POST', 'GET'])
                query = parse_qs(urlsplit(server.requests[1][1]).query)
                id_key = {'send_text': 'clientMessageId', 'answer_prompt': 'answerId', 'stop_run': 'clientActionId'}[payload['type']]
                self.assertEqual(query, {'gatewayId': ['gw-owned'], 'channelId': ['owned-channel'],
                                        'type': [payload['type']], 'id': [payload[id_key]]})
            self.assertEqual(json.loads(output.getvalue()), {'qualification': 'dev_proxy_reconcile',
                'method': 'POST', 'route': '/v1/relay/gateways/{gateway}/actions', 'verdict': 'applied'})

    def test_action_not_applied_replays_exact_payload_once(self):
        for payload, result in self.actions():
            with self.subTest(action=payload['type']), TransportServer([
                    self.loss, (200, {'action': None, 'result': None}), result]) as server:
                with contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(self.action(server, payload), result)
                self.assertEqual([r[0] for r in server.requests], ['POST', 'GET', 'POST'])
                self.assertEqual(server.requests[0], server.requests[2])

    def test_action_unprovable_keeps_original_loss_without_replay(self):
        for payload, result in self.actions():
            for proof in [(403, {'error': 'forbidden'}), self.loss, (200, {}),
                          (200, {'action': payload, 'result': None}),
                          (200, {'action': {**payload, 'channelId': 'foreign'}, 'result': list(result)}),
                          (200, {'action': None, 'result': list(result)}),
                          (200, {'action': payload, 'result': [200, result[1]]}),
                          (200, {'action': payload, 'result': [result[0], {}]})]:
                with self.subTest(action=payload['type'], proof=proof), TransportServer([self.loss, proof]) as server:
                    with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(fixture['DevProxyTransportLost']) as caught:
                        self.action(server, payload)
                    self.assertEqual((caught.exception.method, caught.exception.path, caught.exception.status),
                                     ('POST', self.gateway + '/actions?protocolVersion=2', 500))
                    self.assertEqual([r[0] for r in server.requests], ['POST', 'GET'])

    def test_action_second_loss_fails_without_another_read_or_replay(self):
        for payload, _result in self.actions():
            with self.subTest(action=payload['type']), TransportServer([
                    self.loss, (200, {'action': None, 'result': None}), self.loss]) as server:
                with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(fixture['DevProxyTransportLost']):
                    self.action(server, payload)
                self.assertEqual([r[0] for r in server.requests], ['POST', 'GET', 'POST'])
                self.assertEqual(server.requests[0], server.requests[2])

    def test_action_read_failure_retains_the_original_error_object(self):
        payload, _result = next(self.actions())
        original = fixture['DevProxyTransportLost']('POST', self.gateway + '/actions?protocolVersion=2', 500)
        parse = main_globals['relay_response_object']
        def classify(raw, method, path, status, content_type):
            if method == 'POST':
                raise original
            return parse(raw, method, path, status, content_type)
        with TransportServer([self.loss, self.loss]) as server:
            with patch.dict(main_globals, {'relay_response_object': classify}), contextlib.redirect_stdout(io.StringIO()):
                with self.assertRaises(fixture['DevProxyTransportLost']) as caught:
                    self.action(server, payload)
            self.assertIs(caught.exception, original)
            self.assertEqual([r[0] for r in server.requests], ['POST', 'GET'])

    def test_action_reconcile_cannot_extend_original_deadline(self):
        payload, result = next(self.actions())
        elapsed = 0
        clock = main_globals['time'].monotonic
        parse = main_globals['relay_response_object']
        def classify(raw, method, path, status, content_type):
            nonlocal elapsed
            value = parse(raw, method, path, status, content_type)
            if method == 'GET':
                elapsed = 16
            return value
        for proof in ({'action': None, 'result': None}, {'action': payload, 'result': list(result)}):
            elapsed = 0
            with self.subTest(proof=proof), TransportServer([self.loss, (200, proof)]) as server:
                with patch.object(main_globals['time'], 'monotonic', side_effect=lambda: clock() + elapsed), \
                     patch.dict(main_globals, {'relay_response_object': classify}), contextlib.redirect_stdout(io.StringIO()):
                    with self.assertRaises(fixture['DevProxyTransportLost']):
                        self.action(server, payload)
                self.assertEqual([r[0] for r in server.requests], ['POST', 'GET'])

    def test_action_json_errors_and_unclassified_losses_do_not_reconcile(self):
        payload, _result = next(self.actions())
        for reply in [(409, {'error': 'channel_archived'}), (500, {'error': 'temporarily_unavailable'}),
                      (500, b'Error: unrelated'), (500, b'<html>Error: Network connection lost.</html>')]:
            with self.subTest(reply=reply), TransportServer([reply]) as server:
                if isinstance(reply[1], bytes):
                    with self.assertRaises(fixture['NonJsonRelayResponse']) as caught:
                        self.action(server, payload)
                    self.assertNotIsInstance(caught.exception, fixture['DevProxyTransportLost'])
                else:
                    self.assertEqual(self.action(server, payload), reply)
                self.assertEqual([r[0] for r in server.requests], ['POST'])

    def test_non_json_500_is_typed_and_safe(self):
        for helper in ('request_json_result', 'request_json'):
            with self.subTest(helper=helper), TransportServer([(500, b'synthetic-secret /private/file')]) as server:
                with self.assertRaises(fixture['NonJsonRelayResponse']) as caught:
                    fixture[helper](server.base, self.channel, method='DELETE')
                error = caught.exception
                self.assertEqual((error.method, error.path, error.status), ('DELETE', self.channel, 500))
                self.assertNotIn('synthetic-secret', str(error))
                self.assertNotIn('/private/file', str(error))
                self.assertNotIn('owned-channel', str(error))
                self.assertEqual(len(server.requests), 1)

    def test_non_object_errors_and_near_signatures_never_recover(self):
        for body in (b'null', b'[]', b'"Error: Network connection lost."', b'\xff',
                     b'<html>Error: Network connection lost.</html>',
                     b'Error: Network connection lost. extra', b'Error: unrelated'):
            with self.subTest(body=body), TransportServer([(500, body)]) as server:
                with self.assertRaises(fixture['NonJsonRelayResponse']) as caught:
                    self.delete(server)
                self.assertNotIsInstance(caught.exception, fixture['DevProxyTransportLost'])
                self.assertEqual(len(server.requests), 1)

    def test_deleted_channel_returns_applied_without_replay_and_logs_safe_route(self):
        output = io.StringIO()
        with TransportServer([self.loss, (200, {'channels': []})]) as server:
            with contextlib.redirect_stdout(output):
                self.assertEqual(self.delete(server), (204, {}))
            self.assertEqual([r[:2] for r in server.requests], [('DELETE', self.channel), ('GET', self.channels)])
        self.assertEqual(json.loads(output.getvalue()), {
            'qualification': 'dev_proxy_reconcile', 'method': 'DELETE',
            'route': '/v1/relay/gateways/{gateway}/channels/{channel}', 'verdict': 'applied'})

    def test_present_channel_replays_once_and_returns_real_204_or_parent_409(self):
        for reply in ((204, b''), (409, {'error': 'channel_has_children'})):
            with self.subTest(reply=reply), TransportServer([
                    self.loss, (200, {'channels': [{'channelId': 'owned-channel'}]}), reply]) as server:
                output = io.StringIO()
                with contextlib.redirect_stdout(output):
                    result = self.delete(server)
                self.assertEqual(result, (reply[0], {} if reply[0] == 204 else reply[1]))
                self.assertEqual([r[0] for r in server.requests], ['DELETE', 'GET', 'DELETE'])
                self.assertEqual(server.requests[0], server.requests[2])
                self.assertEqual(json.loads(output.getvalue())['verdict'], 'not_applied')

    def test_unprovable_read_never_replays(self):
        for read in ((403, {'error': 'forbidden'}), (200, {'channels': None}),
                     (200, {'channels': [{}]}), (500, b'private failure'), self.loss):
            with self.subTest(read=read), TransportServer([self.loss, read]) as server:
                output = io.StringIO()
                with contextlib.redirect_stdout(output), self.assertRaises(fixture['DevProxyTransportLost']) as caught:
                    self.delete(server)
                self.assertEqual(caught.exception.path, self.channel)
                self.assertEqual([r[0] for r in server.requests], ['DELETE', 'GET'])
                self.assertEqual(json.loads(output.getvalue())['verdict'], 'unknown')

    def test_broken_reconcile_read_keeps_original_typed_loss(self):
        with TransportServer([self.loss, (200, {'channels': []})], truncate_read=True) as server:
            with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(fixture['DevProxyTransportLost']) as caught:
                self.delete(server)
            self.assertEqual(caught.exception.path, self.channel)
            self.assertEqual([r[0] for r in server.requests], ['DELETE', 'GET'])

    def test_second_loss_stops_without_a_second_read_or_third_write(self):
        with TransportServer([self.loss, (200, {'channels': [{'channelId': 'owned-channel'}]}), self.loss]) as server:
            output = io.StringIO()
            with contextlib.redirect_stdout(output), self.assertRaises(fixture['DevProxyTransportLost']):
                self.delete(server)
            self.assertEqual([r[0] for r in server.requests], ['DELETE', 'GET', 'DELETE'])
            self.assertEqual(len(output.getvalue().splitlines()), 1)

    def test_device_active_state_only_returns_applied_without_replay(self):
        with TransportServer([self.loss, (200, {'events': [], 'nextCursor': 0})]) as server:
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(self.register(server, state_only=True), (201, {}))
            self.assertEqual([r[0] for r in server.requests], ['POST', 'GET'])
            query = parse_qs(urlsplit(server.requests[1][1]).query)
            self.assertEqual(query, {'deviceId': [self.device_id], 'after': ['0'], 'limit': ['1']})

    def test_device_missing_with_access_replays_exact_payload_once(self):
        registered = {'protocolVersion': 2, 'deviceId': self.device_id,
                      'createdAt': 123, 'deviceGeneration': 'synthetic-generation'}
        with TransportServer([self.loss, (404, {'error': 'not_found'}),
                              (200, {'gatewayId': 'gw-owned'}), (201, registered)]) as server:
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(self.register(server), (201, registered))
            self.assertEqual([r[0] for r in server.requests], ['POST', 'GET', 'GET', 'POST'])
            self.assertEqual(server.requests[0], server.requests[3])
            self.assertEqual(json.loads(server.requests[3][2]), {'deviceId': self.device_id})
            self.assertTrue(all(r[3] == 'Bearer synthetic-bearer' for r in server.requests))

    def test_device_existing_generation_unknown_never_replays(self):
        with TransportServer([self.loss, (200, {'events': [], 'nextCursor': 0})]) as server:
            with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(fixture['DevProxyTransportLost']):
                self.register(server)
            self.assertEqual([r[0] for r in server.requests], ['POST', 'GET'])

    def test_device_404_without_gateway_access_is_unknown(self):
        with TransportServer([self.loss, (404, {'error': 'not_found'}),
                              (404, {'error': 'not_found'})]) as server:
            with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(fixture['DevProxyTransportLost']):
                self.register(server, state_only=True)
            self.assertEqual([r[0] for r in server.requests], ['POST', 'GET', 'GET'])

    def retire_at_call_site(self, server, index):
        # Execute each real proof call site: recovery tests must also catch a
        # missing opt-in on either device rotation or baseline retirement.
        tree = ast.parse(FIXTURE.read_text())
        calls = [node for node in ast.walk(tree) if isinstance(node, ast.Await)
                 and isinstance(node.value, ast.Call)
                 and ast.unparse(node.value.func) == 'asyncio.to_thread'
                 and any(key.arg == 'method' and isinstance(key.value, ast.Constant)
                         and key.value.value == 'DELETE' for key in node.value.keywords)
                 and '/devices/' in ast.unparse(node)]
        self.assertEqual(len(calls), 2)
        function = ast.AsyncFunctionDef(name='retire', args=ast.arguments(
            posonlyargs=[], args=[], kwonlyargs=[], kw_defaults=[], defaults=[]),
            body=[ast.Return(value=calls[index])], decorator_list=[])
        namespace = {**fixture, 'base_url': server.base, 'gateway_id': 'gw-owned',
                     'default_gateway_id': 'gw-owned', 'baseline_device_id': self.device_id,
                     'default_device_id': self.device_id}
        module = ast.fix_missing_locations(ast.Module(body=[function], type_ignores=[]))
        exec(compile(module, str(FIXTURE), 'exec'), namespace)
        return asyncio.run(namespace['retire']())

    def test_device_delete_applied_then_lost_reconciles_both_proof_call_sites(self):
        for index in range(2):
            with self.subTest(index=index), TransportServer([
                    self.loss, (404, {'error': 'not_found'}),
                    (200, {'gatewayId': 'gw-owned'})]) as server:
                output = io.StringIO()
                with contextlib.redirect_stdout(output):
                    self.assertEqual(self.retire_at_call_site(server, index), (204, {}))
                self.assertEqual([r[0] for r in server.requests], ['DELETE', 'GET', 'GET'])
                self.assertTrue(all(r[3] == 'Bearer stock-hermes-test-identity' for r in server.requests))
                event = json.loads(output.getvalue())
                self.assertEqual(event, {'qualification': 'dev_proxy_reconcile', 'method': 'DELETE',
                    'route': '/v1/relay/gateways/{gateway}/devices/{device}', 'verdict': 'applied'})
                self.assertNotIn(self.device_id, output.getvalue())

    def test_device_delete_not_applied_replays_original_once(self):
        for index in range(2):
            with self.subTest(index=index), TransportServer([
                    self.loss, (200, {'events': [], 'nextCursor': 0}), (204, {})]) as server:
                with contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(self.retire_at_call_site(server, index), (204, {}))
                self.assertEqual([r[0] for r in server.requests], ['DELETE', 'GET', 'DELETE'])
                self.assertEqual(server.requests[0], server.requests[2])

    def test_device_delete_late_original_commit_reconciles_replay_404(self):
        # The first DELETE is still running when the presence read returns.
        # It commits before replay enters; replay's 404 alone is not evidence.
        with TransportServer([self.loss, (200, {'events': [], 'nextCursor': 0}),
                              (404, {'error': 'not_found'}),
                              (404, {'error': 'not_found'}),
                              (200, {'gatewayId': 'gw-owned'})]) as server:
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                self.assertEqual(self.retire_at_call_site(server, 0), (204, {}))
            self.assertEqual([r[0] for r in server.requests], ['DELETE', 'GET', 'DELETE', 'GET', 'GET'])
            self.assertEqual(server.requests[0], server.requests[2])
            self.assertEqual([json.loads(line)['verdict'] for line in output.getvalue().splitlines()],
                             ['not_applied', 'applied'])

    def test_device_delete_replay_404_with_denied_access_stays_unknown(self):
        with TransportServer([self.loss, (200, {'events': [], 'nextCursor': 0}),
                              (404, {'error': 'not_found'}),
                              (404, {'error': 'not_found'}),
                              (404, {'error': 'not_found'})]) as server:
            output = io.StringIO()
            with contextlib.redirect_stdout(output), self.assertRaises(fixture['DevProxyTransportLost']):
                self.retire_at_call_site(server, 0)
            self.assertEqual([r[0] for r in server.requests], ['DELETE', 'GET', 'DELETE', 'GET', 'GET'])
            self.assertEqual([json.loads(line)['verdict'] for line in output.getvalue().splitlines()],
                             ['not_applied', 'unknown'])

    def test_channel_delete_late_original_commit_uses_the_same_bounded_recovery(self):
        with TransportServer([self.loss, (200, {'channels': [{'channelId': 'owned-channel'}]}),
                              (404, {'error': 'not_found'}), (200, {'channels': []})]) as server:
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                self.assertEqual(self.delete(server), (204, {}))
            self.assertEqual([r[0] for r in server.requests], ['DELETE', 'GET', 'DELETE', 'GET'])
            self.assertEqual(server.requests[0], server.requests[2])
            self.assertEqual([json.loads(line)['verdict'] for line in output.getvalue().splitlines()],
                             ['not_applied', 'applied'])

    def test_device_delete_ordinary_404_is_not_reconciled(self):
        with TransportServer([(404, {'error': 'not_found'})]) as server:
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                self.assertEqual(self.retire_at_call_site(server, 0), (404, {'error': 'not_found'}))
            self.assertEqual([r[0] for r in server.requests], ['DELETE'])
            self.assertEqual(output.getvalue(), '')

    def test_device_delete_unprovable_absence_never_replays(self):
        for replies in [
                [(404, {'error': 'not_found'}), (404, {'error': 'not_found'})],
                [(404, {'error': 'not_found'}), (200, {'gatewayId': 'foreign'})],
                [(200, {'events': [], 'nextCursor': True})],
                [(200, {'events': 'invalid', 'nextCursor': 0})],
                [(500, {'error': 'internal_error'})]]:
            with self.subTest(replies=replies), TransportServer([self.loss, *replies]) as server:
                output = io.StringIO()
                with contextlib.redirect_stdout(output), self.assertRaises(fixture['DevProxyTransportLost']):
                    self.retire_at_call_site(server, 0)
                self.assertEqual(sum(r[0] == 'DELETE' for r in server.requests), 1)
                self.assertEqual(json.loads(output.getvalue())['verdict'], 'unknown')

    def test_device_delete_second_loss_keeps_unknown_without_more_reads(self):
        with TransportServer([self.loss, (200, {'events': [], 'nextCursor': 0}), self.loss]) as server:
            with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(fixture['DevProxyTransportLost']):
                self.retire_at_call_site(server, 0)
            self.assertEqual([r[0] for r in server.requests], ['DELETE', 'GET', 'DELETE'])

    def test_mutation_without_strategy_and_get_never_replay(self):
        for method, path in (('POST', self.gateway + '/messages'), ('GET', self.channels)):
            with self.subTest(method=method), TransportServer([self.loss]) as server:
                with self.assertRaises(fixture['DevProxyTransportLost']):
                    fixture['request_json'](server.base, path, method=method)
                self.assertEqual(len(server.requests), 1)

    def test_head_error_and_get_with_strategy_never_replay(self):
        for method in ('GET', 'HEAD'):
            with self.subTest(method=method), TransportServer([self.loss]) as server:
                with self.assertRaises(fixture['NonJsonRelayResponse']):
                    fixture['request_json_result'](server.base, self.channels, method=method,
                        reconcile=fixture['reconcile_channel_delete'](self.channels, 'owned-channel'))
                self.assertEqual(len(server.requests), 1)

    def test_json_errors_keep_their_status_and_never_reconcile(self):
        for reply in ((409, {'error': 'channel_has_children'}), (500, {'error': 'temporarily_unavailable'})):
            with self.subTest(reply=reply), TransportServer([reply]) as server:
                self.assertEqual(self.delete(server), reply)
                self.assertEqual(len(server.requests), 1)

    def test_profile_version_and_value_prove_applied_or_one_replay(self):
        path = self.devices + '/' + self.device_id + '/capability-profile?protocolVersion=2&accept=private_media'
        for revision, caps, writes in ((1, ['private_media'], 1), (0, [], 2), (2, [], 1)):
            profile = {'protocolVersion': 2, 'deviceId': self.device_id, 'deviceGeneration': 'generation',
                       'capabilityRevision': revision, 'capabilities': caps}
            applied = {**profile, 'capabilityRevision': 1, 'capabilities': ['private_media'], 'changed': True}
            responses = [self.loss, (200, profile)] + ([(200, applied)] if writes == 2 else [])
            with self.subTest(revision=revision), TransportServer(responses) as server:
                def invoke():
                    return fixture['request_json_result'](server.base, path, method='PUT',
                        payload={'deviceGeneration': 'generation', 'expectedRevision': 0, 'capabilities': ['private_media']},
                        reconcile=fixture['reconcile_capability_profile'](
                            path, self.device_id, 'generation', 0, ['private_media']))
                with contextlib.redirect_stdout(io.StringIO()):
                    if revision == 2:
                        with self.assertRaises(fixture['DevProxyTransportLost']):
                            invoke()
                    else:
                        self.assertEqual(invoke(), (200, applied))
                self.assertEqual(sum(r[0] == 'PUT' for r in server.requests), writes)
                if writes == 2:
                    self.assertEqual(server.requests[0], server.requests[2])


# Deliberate negative control: exact former predicate-before-deadline order and
# unbounded-by-remaining15s page read. Default tests call the REAL corrected helper.
corrected_projected = fixture['wait_stock_projected']


async def old_projected(read_page, predicate, message, trace=None, *, after_cursor=None):
    if after_cursor is not None:
        # This negative control isolates the original deadline-order defect;
        # cursor progression has its own explicit control below.
        return await corrected_projected(read_page, predicate, message, trace, after_cursor=after_cursor)
    deadline = asyncio.get_running_loop().time() + 5
    while True:
        page = await read_page(15)
        events = page.get('events')
        if isinstance(events, list):
            match = next((event for event in events if isinstance(event, dict) and predicate(event)), None)
            if match is not None:
                return match, page
        if asyncio.get_running_loop().time() >= deadline:
            raise AssertionError(message)
        await asyncio.sleep(.02)


async def old_cursor_projected(read_page, predicate, message, trace=None, *, after_cursor=None):
    # Former call-site behavior repeatedly queried the fixed registration floor.
    return await corrected_projected(lambda remaining: read_page(remaining, after_cursor),
                                     predicate, message, trace)


class StockCapacityRetryContracts(unittest.TestCase):
    def verify_attempts(self, count, *, duplicate_id=False, bad_refusal=False,
                        failed_final=False):
        # Exercise the proof's actual assertions. The transport holds the first
        # refusal until capacity is restored, so exactly one fresh-ID retry runs.
        tree = ast.parse(FIXTURE.read_text())
        owner = next(node for node in ast.walk(tree) if isinstance(node, ast.Try)
                     and any(isinstance(child, ast.Assign)
                             and any(isinstance(target, ast.Name) and target.id == 'capacity_frames'
                                     for target in child.targets) for child in node.body))
        start = next(index for index, node in enumerate(owner.body)
                     if isinstance(node, ast.Assign)
                     and any(isinstance(target, ast.Name) and target.id == 'capacity_frames'
                             for target in node.targets))
        end = next(index for index, node in enumerate(owner.body[start:], start)
                   if isinstance(node, ast.Assign)
                   and any(isinstance(target, ast.Name) and target.id == 'capacity_history'
                           for target in node.targets))
        action = {'op': 'send', 'content': 'synthetic-capacity-send'}
        refusal = {'success': False, 'code': 'capacity_unavailable',
                   'effect': 'not_applied', 'retryable': True}
        results = [(dict(action), dict(refusal)) for _ in range(count - 1)]
        results.append((dict(action), {'success': not failed_final}))
        if bad_refusal:
            results[0][1]['effect'] = 'unknown'
        frames = [{'requestId': str(index), 'action': dict(action)} for index in range(count)]
        if duplicate_id:
            frames[-1]['requestId'] = frames[0]['requestId']
        namespace = {**fixture, 'capacity_start': 0, 'capacity_text': action['content'],
                     'linked_transport': SimpleNamespace(outbound_frames=frames, results=results)}
        module = ast.Module(body=owner.body[start:end], type_ignores=[])
        exec(compile(module, str(FIXTURE), 'exec'), namespace)

    def test_first_retry_succeeds(self):
        self.verify_attempts(2)

    def test_second_retry_after_capacity_release_fails(self):
        with self.assertRaises(AssertionError):
            self.verify_attempts(3)

    def test_missing_refusal_or_exceeded_retry_budget_fails(self):
        for count in (1, 4):
            with self.subTest(count=count), self.assertRaises(AssertionError):
                self.verify_attempts(count)

    def test_duplicate_request_id_fails(self):
        with self.assertRaises(AssertionError):
            self.verify_attempts(2, duplicate_id=True)

    def test_unknown_refusal_effect_fails(self):
        with self.assertRaises(AssertionError):
            self.verify_attempts(2, bad_refusal=True)

    def test_failed_final_attempt_fails(self):
        with self.assertRaises(AssertionError):
            self.verify_attempts(2, failed_final=True)


class StockFixtureContracts(unittest.TestCase):
    def test_linked_reaction_proves_a_new_edit_after_lifecycle_already_reacted(self):
        tree = ast.parse(FIXTURE.read_text())
        helpers = [next(node for node in ast.walk(tree)
                        if isinstance(node, ast.AsyncFunctionDef) and node.name == name)
                   for name in ('before_projection_action', 'wait_projected')]
        owner = next(node for node in ast.walk(tree) if isinstance(node, ast.Try)
                     and any(isinstance(child, ast.Assign)
                             and 'projected_reaction' in ast.unparse(child.targets)
                             for child in node.body))
        index = next(i for i, node in enumerate(owner.body)
                     if isinstance(node, ast.Assign) and 'projected_reaction' in ast.unparse(node.targets))
        flow = ast.parse('async def flow():\n    projection_cursor = 66\n').body[0]
        flow.body += helpers + owner.body[index - 3:index + 1]
        flow.body += ast.parse('def result():\n    return projected_reaction\n').body[0].body
        module = ast.fix_missing_locations(ast.Module(body=[flow], type_ignores=[]))
        async def check():
            loop = asyncio.get_running_loop()
            original_time = loop.time
            elapsed = 0
            reacted = True  # Stock's original inbound lifecycle already added ✅.
            triggered = False
            rows = []
            calls = []
            target = str(fixture['uuid'].uuid5(fixture['uuid'].NAMESPACE_URL, 'linked-child-user'))
            async def react(_chat, message, emoji, remove=False):
                nonlocal reacted, triggered
                calls.append(remove)
                triggered = not remove
                if reacted != (not remove):
                    reacted = not remove
                    rows.append({'sequence': 67 + len(rows), 'messageId': message,
                        'conversationId': 'child', 'type': 'message_edited',
                        'metadata': {'reactions': [{'actor': 'hermes', 'emoji': emoji}] if reacted else []}})
                return True
            def request(_base, path, **_kwargs):
                nonlocal elapsed
                cursor = int(parse_qs(urlsplit(path).query)['after'][0])
                events = [row for row in rows if row['sequence'] > cursor]
                if triggered and not events:
                    elapsed = 6
                return {'kind': 'events' if events else 'empty', 'events': events,
                        'nextCursor': events[-1]['sequence'] if events else cursor}
            async def inline(function, *args, **kwargs):
                return function(*args, **kwargs)
            namespace = {**fixture, 'base_url': 'http://127.0.0.1',
                         'event_path': lambda cursor: '/events?after=' + str(cursor),
                         'request_json': request, 'final_trace': None,
                         'linked_adapter': SimpleNamespace(_react=react),
                         'child_event': SimpleNamespace(source=SimpleNamespace(chat_id='root')),
                         'active_root': {'channelId': 'unrelated'}}
            exec(compile(module, str(FIXTURE), 'exec'), namespace)
            with patch.object(loop, 'time', side_effect=lambda: original_time() + elapsed), \
                    patch.object(asyncio, 'to_thread', side_effect=inline):
                event = await namespace['flow']()
            self.assertEqual(calls, [True, False])
            self.assertEqual(event['messageId'], target)
            self.assertEqual(event['sequence'], 68)
        with tempfile.TemporaryDirectory(dir=FIXTURE.parent) as parent, \
                patch.dict(os.environ, {'HERMES_STOCK_FAILURE_ROOT': str(Path(parent).resolve())}), \
                contextlib.redirect_stderr(io.StringIO()):
            asyncio.run(check())

    def test_linked_answer_captures_tail_before_trigger_with_separate_setup_budget(self):
        tree = ast.parse(FIXTURE.read_text())
        helpers = [next(node for node in ast.walk(tree)
                        if isinstance(node, ast.AsyncFunctionDef) and node.name == name)
                   for name in ('before_projection_action', 'wait_projected')]
        # Run the actual capture + answer statements, preserving their order.
        owner = next(node for node in ast.walk(tree) if isinstance(node, ast.Try)
                     and any(isinstance(child, ast.Assign)
                             and 'choice_status' in ast.unparse(child.targets)
                             for child in node.body))
        index = next(i for i, node in enumerate(owner.body)
                     if isinstance(node, ast.Assign) and 'choice_status' in ast.unparse(node.targets))
        flow = ast.parse('async def flow():\n    projection_cursor = 12\n').body[0]
        flow.body += helpers + owner.body[index - 1:index + 1]
        flow.body += ast.parse("async def result():\n    return await wait_projected(lambda event: event.get('ack') is True, 'ack_missing')\n").body[0].body
        module = ast.fix_missing_locations(ast.Module(body=[flow], type_ignores=[]))
        async def check():
            loop = asyncio.get_running_loop()
            original_time = loop.time
            elapsed = 0
            triggered = False
            reads = []
            def request(_base, path, **_kwargs):
                nonlocal elapsed
                cursor = int(parse_qs(urlsplit(path).query)['after'][0])
                reads.append((triggered, cursor))
                if triggered:
                    elapsed += 3.7
                    return {'kind': 'events', 'events': [{'sequence': 84, 'ack': True}], 'nextCursor': 84}
                if cursor == 12:
                    elapsed += 3.7
                    return {'kind': 'events', 'events': [{'sequence': seq} for seq in range(13, 84)], 'nextCursor': 83}
                return {'kind': 'empty', 'events': [], 'nextCursor': cursor}
            async def answer(*_args):
                nonlocal triggered
                self.assertEqual(reads, [(False, 12), (False, 83)])
                triggered = True
                return 202, {'state': 'submitted'}, {}
            async def inline(function, *args, **kwargs):
                return function(*args, **kwargs)
            namespace = {**fixture, 'base_url': 'http://127.0.0.1',
                         'event_path': lambda cursor: '/events?after=' + str(cursor),
                         'request_json': request, 'final_trace': None,
                         'answer_prompt': answer, 'clarify_event': {}, 'clarify_prompt_id': 'owned'}
            exec(compile(module, str(FIXTURE), 'exec'), namespace)
            with patch.object(loop, 'time', side_effect=lambda: original_time() + elapsed), \
                    patch.object(asyncio, 'to_thread', side_effect=inline):
                event, _ = await namespace['flow']()
            self.assertEqual(event['sequence'], 84)
            self.assertEqual(reads, [(False, 12), (False, 83), (True, 83)])
            self.assertEqual(elapsed, 7.4)  # Each slow read belongs to its own phase.
        asyncio.run(check())

    def test_pre_action_cursor_failures_retain_content_free_phase_diagnostics(self):
        for outcome in ('late', 'invalid', 'error'):
            with self.subTest(outcome=outcome), tempfile.TemporaryDirectory(dir=FIXTURE.parent) as parent:
                async def check():
                    loop = asyncio.get_running_loop()
                    original_time = loop.time
                    elapsed = 0
                    async def read(_remaining, cursor):
                        nonlocal elapsed
                        if outcome == 'error':
                            raise ValueError('private-pre-action-canary')
                        if outcome == 'late':
                            elapsed = 16
                        return {'kind': 'empty', 'events': [],
                                'nextCursor': cursor + int(outcome == 'invalid')}
                    with patch.object(loop, 'time', side_effect=lambda: original_time() + elapsed):
                        await fixture['stock_cursor_before_action'](read, after_cursor=12)
                with patch.dict(os.environ, {'HERMES_STOCK_FAILURE_ROOT': str(Path(parent).resolve())}), \
                        contextlib.redirect_stderr(io.StringIO()):
                    with self.assertRaises(ValueError if outcome == 'error' else AssertionError):
                        asyncio.run(check())
                files = list(Path(parent).rglob('diagnostics.json'))
                self.assertEqual(len(files), 1)
                raw = files[0].read_text()
                self.assertNotIn('private-pre-action-canary', raw)
                value = json.loads(raw)
                self.assertEqual(value['phase'], 'projection_cursor')
                self.assertEqual(value['deadlineSeconds'], 15)
                self.assertEqual(value['polls'][0]['afterCursor'], 12)
                self.assertFalse(value['observed']['matched'])
                self.assertEqual(value['errorType'], 'ValueError' if outcome == 'error' else 'AssertionError')

    def test_pre_action_cursor_observes_ack_with_a_slow_first_page(self):
        # Exercise the real linked-control wrapper: advancing within one wait
        # cannot recover the budget already spent decrypting old history.
        tree = ast.parse(FIXTURE.read_text())
        wrapper = next(node for node in ast.walk(tree)
                       if isinstance(node, ast.AsyncFunctionDef) and node.name == 'wait_projected')
        reads = []
        async def check():
            loop = asyncio.get_running_loop()
            original_time = loop.time
            elapsed = 0
            def request(_base, path, **_kwargs):
                nonlocal elapsed
                cursor = int(parse_qs(urlsplit(path).query)['after'][0])
                reads.append(cursor)
                # The failing gate spent 3.7s on cursor 12 -> 83, then its
                # second read crossed 5s. A fresh cursor includes the ACK in
                # the same slow first response, inside the original deadline.
                elapsed += 3.7 if len(reads) == 1 else 1.2
                rows = ([{'sequence': seq} for seq in range(13, 84)]
                        if cursor == 12 else [{'sequence': 84, 'ack': True}])
                return {'kind': 'events', 'events': rows, 'nextCursor': rows[-1]['sequence']}
            async def inline(function, *args, **kwargs):
                return function(*args, **kwargs)
            namespace = {**fixture, 'base_url': 'http://127.0.0.1',
                         'event_path': lambda cursor: '/events?after=' + str(cursor),
                         'registration_floor': 12, 'projection_cursor': 83,
                         'request_json': request, 'final_trace': None}
            exec(compile(ast.Module(body=[wrapper], type_ignores=[]), str(FIXTURE), 'exec'), namespace)
            with patch.object(loop, 'time', side_effect=lambda: original_time() + elapsed), \
                    patch.object(asyncio, 'to_thread', side_effect=inline):
                event, _ = await namespace['wait_projected'](
                    lambda event: event.get('ack') is True, 'slow_page_ack_missing')
            self.assertEqual(event['sequence'], 84)
            self.assertEqual(reads, [83])
            self.assertLess(elapsed, 5)
        with tempfile.TemporaryDirectory(dir=FIXTURE.parent) as parent, \
                patch.dict(os.environ, {'HERMES_STOCK_FAILURE_ROOT': str(Path(parent).resolve())}), \
                contextlib.redirect_stderr(io.StringIO()):
            asyncio.run(check())

    def test_projection_queued_read_cannot_send_after_deadline(self):
        self.run_queued_projection_read()

    def test_projection_queued_read_timeout_does_not_call_loop_exception_handler(self):
        loop_errors = self.run_queued_projection_read()
        self.assertEqual(loop_errors, [])

    def test_projection_queued_read_unexpected_error_calls_loop_exception_handler_once(self):
        unexpected = RuntimeError('synthetic_queued_worker_failure')
        loop_errors = self.run_queued_projection_read(worker_error=unexpected)
        self.assertEqual(len(loop_errors), 1)
        self.assertIs(loop_errors[0]['exception'], unexpected)

    def run_queued_projection_read(self, *, worker_error=None):
        tree = ast.parse(FIXTURE.read_text())
        wrapper = next(node for node in ast.walk(tree)
                       if isinstance(node, ast.AsyncFunctionDef) and node.name == 'wait_projected')
        elapsed = 0.0
        reads = []
        failures = []
        queued_at = []
        settled_at = []
        worker_results = []
        request_outcomes = []
        loop_errors = []

        def open_page(request, *, timeout):
            reads.append((request.get_method(), elapsed, timeout))
            response = io.BytesIO(b'{"kind":"empty","events":[],"nextCursor":44}')
            response.status = 200
            response.headers = {'Content-Type': 'application/json'}
            return response

        async def check():
            nonlocal elapsed
            loop = asyncio.get_running_loop()
            release = asyncio.Event()
            elapsed_deadline = asyncio.Event()
            workers = []
            shielded = []
            owner = fixture['StockTaskOwner']()
            original_shield = asyncio.shield
            loop.set_exception_handler(lambda _loop, context: loop_errors.append(context))

            def shield(original):
                shielded.append(original)
                owner.retain(original)
                return original_shield(original)

            async def run_queued(function, args):
                await release.wait()
                try:
                    if worker_error is not None:
                        raise worker_error
                    # The test controls delivery after the expiry and joins
                    # this real worker without relying on a self-pipe wakeup.
                    return pool.submit(function, *args).result()
                finally:
                    settled_at.append(elapsed)

            def queue(_executor, function, *args):
                queued_at.append(elapsed)
                worker = loop.create_task(run_queued(function, args))
                workers.append(worker)
                elapsed_deadline.set()
                return worker

            async def expire_projection():
                nonlocal elapsed
                await elapsed_deadline.wait()
                elapsed = float(fixture['STOCK_PROJECTION_SECONDS'])

            namespace = {**fixture, 'base_url': 'http://synthetic.invalid',
                         'event_path': lambda cursor: f'/v1/relay/synthetic/events?after={cursor}',
                         'projection_cursor': 44,
                         'final_trace': SimpleNamespace(trigger=None, failure=failures.append,
                             record=lambda stage, **fields: request_outcomes.append((stage, fields)))}
            exec(compile(ast.Module(body=[wrapper], type_ignores=[]), str(FIXTURE), 'exec'), namespace)
            fake_time = SimpleNamespace(monotonic=lambda: 100 + elapsed,
                                        process_time=time.process_time)
            with patch.object(loop, 'time', side_effect=lambda: 20 + elapsed), \
                    patch.object(loop, 'run_in_executor', side_effect=queue), \
                    patch.object(asyncio, 'shield', side_effect=shield), \
                    patch.object(urllib.request, 'urlopen', side_effect=open_page), \
                    patch.object(fixture['StockProofDiagnostic'], 'failure'), \
                    patch.dict(main_globals, {'time': fake_time, '_stock_next_request': {}}):
                expiring = loop.create_task(expire_projection())
                try:
                    with self.assertRaisesRegex(AssertionError, '^synthetic_queued_projection_missing$'):
                        await namespace['wait_projected'](
                            lambda _event: False, 'synthetic_queued_projection_missing')
                finally:
                    expiring.cancel()
                    await asyncio.gather(expiring, return_exceptions=True)
                    elapsed = fixture['STOCK_PROJECTION_SECONDS'] + .25
                    release.set()
                    if shielded:
                        await asyncio.wait(shielded)
                    worker_results.extend(await asyncio.gather(*workers, return_exceptions=True))

            self.assertEqual(len(shielded), 1)
            original = shielded[0]
            self.assertIs(owner.failures[original], worker_results[0])
            self.assertEqual(owner.tasks[original], {
                'ordinal': 1, 'outcome': 'failed',
                'errorType': 'TimeoutError' if worker_error is None else 'RuntimeError',
            })

        with ThreadPoolExecutor(max_workers=1) as pool:
            asyncio.run(check())
        self.assertEqual(queued_at, [0])
        self.assertEqual(settled_at, [fixture['STOCK_PROJECTION_SECONDS'] + .25])
        self.assertEqual(failures, ['deadline_during_read'])
        print(f'queued={queued_at} cutoff={fixture["STOCK_PROJECTION_SECONDS"]} settled={settled_at} GETs={reads} reasons={failures}')
        self.assertEqual(reads, [], 'expired executor worker issued a GET')
        self.assertEqual(len(worker_results), 1)
        if worker_error is None:
            timeout = worker_results[0]
            self.assertIsInstance(timeout, fixture['StockRequestTimeout'])
            self.assertIs(type(timeout.original), TimeoutError)
            self.assertIs(timeout.__cause__, timeout.original)
            self.assertEqual(request_outcomes, [('request_outcome', {'errorType': 'TimeoutError'})])
        else:
            self.assertIs(worker_results[0], worker_error)
            self.assertEqual(request_outcomes, [('request_outcome', {'errorType': 'RuntimeError'})])
        return loop_errors

    def test_real_stock_projections_wait_the_request_limit(self):
        # Two gate runs lost a real reply at the old 5 s bound (the send alone
        # took 1.8 s on a shared runner); every real projection gets 15 s.
        self.assertEqual(fixture['STOCK_PROJECTION_SECONDS'], fixture['STOCK_STOP_TAIL_SECONDS'])
        tree = ast.parse(FIXTURE.read_text())
        wrapper = next(node for node in ast.walk(tree)
                       if isinstance(node, ast.AsyncFunctionDef) and node.name == 'wait_projected')
        call = next(node for node in ast.walk(wrapper)
                    if isinstance(node, ast.Call) and getattr(node.func, 'id', None) == 'wait_stock_projected')
        timeout = next(k.value for k in call.keywords if k.arg == 'timeout_seconds')
        self.assertEqual(ast.unparse(timeout), 'STOCK_PROJECTION_SECONDS')

    def test_projection_final_miss_cannot_read_again_after_early_wake(self):
        self.run_projection_tail(visible_at=float('inf'), expected_failure=True, early_wake=True)

    def test_projection_transport_rechecks_deadline_after_pacing_wait(self):
        base = 'http://synthetic.invalid'
        path = '/v1/relay/synthetic/events'
        for worker_start, next_slot, expected_sleeps in (
            (5.0, 4.0, []),
            (4.0, 5.0, []),
            (4.0, 4.5, [.5]),
        ):
            with self.subTest(worker_start=worker_start, next_slot=next_slot):
                elapsed = worker_start

                def wake_at_cutoff(_delay):
                    nonlocal elapsed
                    elapsed = 5.0

                fake_time = SimpleNamespace(monotonic=lambda: elapsed,
                                            sleep=unittest.mock.Mock(side_effect=wake_at_cutoff))
                slots = {base: next_slot}
                with patch.dict(main_globals, {'time': fake_time, '_stock_next_request': slots}), \
                        patch.object(urllib.request, 'urlopen') as transport:
                    with self.assertRaises(fixture['StockRequestTimeout']):
                        fixture['request_json'](base, path, monotonic_deadline=5)
                self.assertEqual([call.args[0] for call in fake_time.sleep.call_args_list],
                                 expected_sleeps)
                transport.assert_not_called()
                if not expected_sleeps:
                    self.assertEqual(slots, {base: next_slot})

    def test_projection_http_retry_requires_time_after_retry_after(self):
        base = 'http://synthetic.invalid'
        path = '/v1/relay/synthetic/events'
        for oversleep in (0, 1):
            with self.subTest(oversleep=oversleep):
                elapsed = 3.0
                sends = []
                sleeps = []

                def sleep(delay):
                    nonlocal elapsed
                    sleeps.append(delay)
                    elapsed += delay + oversleep

                def transport(request, *, timeout):
                    sends.append((request.get_method(), elapsed, timeout))
                    response = io.BytesIO(b'{}')
                    response.status = 429 if len(sends) == 1 else 200
                    response.headers = {'Content-Type': 'application/json', 'Retry-After': '1'}
                    return response

                fake_time = SimpleNamespace(monotonic=lambda: elapsed, sleep=sleep)
                slots = {}
                with patch.dict(main_globals, {'time': fake_time, '_stock_next_request': slots}), \
                        patch.object(urllib.request, 'urlopen', side_effect=transport):
                    if oversleep:
                        with self.assertRaises(fixture['StockRequestTimeout']):
                            fixture['request_json'](base, path, monotonic_deadline=5)
                    else:
                        self.assertEqual(fixture['request_json'](
                            base, path, timeout_seconds=1.5, monotonic_deadline=5), {})
                self.assertEqual(sleeps, [1])
                if oversleep:
                    self.assertEqual(sends, [('GET', 3, 2)])
                    self.assertEqual(slots, {base: 3.6})
                else:
                    self.assertEqual(sends, [('GET', 3, 1.5), ('GET', 4, .5)])

    def run_projection_tail(self, *, nonmatching=False, visible_at=4, expected_failure=False,
                            early_wake=False, deliver_late=False):
        elapsed = 0.0
        reads = []
        polls = []
        failures = []
        wakes = []
        deliveries = []
        trace = SimpleNamespace(trigger=None, failure=failures.append)
        base = 'http://synthetic.invalid'
        tail_cursor = 45 if nonmatching else 44
        match = {'sequence': tail_cursor + 1, 'match': True}

        def advance(delay):
            nonlocal elapsed
            elapsed += delay

        async def sleep(delay):
            if early_wake and len(reads) == 5 and not wakes:
                delay /= 2
                advance(delay)
                wakes.append(elapsed)
                return
            advance(delay)

        def open_page(request, *, timeout):
            cursor = int(parse_qs(urlsplit(request.full_url).query)['after'][0])
            reads.append((elapsed, cursor))
            self.assertAlmostEqual(elapsed + timeout, 5)
            if elapsed >= visible_at:
                events, latency = [match], .2
            elif len(reads) == 4:
                events = [{'sequence': 45, 'match': False}] if nonmatching else []
                latency = 1
            else:
                events, latency = [], .05
            advance(latency)
            page = {'kind': 'events' if events else 'empty', 'events': events,
                    'nextCursor': events[-1]['sequence'] if events else cursor}
            response = io.BytesIO(json.dumps(page).encode())
            response.status = 200
            response.headers = {'Content-Type': 'application/json'}
            return response

        def predicate(event):
            return event.get('match') is True

        async def read(remaining, cursor, *, monotonic_deadline):
            polls.append(elapsed)
            page = fixture['request_json'](base, f'/v1/relay/synthetic/events?after={cursor}',
                                           timeout_seconds=remaining, monotonic_deadline=monotonic_deadline)
            if deliver_late and len(polls) == 5:
                # Model a completed transport result and a late loop wake.
                # Queue the clock advance alongside the read's callbacks so
                # the shield delivers a page before the timeout callback runs.
                def deliver():
                    transport_end = elapsed
                    advance(.775)
                    deliveries.append((transport_end, elapsed, page))
                asyncio.get_running_loop().call_soon(deliver)
            return page

        async def check():
            fake_time = SimpleNamespace(monotonic=lambda: elapsed, sleep=advance,
                                        process_time=time.process_time)
            with patch.object(asyncio.get_running_loop(), 'time', side_effect=lambda: elapsed), \
                    patch.object(asyncio, 'sleep', side_effect=sleep), \
                    patch.object(urllib.request, 'urlopen', side_effect=open_page), \
                    patch.object(fixture['StockProofDiagnostic'], 'failure'), \
                    patch.dict(main_globals, {'time': fake_time, '_stock_next_request': {}}):
                return await fixture['wait_stock_projected'](
                    read, predicate,
                    'synthetic_tail_projection_missing', trace, after_cursor=44,
                    pass_transport_deadline=True)

        if expected_failure:
            with self.assertRaisesRegex(AssertionError, '^synthetic_tail_projection_missing$'):
                asyncio.run(check())
            print(f'polls={polls} GETs={reads} early_wakes={wakes} ended={elapsed} '
                  f'reasons={failures} deliveries={deliveries}')
            self.assertEqual(len(polls), 5, 'expected exactly five logical reads')
            self.assertEqual(len(reads), 5, 'expected exactly five wire GETs')
            if deliver_late:
                self.assertTrue(0 < reads[4][0] < 5)
                self.assertEqual(len(deliveries), 1)
                transport_end, delivered, page = deliveries[0]
                self.assertLessEqual(reads[4][0], transport_end)
                self.assertLess(transport_end, 5)
                self.assertGreater(delivered, 5)
                self.assertEqual(page, {'kind': 'events', 'events': [match],
                                        'nextCursor': match['sequence']})
                self.assertTrue(predicate(match))
                self.assertEqual(failures, ['late_page'])
            else:
                self.assertEqual(failures, ['deadline_before_read'])
                self.assertEqual(elapsed, 5)
                if early_wake:
                    self.assertEqual(len(wakes), 1)
                    self.assertLess(wakes[0], 5)
        else:
            try:
                event, page = asyncio.run(check())
            except AssertionError as error:
                self.fail(f'{error}. Terminal reasons {failures}. Reads {reads}. Elapsed {elapsed}.')
            print(f'polls={polls} GETs={reads} ended={elapsed} matched={event} reasons={failures}')
            self.assertEqual(event, match)
            self.assertEqual(page['nextCursor'], match['sequence'])
            self.assertEqual(failures, [])
            self.assertLess(elapsed, 5)
            self.assertEqual(len(reads), 5)

        self.assertEqual([cursor for _, cursor in reads], [44, 44, 44, 44, tail_cursor])
        for (start, _), (next_start, _) in zip(reads, reads[1:]):
            self.assertGreaterEqual(next_start - start + 1e-9, .6)

    def test_projection_uses_remaining_read_after_empty_page(self):
        self.run_projection_tail()

    def test_projection_uses_advanced_cursor_for_remaining_read(self):
        self.run_projection_tail(nonmatching=True)

    def test_projection_still_times_out_with_missing_event(self):
        self.run_projection_tail(visible_at=float('inf'), expected_failure=True)

    def test_projection_still_times_out_with_event_visible_after_deadline(self):
        self.run_projection_tail(expected_failure=True, deliver_late=True)

    def test_projection_timeout_writes_one_bounded_content_free_diagnostic(self):
        sentinel = 'private-content-token-key-canary'
        with tempfile.TemporaryDirectory(dir=FIXTURE.parent) as parent:
            output = io.StringIO()
            async def check():
                loop = asyncio.get_running_loop()
                original_time = loop.time
                elapsed = 0
                async def read(_remaining, _cursor):
                    return {'kind': 'events', 'nextCursor': 1, 'events': [
                        {'sequence': 1, 'messageId': sentinel, 'content': sentinel,
                         'text': sentinel, 'token': sentinel, 'metadata': {'key': sentinel}}
                    ]}
                def predicate(_event):
                    nonlocal elapsed
                    elapsed = 6
                    return True
                with patch.object(loop, 'time', side_effect=lambda: original_time() + elapsed):
                    with self.assertRaisesRegex(AssertionError, '^original_diagnostic_deadline$') as caught:
                        await fixture['wait_stock_projected'](
                            read, predicate, 'original_diagnostic_deadline', after_cursor=0)
                return caught.exception
            with patch.dict(os.environ, {'HERMES_STOCK_FAILURE_ROOT': str(Path(parent).resolve())}), contextlib.redirect_stderr(output):
                error = asyncio.run(check())
            files = list(Path(parent).rglob('diagnostics.json'))
            self.assertEqual(len(files), 1)
            raw = files[0].read_text()
            self.assertLessEqual(len(raw.encode()), 65536)
            self.assertNotIn(sentinel, raw)
            value = json.loads(raw)
            self.assertEqual(value['phase'], 'projection')
            self.assertEqual(value['deadlineSeconds'], 5)
            self.assertGreaterEqual(value['elapsedSeconds'], 6)
            self.assertEqual(value['polls'][0]['afterCursor'], 0)
            self.assertEqual(value['polls'][0]['nextCursor'], 1)
            self.assertEqual(value['polls'][0]['eventCount'], 1)
            self.assertFalse(value['observed']['matched'])
            def keys(item):
                if isinstance(item, dict):
                    for key, child in item.items():
                        yield key
                        yield from keys(child)
                elif isinstance(item, list):
                    for child in item:
                        yield from keys(child)
            self.assertTrue({'content', 'text', 'token', 'key', 'metadata', 'payload', 'headers', 'url'}.isdisjoint(keys(value)))
            self.assertIn(str(files[0].resolve()), output.getvalue())
            self.assertIn(str(files[0].resolve()), '\n'.join(error.__notes__))
            self.assertTrue(value['processes']['hermes']['alive'])

    def test_long_child_read_timeout_records_http_status_and_only_one_file(self):
        sentinel = 'private-long-child-body-key-token'
        error = TimeoutError(sentinel)
        with tempfile.TemporaryDirectory(dir=FIXTURE.parent) as parent, TransportServer([
                (200, {'events': [], 'content': sentinel})]) as server:
            async def check():
                trace = fixture['StockFinalTrace']()
                trace.begin('long_child', sentinel, sentinel)
                async def read(remaining, cursor):
                    return await asyncio.to_thread(fixture['request_json'], server.base,
                        '/page?after=' + str(cursor), timeout_seconds=min(15, remaining))
                with fixture['stock_diagnostic_scope']('final_delivery', cell='long_child',
                        expected_ids={'triggerId': sentinel}) as diagnostic:
                    await fixture['wait_stock_projected'](read, lambda _event: False,
                        'real stock final delivery missing', trace, after_cursor=0)
                return diagnostic
            with patch.dict(os.environ, {'HERMES_STOCK_FAILURE_ROOT': str(Path(parent).resolve()),
                                         'HERMES_STOCK_RELAY_PID': str(os.getpid())}), \
                    patch.object(main_globals['http'].client.HTTPResponse, 'read', side_effect=error), \
                    contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaisesRegex(AssertionError, '^real stock final delivery missing$') as caught:
                    asyncio.run(check())
                # The outer proof reports the same exception before cleanup.
                fixture['StockProofDiagnostic']('linked_caller').failure(caught.exception)
            self.assertIs(caught.exception.__cause__, error)
            files = list(Path(parent).rglob('diagnostics.json'))
            self.assertEqual(len(files), 1)
            raw = files[0].read_text()
            self.assertNotIn(sentinel, raw)
            value = json.loads(raw)
            self.assertEqual(value['cell'], 'long_child')
            self.assertEqual(value['phase'], 'final_delivery')
            self.assertEqual(value['finalTrace']['reason'], 'deadline_during_read')
            self.assertEqual(value['requests'][0]['status'], 200)
            self.assertEqual(value['requests'][0]['errorType'], 'TimeoutError')
            self.assertGreaterEqual(value['requests'][0]['endSeconds'], value['requests'][0]['startSeconds'])
            self.assertGreaterEqual(value['requests'][0]['latencySeconds'], 0)
            self.assertTrue(value['processes']['relay']['alive'])

    def test_projection_records_every_real_http_retry(self):
        with tempfile.TemporaryDirectory(dir=FIXTURE.parent) as parent, TransportServer([
                (429, {'token': 'private-retry-token'}),
                (200, {'kind': 'events', 'nextCursor': 1,
                       'events': [{'sequence': 1, 'messageId': 'owned-reply'}]}),
                ]) as server:
            async def check():
                loop = asyncio.get_running_loop()
                original_time = loop.time
                elapsed = 0
                async def read(remaining, _cursor):
                    return await asyncio.to_thread(fixture['request_json'], server.base,
                        '/page', timeout_seconds=min(15, remaining))
                def predicate(_event):
                    nonlocal elapsed
                    elapsed = 6
                    return False
                with patch.object(loop, 'time', side_effect=lambda: original_time() + elapsed):
                    await fixture['wait_stock_projected'](read, predicate, 'retry projection missing', after_cursor=0)
            with patch.dict(os.environ, {'HERMES_STOCK_FAILURE_ROOT': str(Path(parent).resolve())}), \
                    contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaisesRegex(AssertionError, '^retry projection missing$'):
                    asyncio.run(check())
            files = list(Path(parent).rglob('diagnostics.json'))
            self.assertEqual(len(files), 1)
            raw = files[0].read_text()
            self.assertNotIn('private-retry-token', raw)
            value = json.loads(raw)
            self.assertEqual([row['status'] for row in value['requests']], [429, 200])
            self.assertTrue(all(row['outcome'] == 'returned' and row['latencySeconds'] >= 0
                                and row['endSeconds'] >= row['startSeconds'] for row in value['requests']))
            self.assertEqual(len(value['polls']), 1)

    def test_final_caller_assertion_retains_successful_projection_state(self):
        async def check():
            async def read(_remaining, _cursor):
                return {'kind': 'events', 'nextCursor': 1, 'events': [
                    {'sequence': 1, 'messageId': 'reply-id', 'conversationId': 'wrong-id'}]}
            with fixture['stock_diagnostic_scope']('final_delivery', cell='child',
                    expected_ids={'conversationId': 'expected-id'}):
                event, _page = await fixture['wait_stock_projected'](read,
                    lambda _event: True, 'missing', after_cursor=0)
                assert event['conversationId'] == 'expected-id', 'original final assertion'
        with tempfile.TemporaryDirectory(dir=FIXTURE.parent) as parent, \
                patch.dict(os.environ, {'HERMES_STOCK_FAILURE_ROOT': str(Path(parent).resolve())}), \
                contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaisesRegex(AssertionError, '^original final assertion$'):
                asyncio.run(check())
            files = list(Path(parent).rglob('diagnostics.json'))
            self.assertEqual(len(files), 1)
            value = json.loads(files[0].read_text())
            self.assertTrue(value['observed']['matched'])
            self.assertNotEqual(value['expected']['conversationId'], value['observed']['conversationId'])

    def test_projection_validation_assertion_also_retains_diagnostics(self):
        for kind, message in [('events', 'stock event page empty'), ({}, 'stock page kind invalid')]:
            with self.subTest(kind=kind):
                async def read(_remaining, _cursor):
                    return {'kind': kind, 'events': [], 'nextCursor': 0}
                with tempfile.TemporaryDirectory(dir=FIXTURE.parent) as parent, \
                        patch.dict(os.environ, {'HERMES_STOCK_FAILURE_ROOT': str(Path(parent).resolve())}), \
                        contextlib.redirect_stderr(io.StringIO()):
                    with self.assertRaisesRegex(AssertionError, '^' + message + '$'):
                        asyncio.run(fixture['wait_stock_projected'](read, lambda _event: True,
                            'missing', after_cursor=0))
                    files = list(Path(parent).rglob('diagnostics.json'))
                    self.assertEqual(len(files), 1)
                    self.assertEqual(json.loads(files[0].read_text())['checkpoint'], 'page_validation')

    def test_diagnostic_caps_request_poll_and_id_metadata(self):
        with tempfile.TemporaryDirectory(dir=FIXTURE.parent) as parent, \
                patch.dict(os.environ, {'HERMES_STOCK_FAILURE_ROOT': str(Path(parent).resolve())}), \
                contextlib.redirect_stderr(io.StringIO()):
            diagnostic = fixture['StockProofDiagnostic']('projection')
            for _ in range(300):
                request = diagnostic.request_start()
                diagnostic.request_end(request, status=429)
                poll = diagnostic.poll_start(0)
                diagnostic.poll_end(poll, page={'kind': 'events', 'nextCursor': 100,
                    'events': [{'messageId': 'private-canary', 'text': 'private-canary',
                                'sequence': i} for i in range(100)]})
            diagnostic.failure(AssertionError('private-canary'))
            files = list(Path(parent).rglob('diagnostics.json'))
            self.assertEqual(len(files), 1)
            raw = files[0].read_text()
            self.assertLessEqual(len(raw.encode()), 65536)
            self.assertNotIn('private-canary', raw)
            value = json.loads(raw)
            self.assertEqual(len(value['requests']), 128)
            self.assertEqual(len(value['polls']), 16)
            self.assertEqual(value['dropped']['requests'], 172)
            self.assertEqual(value['dropped']['polls'], 284)
            self.assertGreater(value['dropped']['ids'], 0)

    def test_prompt_lives_until_clear_when_original_projection_deadline_fails(self):
        # A real worker holds the prompt while an actual HTTP page crosses the
        # original five-second projection deadline. No clock is mocked, and
        # cleanup must release/join the original worker even on that failure.
        entered = threading.Event()
        cleared = threading.Event()
        completed = threading.Event()
        workers = []
        leases = []

        class Gateway:
            def get_clarify_timeout(self):
                return 0

            def wait_for_response(self, clarify_id, timeout):
                workers.append(threading.current_thread())
                leases.append((clarify_id, timeout))
                entered.set()
                try:
                    return '' if cleared.wait(None if timeout <= 0 else timeout) else None
                finally:
                    completed.set()

            def clear_session(self):
                self_active = entered.is_set() and not completed.is_set()
                cleared.set()
                return int(self_active)

        gateway = Gateway()

        async def check():
            waiter = fixture['start_owned_clarify_waiter'](gateway, 'owned-prompt')
            try:
                await fixture['wait_for'](entered.is_set, message='worker did not start')
                with ActualPage(delayed=True) as page:
                    original_reads = []

                    async def read(remaining):
                        original_reads.append(asyncio.current_task())
                        # Let this real page settle just after the helper's
                        # deadline, rather than racing two equal socket/loop
                        # timeouts. The projection oracle still has five seconds.
                        return await page.read(15)

                    with self.assertRaisesRegex(AssertionError, 'original_prompt_projection_deadline'):
                        await fixture['wait_stock_projected'](
                            read, lambda _event: True, 'original_prompt_projection_deadline')
                    self.assertEqual(len(original_reads), 1)
                    self.assertEqual((await original_reads[0])['events'], [{'synthetic': True}])
                self.assertFalse(waiter.done())
                self.assertFalse(completed.is_set())
                raise RuntimeError('original scenario failure')
            except BaseException as primary:
                def clear():
                    self.assertEqual(gateway.clear_session(), 1)

                await fixture['finish_owned_cleanup'](primary, [
                    ('original prompt clear', clear),
                    ('original prompt join', lambda: asyncio.wait_for(waiter, timeout=2)),
                ])

        with self.assertRaisesRegex(RuntimeError, '^original scenario failure$'):
            asyncio.run(check())
        self.assertEqual(leases, [('owned-prompt', 0)])
        self.assertTrue(completed.is_set())
        self.assertEqual(len(workers), 1)
        self.assertFalse(workers[0].is_alive())  # asyncio.run joined its executor.

    def test_actual_http500_preserves_original_typed_error_and_safe_trace(self):
        sentinels = ['synthetic-secret-500', 'synthetic-user-content', 'https://private.invalid/token', '/private/sensitive-file']
        output = io.StringIO()
        with ActualPage(status=500, error_body=' '.join(sentinels).encode()) as page:
            async def check():
                trace = fixture['StockFinalTrace']()
                trace.begin('dm', sentinels[0], sentinels[1])
                await fixture['wait_stock_projected'](page.read, lambda _event: False, 'synthetic_page_missing', trace)
            with contextlib.redirect_stdout(output):
                with self.assertRaises(fixture['NonJsonRelayResponse']) as caught:
                    asyncio.run(check())
            original = caught.exception
            self.assertIs(original, page.request_error)
            self.assertEqual(original.code, 500)
            value = json.loads(output.getvalue())
            self.assertEqual(value['reason'], 'unexpected_page_error')
            errors = [event for event in value['events'] if event['stage'] in ('request_outcome', 'page_error')]
            self.assertEqual([event['stage'] for event in errors], ['request_outcome', 'page_error'])
            self.assertTrue(all(event['errorType'] == 'NonJsonRelayResponse' and event['status'] == 500 for event in errors))
            for sentinel in sentinels:
                self.assertNotIn(sentinel, output.getvalue())
            self.assertTrue(page.client_completed.is_set())
            for sentinel in sentinels:
                self.assertNotIn(sentinel, str(original))

    def test_accepts_under_original_deadline_and_joins_actual_request(self):
        with ActualPage() as page:
            match, _ = asyncio.run(fixture['wait_stock_projected'](page.read, lambda event: event.get('synthetic') is True, 'synthetic_page_missing'))
            self.assertEqual(match, {'synthetic': True})
            self.assertTrue(page.client_completed.is_set())

    def test_refuses_real_late_matching_page_under_original_five_seconds(self):
        with ActualPage(delayed=True) as page:
            with self.assertRaisesRegex(AssertionError, '^synthetic_page_missing$'):
                asyncio.run(fixture['wait_stock_projected'](page.read, lambda event: event.get('synthetic') is True, 'synthetic_page_missing'))
            # asyncio.run joins its original executor even when the oracle expired.
            self.assertTrue(page.client_completed.is_set())

    def test_cursor_reads_each_real_page_once_without_skipping_a_match(self):
        def pages(cursor):
            rows = [{"sequence": 1, "synthetic": False}, {"sequence": 2, "synthetic": True}]
            events = [event for event in rows if event["sequence"] > cursor][:1]
            return {"kind": "events" if events else "empty", "events": events,
                    "nextCursor": events[-1]["sequence"] if events else cursor}
        with ActualPage(pages=pages) as page:
            match, returned = asyncio.run(fixture['wait_stock_projected'](
                page.read, lambda event: event.get('synthetic') is True,
                'synthetic_cursor_match_missing', after_cursor=0))
            self.assertEqual(match, {"sequence": 2, "synthetic": True})
            self.assertEqual(returned['nextCursor'], 2)
            self.assertEqual(page.cursors, [0, 1])
            # Independent predicates keep their original lookback floor.
            first, _ = asyncio.run(fixture['wait_stock_projected'](
                page.read, lambda event: event['sequence'] == 1,
                'synthetic_first_match_missing', after_cursor=0))
            self.assertEqual(first['sequence'], 1)
            self.assertEqual(page.cursors, [0, 1, 0])

    def test_stop_fence_waits_for_final_prompt_ack_without_page_quiescence(self):
        def pages(cursor):
            # Delivery/projection work keeps the full page changing. Only the
            # final prompt ACK proves that the earlier child queue has drained.
            read = len(page.cursors)
            event = {"sequence": 42 + read, "messageId": "final-approval",
                     "metadata": {"prompt": {"state": "submitted" if read == 1 else "acknowledged"}}}
            return {"kind": "events", "events": [event], "nextCursor": event['sequence']}
        with ActualPage(pages=pages) as page:
            match, _ = asyncio.run(fixture['wait_stock_prompt_ack'](
                page.read, "final-approval", after_cursor=42))
            self.assertEqual(match['sequence'], 44)
            self.assertEqual(page.cursors, [42, 43, 44])
            self.assertTrue(page.client_completed.is_set())

    def test_stop_fence_does_not_queue_an_extra_read_before_ack_deadline(self):
        tree = ast.parse(FIXTURE.read_text())
        call, = (node for node in ast.walk(tree) if isinstance(node, ast.Call)
                 and isinstance(node.func, ast.Name) and node.func.id == 'wait_stock_prompt_ack')
        scenario = compile(ast.Expression(call), str(FIXTURE), 'eval')
        elapsed = 0.0
        queued_at = []
        settled_at = []
        reads = []
        backoffs = []
        diagnostics = []
        output = io.StringIO()

        def advance(delay):
            nonlocal elapsed
            elapsed += delay

        async def sleep(delay):
            backoffs.append((round(elapsed, 6), round(delay, 6)))
            advance(delay)

        def open_page(request, *, timeout):
            cursor = int(parse_qs(urlsplit(request.full_url).query)['after'][0])
            reads.append((request.get_method(), round(elapsed, 6), round(timeout, 6), cursor))
            advance(1 if len(reads) == 4 else .05)
            response = io.BytesIO(json.dumps({'kind': 'empty', 'events': [],
                                              'nextCursor': cursor}).encode())
            response.status = 200
            response.headers = {'Content-Type': 'application/json'}
            return response

        async def check():
            nonlocal elapsed
            loop = asyncio.get_running_loop()
            release = asyncio.Event()
            read_tasks = []

            async def run_worker(function, args, *, held):
                if held:
                    await release.wait()
                try:
                    # Join the real worker without a cross-thread loop wake.
                    return pool.submit(function, *args).result()
                finally:
                    settled_at.append(round(elapsed, 6))

            def queue(_executor, function, *args):
                nonlocal elapsed
                queued_at.append(round(elapsed, 6))
                read_tasks.append(asyncio.current_task())
                held = len(queued_at) > 4
                if held:
                    # Expire the ACK await while the extra worker is queued.
                    elapsed = 4.0
                return loop.create_task(run_worker(function, args, held=held))

            namespace = {**fixture, 'base_url': 'http://synthetic.invalid',
                         'event_path': lambda cursor: f'/v1/relay/synthetic/events?after={cursor}',
                         'approval_event': {'messageId': 'final-approval'}, 'projection_cursor': 42,
                         'linked_adapter': SimpleNamespace(_lifecycle_ack_tasks=())}
            fake_time = SimpleNamespace(monotonic=lambda: 100 + elapsed, sleep=advance,
                                        process_time=time.process_time)
            diagnostic_type = fixture['StockProofDiagnostic']
            with patch.object(loop, 'time', side_effect=lambda: 20 + elapsed), \
                    patch.object(asyncio, 'sleep', side_effect=sleep), \
                    patch.object(loop, 'run_in_executor', side_effect=queue), \
                    patch.object(urllib.request, 'urlopen', side_effect=open_page), \
                    patch.object(diagnostic_type, 'failure', autospec=True,
                                 side_effect=lambda diagnostic, _error: diagnostics.append(diagnostic)), \
                    patch.dict(main_globals, {'time': fake_time, '_stock_next_request': {}}):
                try:
                    with contextlib.redirect_stdout(output), \
                            self.assertRaisesRegex(AssertionError, '^stock_stop_prompt_ack_missing$'):
                        await eval(scenario, namespace)
                finally:
                    elapsed = 4.25
                    release.set()
                    await asyncio.gather(*read_tasks)

        with ThreadPoolExecutor(max_workers=1) as pool:
            asyncio.run(check())
        print(output.getvalue(), end='')
        ack = json.loads(output.getvalue().splitlines()[-1])
        self.assertEqual((ack['outcome'], ack['errorCode'], ack['elapsedMs']),
                         ('timed_out', 'stock_stop_prompt_ack_missing', 4000))
        diagnostic, = diagnostics
        polls = [(row['startSeconds'], row['endSeconds'], row['outcome'])
                 for row in diagnostic.polls]
        late_reads = [read for read in reads if read[1] >= 4]
        print(f'polls={polls} backoffs={backoffs} queued={queued_at} settled={settled_at} '
              f'GETs={reads} late_GETs={late_reads}')
        self.assertEqual(polls[:4], [(0, .05, 'returned'), (.3, .65, 'returned'),
                                     (1.15, 1.25, 'returned'), (2.25, 3.25, 'returned')])
        self.assertEqual(queued_at[4:], [], 'Stop ACK queued an extra executor read')
        self.assertEqual(len(polls), 4)
        self.assertEqual(len(reads), 4)
        self.assertEqual(late_reads, [])
        self.assertEqual(settled_at, [.05, .65, 1.25, 3.25])
        self.assertEqual(backoffs[-1], (3.25, .75))

    def test_stop_fence_ignores_another_prompt_ack_and_reports_unknown_timeout(self):
        reads = []
        async def read(remaining, cursor):
            reads.append(cursor)
            if len(reads) == 1:
                return {"kind": "events", "events": [
                    {"sequence": 43, "messageId": "other", "metadata": {"prompt": {"state": "acknowledged"}}},
                    {"sequence": 44, "messageId": "final-approval", "metadata": {"prompt": {"state": "submitted"}}},
                ], "nextCursor": 44}
            raise TimeoutError('private-canary-transport-detail')
        output = io.StringIO()
        with contextlib.redirect_stdout(output), self.assertRaisesRegex(AssertionError, '^stock_stop_prompt_ack_missing$'):
            asyncio.run(fixture['wait_stock_prompt_ack'](read, "final-approval", after_cursor=42))
        self.assertEqual(reads, [42, 44])
        events = [json.loads(line) for line in output.getvalue().splitlines()]
        self.assertEqual(events[-1]['qualification'], 'stock_stop_ack_fence')
        self.assertEqual(events[-1]['outcome'], 'timed_out')
        self.assertEqual(events[-1]['errorCode'], 'stock_stop_prompt_ack_missing')
        self.assertNotIn('private-canary', output.getvalue())

    def test_stop_fence_joins_stock_lifecycle_sends_after_relay_ack(self):
        async def check():
            release = asyncio.Event()
            async def original_send():
                await release.wait()
                return 'private-canary-send-result'
            original = asyncio.create_task(original_send())
            async def read(remaining, cursor):
                self.assertGreater(remaining, 0)
                if cursor == 43:
                    # Last read: shares the wider 15 s bound with the tasks.
                    self.assertGreater(remaining, 4)
                    self.assertLessEqual(remaining, 15)
                    self.assertTrue(original.done())
                    return {"kind": "empty", "events": [], "nextCursor": cursor}
                self.assertLessEqual(remaining, 4)  # The ACK step keeps its own bound.
                return {"kind": "events", "events": [
                    {"sequence": 43, "messageId": "final-approval", "metadata": {"prompt": {"state": "acknowledged"}}},
                ], "nextCursor": 43}
            def originals():
                self.assertFalse(original.done())
                asyncio.get_running_loop().call_soon(release.set)
                return [original]
            try:
                await fixture['wait_stock_prompt_ack'](read, 'final-approval', after_cursor=42, lifecycle_tasks=originals)
                self.assertTrue(original.done())
                self.assertFalse(original.cancelled())
            finally:
                release.set()
                await original
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            asyncio.run(check())
        self.assertEqual(json.loads(output.getvalue().splitlines()[-1])['count'], 1)
        self.assertNotIn('private-canary', output.getvalue())

    def test_stop_fence_slow_last_read_passes_and_logs_step_timings(self):
        # Red on the old shared 4 s timer: the ACK is instant, the last read is not.
        reads = []
        async def read(remaining, cursor):
            reads.append(cursor)
            if cursor == 43:
                await asyncio.sleep(4.3)
                return {"kind": "empty", "events": [], "nextCursor": cursor}
            return {"kind": "events", "events": [
                {"sequence": 43, "messageId": "final-approval", "metadata": {"prompt": {"state": "acknowledged"}}},
            ], "nextCursor": 43}
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            match, snapshot = asyncio.run(fixture['wait_stock_prompt_ack'](read, 'final-approval', after_cursor=42))
        self.assertEqual((match['sequence'], snapshot['kind'], reads), (43, 'empty', [42, 43]))
        event = json.loads(output.getvalue().splitlines()[-1])
        self.assertEqual(event['outcome'], 'ok')
        self.assertGreaterEqual(event['lastReadMs'], 4300)
        self.assertLess(event['ackMs'], 1000)
        self.assertIn('tasksMs', event)

    def test_stop_fence_slow_ack_still_fails_at_its_own_four_seconds(self):
        reads = []
        async def read(remaining, cursor):
            reads.append(cursor)
            await asyncio.sleep(4.3)
            return {"kind": "events", "events": [
                {"sequence": 43, "messageId": "final-approval", "metadata": {"prompt": {"state": "acknowledged"}}},
            ], "nextCursor": 43}
        output = io.StringIO()
        with contextlib.redirect_stdout(output), self.assertRaisesRegex(AssertionError, '^stock_stop_prompt_ack_missing$'):
            asyncio.run(fixture['wait_stock_prompt_ack'](read, 'final-approval', after_cursor=42))
        self.assertEqual(reads, [42])
        event = json.loads(output.getvalue().splitlines()[-1])
        self.assertEqual((event['outcome'], event['errorCode']), ('timed_out', 'stock_stop_prompt_ack_missing'))
        self.assertNotIn('lastReadMs', event)

    def test_stop_fence_order_other_ack_ignored_no_page_skipped_tasks_before_last_read(self):
        async def check():
            reads = []
            release = asyncio.Event()
            async def send():
                await release.wait()
            original = asyncio.create_task(send())
            async def read(remaining, cursor):
                reads.append(cursor)
                if cursor == 42:
                    return {"kind": "events", "events": [
                        {"sequence": 43, "messageId": "other", "metadata": {"prompt": {"state": "acknowledged"}}},
                    ], "nextCursor": 43}
                if cursor == 43:
                    return {"kind": "events", "events": [
                        {"sequence": 44, "messageId": "final-approval", "metadata": {"prompt": {"state": "acknowledged"}}},
                    ], "nextCursor": 44}
                self.assertTrue(original.done())  # Tasks join before the last read.
                return {"kind": "empty", "events": [], "nextCursor": cursor}
            def originals():
                asyncio.get_running_loop().call_later(.2, release.set)
                return [original]
            try:
                match, _ = await fixture['wait_stock_prompt_ack'](
                    read, 'final-approval', after_cursor=42, lifecycle_tasks=originals)
            finally:
                release.set()
                await original
            self.assertEqual((match['sequence'], reads), (44, [42, 43, 44]))
        with contextlib.redirect_stdout(io.StringIO()):
            asyncio.run(check())

    def test_stop_fence_preserves_and_logs_lifecycle_and_snapshot_errors(self):
        for phase in ('lifecycle', 'snapshot'):
            with self.subTest(phase=phase):
                error = ValueError('private-canary-original-error')
                async def check():
                    async def send():
                        if phase == 'lifecycle':
                            raise error
                    original = asyncio.create_task(send())
                    async def read(remaining, cursor):
                        if cursor == 43:
                            raise error
                        return {"kind": "events", "events": [
                            {"sequence": 43, "messageId": "final-approval", "metadata": {"prompt": {"state": "acknowledged"}}},
                        ], "nextCursor": 43}
                    try:
                        with self.assertRaises(ValueError) as caught:
                            await fixture['wait_stock_prompt_ack'](read, 'final-approval', after_cursor=42, lifecycle_tasks=lambda: [original])
                        self.assertIs(caught.exception, error)
                    finally:
                        await asyncio.gather(original, return_exceptions=True)
                output = io.StringIO()
                with contextlib.redirect_stdout(output):
                    asyncio.run(check())
                event = json.loads(output.getvalue().splitlines()[-1])
                self.assertEqual(event['outcome'], 'failed')
                self.assertEqual(event['errorCode'], f'stock_stop_{phase}_ack_unknown' if phase == 'lifecycle' else 'stock_stop_snapshot_unknown')
                self.assertEqual(event['errorType'], 'ValueError')
                self.assertNotIn('private-canary', output.getvalue())

    def test_cursor_uses_exact_gap_and_retains_original_late_refusal(self):
        def pages(cursor):
            if cursor == 0:
                return {"kind": "gap", "events": [], "nextCursor": 2,
                        "gap": {"fromExclusive": 0, "throughCursor": 2, "reason": "history_unavailable"}}
            return {"kind": "events", "events": [{"sequence": 3, "synthetic": True}], "nextCursor": 3}
        with ActualPage(pages=pages) as page:
            match, _ = asyncio.run(fixture['wait_stock_projected'](
                page.read, lambda event: event.get('synthetic') is True,
                'synthetic_gap_match_missing', after_cursor=0))
            self.assertEqual(match['sequence'], 3)
            self.assertEqual(page.cursors, [0, 2])
        with ActualPage(delayed=True, pages=lambda cursor: {
                "kind": "events", "events": [{"sequence": cursor + 1}], "nextCursor": cursor + 1}) as page:
            with self.assertRaisesRegex(AssertionError, '^synthetic_cursor_late_missing$'):
                asyncio.run(fixture['wait_stock_projected'](
                    page.read, lambda _event: True, 'synthetic_cursor_late_missing', after_cursor=0))
            self.assertTrue(page.client_completed.is_set())

    def test_predicate_cannot_accept_after_original_absolute_deadline(self):
        async def check():
            loop = asyncio.get_running_loop()
            original_time = loop.time
            elapsed = 0
            async def read(_remaining, _cursor):
                return {"kind": "events", "events": [{"sequence": 1}], "nextCursor": 1}
            def predicate(_event):
                nonlocal elapsed
                elapsed = 6
                return True
            with patch.object(loop, 'time', side_effect=lambda: original_time() + elapsed):
                with self.assertRaisesRegex(AssertionError, '^synthetic_predicate_late_missing$'):
                    await fixture['wait_stock_projected'](
                        read, predicate, 'synthetic_predicate_late_missing', after_cursor=0)
        asyncio.run(check())

    def test_cursor_rejects_real_invalid_pages_before_predicate_acceptance(self):
        invalid = [
            {"kind": "events", "events": [{"sequence": 2}], "nextCursor": 1},
            {"kind": "events", "events": [{"sequence": 2}], "nextCursor": 3},
            {"kind": "events", "events": [{"sequence": 1}], "nextCursor": 1},
            {"kind": "events", "events": [], "nextCursor": 1},
            {"kind": "events", "events": [{"sequence": True}], "nextCursor": True},
            {"kind": "empty", "events": [], "nextCursor": 2},
            {"kind": "gap", "events": [], "nextCursor": 2,
             "gap": {"fromExclusive": 0, "throughCursor": 2, "reason": "history_unavailable"}},
            {"kind": "gap", "events": [], "nextCursor": 2,
             "gap": {"fromExclusive": True, "throughCursor": 2, "reason": "history_unavailable"}},
            {"kind": "other", "events": [], "nextCursor": 1},
            {"kind": "events", "events": None, "nextCursor": 1},
            {"kind": "empty", "events": [], "nextCursor": 0},
        ]
        for value in invalid:
            with self.subTest(page=value), ActualPage(pages=lambda _cursor: value) as page:
                with self.assertRaisesRegex(AssertionError, '^stock '):
                    asyncio.run(fixture['wait_stock_projected'](
                        page.read, lambda _event: True, 'unexpected_cursor_acceptance', after_cursor=1))
                self.assertEqual(page.cursors, [1])

    def test_invalid_request_bounds_refuse_before_network(self):
        with patch.object(main_globals['urllib'].request, 'urlopen', side_effect=AssertionError('network_must_not_run')) as opened:
            for value in [0, -1, float('inf'), float('nan'), 16]:
                with self.assertRaisesRegex(AssertionError, 'stock request timeout outside bounded contract'):
                    fixture['request_json']('http://127.0.0.1:1', '/page', timeout_seconds=value)
            opened.assert_not_called()

    def test_original_cancel_finally_created_second_task_is_retained_and_joined(self):
        observed = []
        originals = []
        sdk_registry = {}
        async def selected():
            entered = asyncio.Event()
            async def second():
                await asyncio.sleep(0)
                observed.append('second_returned')
            async def first():
                entered.set()
                try:
                    await asyncio.Event().wait()
                finally:
                    original_second = asyncio.create_task(second())
                    await original_second
                    observed.append('first_finally_joined_second')
            original = asyncio.create_task(first())
            originals.append(original)
            sdk_registry["active"] = original
            await entered.wait()
            sdk_registry.pop("active")  # SDK dropping tracking cannot drop owner retention.
        owner = fixture['StockTaskOwner']()
        asyncio.run(owner.run(selected))
        self.assertEqual(observed, ['second_returned', 'first_finally_joined_second'])
        self.assertEqual(len(owner.tasks), 2)
        self.assertIn(originals[0], owner.tasks)
        self.assertTrue(originals[0].done())
        self.assertEqual(sdk_registry, {})
        self.assertEqual(sorted(value['outcome'] for value in owner.tasks.values()), ['cancelled', 'returned'])
        self.assertFalse(owner.unknown)
        self.assertTrue(all(task.done() for task in owner.tasks))

    def test_failure_trace_excludes_content_and_caps_original_metadata(self):
        sentinels = ['synthetic-secret-123', 'synthetic private content', 'https://private.invalid/token', '/private/user/secret-file']
        async def check():
            owner = fixture['StockTaskOwner']()
            previous = main_globals['current_stock_owner']
            original = None
            try:
                main_globals['current_stock_owner'] = owner
                error = ValueError(' '.join(sentinels))
                async def fail():
                    raise error
                original = asyncio.create_task(fail())
                owner.retain(original)
                await asyncio.sleep(0)
                trace = fixture['StockFinalTrace']()
                trace.begin('group', ' '.join(sentinels), ' '.join(reversed(sentinels)))
                for _ in range(132):
                    trace.record('handler', responsePresent=True)
                output = io.StringIO()
                with contextlib.redirect_stdout(output):
                    trace.failure('deadline_during_read')
                value = json.loads(output.getvalue())
                self.assertEqual(len(value['events']), 128)
                self.assertEqual(value['dropped'], 4)
                self.assertEqual(value['originalTasks'][0]['errorType'], 'ValueError')
                self.assertEqual(value['originalTasks'][0]['stack'], [])
                for sentinel in sentinels:
                    self.assertNotIn(sentinel, output.getvalue())
                outcomes = await asyncio.gather(original, return_exceptions=True)
                self.assertIs(outcomes[0], error)
            finally:
                main_globals['current_stock_owner'] = previous
                if original is not None and not original.done():
                    original.cancel()
                    await asyncio.gather(original, return_exceptions=True)
        asyncio.run(check())

    def test_original_background_failure_cannot_report_success(self):
        error = ValueError('synthetic_original_task_failure')
        async def selected():
            async def fail():
                raise error
            asyncio.create_task(fail())
            await asyncio.sleep(0)
        owner = fixture['StockTaskOwner']()
        with self.assertRaises(BaseExceptionGroup) as caught:
            asyncio.run(owner.run(selected))
        self.assertEqual(caught.exception.exceptions, (error,))
        self.assertFalse(owner.unknown)
        self.assertTrue(all(task.done() for task in owner.tasks))

    def test_primary_and_original_task_failure_remain_distinct(self):
        primary = AssertionError('synthetic_primary')
        background = ValueError('synthetic_background')
        async def selected():
            async def fail():
                raise background
            asyncio.create_task(fail())
            await asyncio.sleep(0)
            raise primary
        owner = fixture['StockTaskOwner']()
        with self.assertRaises(BaseExceptionGroup) as caught:
            asyncio.run(owner.run(selected))
        self.assertEqual(caught.exception.exceptions, (primary, background))
        self.assertTrue(all(task.done() for task in owner.tasks))

    def test_foreign_symlink_shell_root_refuses_without_touching_target(self):
        with tempfile.TemporaryDirectory() as parent:
            target = Path(parent) / 'foreign'
            target.mkdir(mode=0o700)
            marker = target / 'untouched'
            marker.write_text('synthetic')
            link = Path(parent) / 'unboundchat-hermes-stock.foreign'
            link.symlink_to(target, target_is_directory=True)
            with patch.dict(os.environ, {'TMPDIR': str(link)}):
                with self.assertRaisesRegex(AssertionError, '^stock_shell_private_root_invalid$'):
                    with fixture['isolated_stock_home']():
                        self.fail('foreign shell root admitted')
            self.assertEqual(marker.read_text(), 'synthetic')
            self.assertEqual(list(target.iterdir()), [marker])

    def test_unknown_home_survives_actual_owned_shell_ancestor_removal(self):
        with tempfile.TemporaryDirectory() as parent:
            run_root = Path(parent) / 'unboundchat-hermes-stock.contract'
            run_root.mkdir(mode=0o700)
            observed = []
            previous_run = main_globals['run']
            previous_argv = sys.argv[:]
            async def unknown(_base, _source, _cohort):
                home = Path(os.environ['HERMES_HOME'])
                observed.append(home)
                (home / 'synthetic-marker').write_text('owned')
                main_globals['current_stock_owner'].unknown = True
                raise ValueError('synthetic_primary')
            try:
                main_globals['run'] = unknown
                sys.argv[:] = ['stock_fixture_contract', '--hermes-source', parent]
                with patch.dict(os.environ, {'TMPDIR': str(run_root)}):
                    with self.assertRaisesRegex(ValueError, '^synthetic_primary$'):
                        fixture['main']()
                shutil.rmtree(run_root)
                self.assertEqual(observed[0].parent, Path(parent))
                self.assertTrue((observed[0] / 'synthetic-marker').is_file())
            finally:
                main_globals['run'] = previous_run
                sys.argv[:] = previous_argv
                for home in observed:
                    shutil.rmtree(home)


if __name__ == '__main__':
    if '--old-deadline-negative-control' in sys.argv:
        sys.argv.remove('--old-deadline-negative-control')
        fixture['wait_stock_projected'] = old_projected
    if '--old-cursor-negative-control' in sys.argv:
        sys.argv.remove('--old-cursor-negative-control')
        fixture['wait_stock_projected'] = old_cursor_projected
    unittest.main()
