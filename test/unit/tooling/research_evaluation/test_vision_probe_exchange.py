# SPDX-License-Identifier: MIT
"""Exercise the probe through the real seam with synthetic native boundaries."""
import ast
import base64
import hashlib
import json
import inspect
import os
from pathlib import Path
import sys
import tempfile
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'tool/research_evaluation'))
import original_native_vision_qualification as probe
from original_vision_proof import authorize_image, tool_image_receipt
probe_authorize = probe.authorize_image


class VisionProbeTest(unittest.TestCase):
    def test_capture_exchange_accepts_current_seam_keywords_and_stops(self):
        # Isolate the exchange contract so a provenance refusal cannot mask a
        # stale signature at this later boundary.
        tree = ast.parse(inspect.getsource(probe.worker))
        exchange = next(node for node in ast.walk(tree)
                        if isinstance(node, ast.ClassDef) and node.name == 'CaptureExchange')
        class Stop(BaseException):
            pass
        captured = []
        namespace = dict(captured=captured, image_receipts=probe.image_receipts,
                         QualificationStop=Stop)
        exec(compile(ast.Module(body=[exchange], type_ignores=[]), '<capture-contract>', 'exec'), namespace)
        with self.assertRaisesRegex(Stop, 'capture_complete_before_model_response'):
            namespace['CaptureExchange']().request([], [], request_kind='main', max_tokens=64)
        self.assertEqual(captured, [])

    def test_probe_stops_at_capture_with_independently_bound_tool_image(self):
        for broker in (False, True):
            with self.subTest(broker=broker), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                data = b'\x89PNG\r\n\x1a\n' + b'x' * (179177 - 8)
                image = root / 'siemens-sg8-page5.png'
                image.write_bytes(data)
                digest = hashlib.sha256(data).hexdigest()
                seed = dict(path=str(image), virtual_path='/chat/siemens-sg8-page5.png',
                    sha256=digest, mime_type='image/png', bytes=len(data))
                result = dict(_multimodal=True, meta=dict(native_vision=True), content=[
                    dict(type='image_url', image_url=dict(url='data:image/png;base64,' + base64.b64encode(data).decode()))])
                class Prep:
                    def _model_supports_vision(self): return True
                    def _tool_result_content_for_active_model(self, name, result): return result['content']
                    def _prepare_messages_for_non_vision_model(self, messages): return messages
                class Dispatcher:
                    def __init__(self, descriptor): self.calls = []
                    def __call__(self, name, arguments, task_id, tool_call_id):
                        try:
                            descriptor = authorize_image(arguments, root, [seed], True)
                        except ValueError:
                            return dict(error='original_vision_seed_scope_denied')
                        receipt = tool_image_receipt(result, descriptor, tool_call_id, 1)
                        self.calls.append(dict(name=name, tool_call_id=tool_call_id, model_image_tool_receipts=[receipt]))
                        return result
                    def trusted_model_image_calls(self): return self.calls
                def config():
                    path = root / 'config.yaml'
                    return json.loads(path.read_text()) if path.exists() else dict(model=dict(supports_vision=True))
                def module(name, **values):
                    obj = ModuleType(name); obj.__dict__.update(values); return obj
                fake = {
                    'hermes_cli': module('hermes_cli'),
                    'hermes_cli.config': module('hermes_cli.config', load_config=config),
                    'tools': module('tools'),
                    'tools.registry': module('tools.registry', registry=SimpleNamespace(
                        get_entry=lambda name: SimpleNamespace(toolset='vision'),
                        dispatch=lambda name, arguments: result, get_schema=lambda name: {})),
                    'tools.vision_tools': module('tools.vision_tools', _should_use_native_vision_fast_path=lambda: True),
                    'agent': module('agent'),
                    'agent.vision_message_prep': module('agent.vision_message_prep', VisionMessagePrepMixin=Prep),
                    'agent.tool_dispatch_helpers': module('agent.tool_dispatch_helpers',
                        make_tool_result_message=lambda name, content, identity: dict(role='tool', content=content, tool_call_id=identity)),
                    'agent.image_routing': module('agent.image_routing', _lookup_supports_vision=lambda p, m, c: c['model']['supports_vision']),
                    'model_tools': module('model_tools', handle_function_call=lambda *a: None),
                    'openai.types.chat': module('openai.types.chat', ChatCompletion=object),
                }
                with patch.dict(sys.modules, fake), \
                     patch.dict(os.environ, HERMES_HOME=directory, TERMINAL_CWD=directory), \
                     patch('isolation.assert_network_namespace'), patch('isolation.install_socket_guard'), \
                     patch('tool_broker.DispatcherProxy', Dispatcher), patch.object(probe, 'IMAGE_SHA', digest), \
                     patch.object(probe, 'authorize_image', side_effect=lambda candidate, workspace: probe_authorize(candidate, workspace, expected_sha=digest)):
                    output = root / 'receipt.json'
                    probe.worker(SimpleNamespace(broker=broker, output=output))
                receipt = json.loads(output.read_text())
                self.assertTrue(receipt['capture_sentinel_before_response'])
                self.assertEqual(receipt['inference_calls'], 0)
                self.assertEqual(receipt['main_model_image_receipts'][0]['sha256'], digest)
                self.assertEqual(receipt['capture_exchange_image_receipts'][0]['sha256'], digest)
