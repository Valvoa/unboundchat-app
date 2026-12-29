# SPDX-License-Identifier: MIT
"""Offline bridge contracts; transport and MCP SDK boundaries are test doubles."""
import asyncio
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import re
import sys
import types
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[4]
SOURCE = ROOT / 'tool/agent-test-mcp'


def load_modules():
    # Exercise the real bridge without requiring an MCP runtime or network.
    ws = types.ModuleType('websockets')
    ws.WebSocketException = type('WebSocketException', (Exception,), {})
    ws.connect = None
    server_sdk = types.ModuleType('mcp.server')
    server_sdk.Server = object
    stdio = types.ModuleType('mcp.server.stdio')
    stdio.stdio_server = None
    model = types.ModuleType('mcp.types')
    model.TextContent = model.Tool = object
    doubles = {'websockets': ws, 'mcp': types.ModuleType('mcp'),
               'mcp.server': server_sdk, 'mcp.server.stdio': stdio,
               'mcp.types': model}
    with patch.dict(sys.modules, doubles), patch.object(sys, 'path', [str(SOURCE), *sys.path]):
        modules = []
        for name in ('client', 'server'):
            spec = importlib.util.spec_from_file_location(name, SOURCE / f'{name}.py')
            module = importlib.util.module_from_spec(spec)
            with patch.dict(sys.modules, {'client': modules[0]} if modules else {}):
                spec.loader.exec_module(module)
            modules.append(module)
    return modules


client, server = load_modules()


class Socket:
    def __init__(self):
        self.responses = asyncio.Queue()
        self.sent = asyncio.Queue()
        self.requests = []

    async def send(self, raw):
        frame = json.loads(raw)
        self.requests.append(frame)
        await self.sent.put(frame)

    async def recv(self):
        return json.dumps(await self.responses.get())

    async def close(self):
        pass

    async def __aenter__(self):
        return self

    async def __aexit__(self, *args):
        pass


class BridgeTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.ws = Socket()
        self.bridge = server.FlutterBridge(8765)
        self.bridge._ws = self.ws
        self.log = io.StringIO()
        self.redirect = contextlib.redirect_stderr(self.log)
        self.redirect.__enter__()

    async def asyncTearDown(self):
        self.redirect.__exit__(None, None, None)
        await self.bridge.close()

    async def test_cancelled_reply_cannot_become_delete_result(self):
        first = asyncio.create_task(self.bridge.call('app.waitFor', {}))
        request = await self.ws.sent.get()
        first.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await first
        second = asyncio.create_task(self.bridge.call('app.deleteAccount', {}))
        next_request = await self.ws.sent.get()
        await self.ws.responses.put({'id': request['id'], 'result': {'wait': True}})
        await self.ws.responses.put({'id': next_request['id'], 'result': {'deleted': True}})
        self.assertEqual(await second, {'deleted': True})
        self.assertEqual(len(self.ws.requests), 2)
        self.assertIn('cancelled', self.log.getvalue())
        self.assertIn('discarded', self.log.getvalue())

    async def test_unanswered_mutation_releases_queue_and_discards_late_success(self):
        with patch.object(server, 'response_timeout', return_value=0.02, create=True):
            first = asyncio.create_task(self.bridge.call('app.deleteAccount', {}))
            request = await self.ws.sent.get()
            second = asyncio.create_task(self.bridge.call('app.stop', {}))
            try:
                with self.assertRaisesRegex(TimeoutError, 'unknown'):
                    await asyncio.wait_for(first, 0.5)
                next_request = await asyncio.wait_for(self.ws.sent.get(), 0.5)
                await self.ws.responses.put({'id': request['id'], 'result': {'deleted': True}})
                await self.ws.responses.put({'id': next_request['id'], 'result': {'stopped': True}})
                self.assertEqual(await second, {'stopped': True})
                self.assertEqual(len(self.ws.requests), 2)
                self.assertIn('timedOut', self.log.getvalue())
            finally:
                for task in (first, second):
                    task.cancel()
                await asyncio.gather(first, second, return_exceptions=True)

    async def test_matching_error_is_propagated(self):
        await self.ws.responses.put({'id': 1, 'error': {'code': 'denied', 'message': 'refused'}})
        with self.assertRaisesRegex(RuntimeError, 'denied'):
            await self.bridge.call('app.setAgentPermission', {})
        self.assertIn('request_error', self.log.getvalue())

    async def test_calls_remain_serialized(self):
        first = asyncio.create_task(self.bridge.call('app.observe', {}))
        request = await self.ws.sent.get()
        second = asyncio.create_task(self.bridge.call('app.stop', {}))
        await asyncio.sleep(0)
        self.assertTrue(self.ws.sent.empty())
        await self.ws.responses.put({'id': request['id'], 'result': {}})
        await first
        request = await self.ws.sent.get()
        await self.ws.responses.put({'id': request['id'], 'result': {}})
        await second

    async def test_bad_json_logs_code_without_content(self):
        async def malformed():
            return 'SYNTHETIC_PRIVATE_CONTENT'

        with patch.object(self.ws, 'recv', side_effect=malformed):
            with self.assertRaises(json.JSONDecodeError):
                await self.bridge.call('app.observe', {'secret': 'SYNTHETIC_PRIVATE_CONTENT'})
        events = [json.loads(line) for line in self.log.getvalue().splitlines()]
        self.assertEqual(events[-1]['errorCode'], 'request_error')
        self.assertEqual(events[-1]['errorType'], 'JSONDecodeError')
        self.assertNotIn('SYNTHETIC_PRIVATE_CONTENT', self.log.getvalue())

    async def test_stale_reply_does_not_reset_deadline(self):
        async def stale():
            await asyncio.sleep(0.005)
            return json.dumps({'id': -1, 'result': {}})

        with patch.object(self.ws, 'recv', side_effect=stale), \
                patch.object(server, 'response_timeout', return_value=0.02):
            with self.assertRaisesRegex(TimeoutError, 'unknown'):
                await asyncio.wait_for(self.bridge.call('app.observe', {}), 0.5)
        self.assertIn('response_timeout', self.log.getvalue())


class ClientTests(unittest.IsolatedAsyncioTestCase):
    async def test_default_sync_deadline_covers_healthy_twenty_second_call(self):
        ws = Socket()
        deadlines = []

        async def healthy_response(awaitable, timeout):
            deadlines.append(timeout)
            awaitable.close()
            # A virtual 20-second response must arrive before the deadline.
            if timeout <= 20:
                raise asyncio.TimeoutError()
            return json.dumps({'id': 1, 'result': {'synced': True}})

        with patch.object(client.websockets, 'connect', return_value=ws), \
                patch.object(client.asyncio, 'wait_for', side_effect=healthy_response), \
                patch.object(sys, 'argv', ['client.py', 'app.forceSync']), \
                patch.object(client.asyncio, 'run', side_effect=lambda coro: coro), \
                contextlib.redirect_stdout(io.StringIO()):
            result = await client.main()
        self.assertEqual(result, 0)
        self.assertGreater(deadlines[0], 30)

    async def test_explicit_timeout_reports_unknown_without_replay(self):
        ws = Socket()
        output = io.StringIO()
        with patch.object(client.websockets, 'connect', return_value=ws), \
                contextlib.redirect_stdout(output):
            self.assertEqual(await client.call(8765, 'app.deleteAccount', {}, 0.01), 1)
        error = json.loads(output.getvalue())['error']
        self.assertEqual(error['code'], 'response_timeout')
        self.assertIn('unknown', error['message'])
        self.assertEqual(len(ws.requests), 1)

    def test_operation_allowances_and_explicit_override(self):
        self.assertEqual(client.response_timeout('app.forceSync', {}), 45)
        self.assertEqual(client.response_timeout('app.forceSync', {'timeoutMs': 60000}), 75)
        self.assertEqual(client.response_timeout('app.waitFor', {'timeoutMs': 90000}), 105)
        self.assertGreaterEqual(client.response_timeout('app.rapidTap', {'count': 50, 'delayMs': 1000}), 65)
        self.assertEqual(client.response_timeout('app.forceSync', {}, 2), 2)


class PermissionTests(unittest.TestCase):
    def test_advertised_categories_match_dart_protocol(self):
        dart = (ROOT / 'lib/features/agent/domain/agent_permission.dart').read_text()
        extension = dart.split('extension AgentPermissionCategoryJson', 1)[1].split('///', 1)[0]
        categories = re.findall(r"AgentPermissionCategory\.\w+\s*=>\s*'([^']+)'", extension)
        self.assertEqual(len(categories), 22)
        schema = next(schema for name, _, _, schema in server.TOOLS if name == 'app_set_agent_permission')
        self.assertCountEqual(schema['properties']['category']['enum'], categories)
        self.assertEqual(schema['properties']['decision']['enum'], ['allow', 'deny'])


if __name__ == '__main__':
    unittest.main()
