# SPDX-License-Identifier: MIT
import sys
from pathlib import Path
import tempfile,json,unittest
from unittest.mock import patch
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import protocol
from original_hermes_bridge import SeamClient
from original_compression_seam import MODEL_PHASE

class Stop(BaseException):pass
class MetadataTests(unittest.TestCase):
    def test_actual_seam_and_request_metadata(self):
        with tempfile.TemporaryDirectory() as directory:
            exchange=protocol.ModelExchange(directory,'capture')
            client=SeamClient(exchange,object())
            actual=protocol.atomic_json
            def capture(path,value):
                actual(path,value)
                raise Stop()
            class Dispatcher:handle_function_call=object()
            import types
            with patch.dict(sys.modules,{'model_tools':Dispatcher,'openai.types.chat':types.SimpleNamespace(ChatCompletion=object)}),patch('protocol.atomic_json',side_effect=capture):
                for phase,native_cap in [('main',4096),('compression',None)]:
                    token=MODEL_PHASE.set(phase)
                    try:
                        with self.assertRaises(Stop):client.create(model='gpt-6.1-sol',messages=[],tools=[],max_tokens=native_cap)
                    finally:MODEL_PHASE.reset(token)
                    path=Path(directory)/f'model-{exchange.sequence:06d}.request.json';payload=json.loads(path.read_text())['payload'];receipt=client.model_phase_receipts[-1]
                    self.assertEqual(payload['request_kind'],receipt['phase']);self.assertEqual(payload['max_tokens'],receipt['native_wire_max_tokens']);self.assertEqual(payload['model_request_seq'],receipt['sequence'])
    def test_invalid_metadata_before_sequence(self):
        with tempfile.TemporaryDirectory() as directory:
            exchange=protocol.ModelExchange(directory,'strict')
            for kwargs in ({'request_kind':'vendor'},{'max_tokens':True},{'max_tokens':0}):
                with self.assertRaises(ValueError):exchange.request([],[],**kwargs)
            self.assertEqual(exchange.sequence,0)
