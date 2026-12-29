# SPDX-License-Identifier: MIT
import importlib.util
import json
from pathlib import Path
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[4]
spec = importlib.util.spec_from_file_location('evaluation_protocol', ROOT / 'tool/research_evaluation/protocol.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class ProtocolTest(unittest.TestCase):
    def test_atomic_round_trip_and_measured_usage(self):
        with tempfile.TemporaryDirectory() as directory:
            exchange = module.ModelExchange(directory, 'synthetic', timeout=2)
            def reasoner():
                request = Path(directory) / 'model-000001.request.json'
                import time
                while not request.exists():
                    time.sleep(.01)
                value = json.loads(request.read_text())
                self.assertEqual(value['payload']['tools'][0]['function']['name'], 'read_file')
                value['operation'] = 'model_response'
                value['payload'] = dict(content='', complete=False, tool_calls=[dict(
                    name='read_file', arguments_json='{"path":"report.json"}', id='call-1')],
                    usage=dict(input_tokens=20, output_tokens=5))
                module.atomic_json(Path(directory) / 'model-000001.response.json', value)
            thread = threading.Thread(target=reasoner)
            thread.start()
            result = exchange.request([], [dict(function=dict(name='read_file'))])
            thread.join()
            self.assertEqual(result['tool_calls'][0]['name'], 'read_file')
            self.assertEqual(exchange.receipts[0]['usage']['input_tokens'], 20)

    def test_stale_response_and_call_budget_fail_closed(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'model-000001.response.json'
            module.atomic_json(path, {})
            with self.assertRaisesRegex(RuntimeError, 'Stale'):
                module.ModelExchange(directory, 'run').request([], [])
            with self.assertRaisesRegex(RuntimeError, 'budget'):
                module.ModelExchange(directory, 'run', max_calls=0).request([], [])

    def test_deadline_is_bounded(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(TimeoutError):
                module.ModelExchange(directory, 'run', timeout=.01).request([], [])


if __name__ == '__main__':
    unittest.main()
