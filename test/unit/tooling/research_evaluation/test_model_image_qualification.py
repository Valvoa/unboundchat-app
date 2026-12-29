# SPDX-License-Identifier: MIT
"""Strict joins of independently observed vision receipt boundaries."""
import copy
import sys
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from model_image_qualification import qualify


class ModelImageQualificationTest(unittest.TestCase):
    def test_pair_requires_both_actual_boundaries(self):
        required = dict(path='/chat/image.png', sha256='a' * 64, mime_type='image/png', required_tool='vision_analyze')
        identity = dict(path='/chat/image.png', virtual_path='/chat/image.png', sha256='a' * 64,
                        mime_type='image/png', bytes=100, tool_call_id='actual-call', tool_name='vision_analyze')
        worker = dict(identity, source_sha256='a' * 64, native_vision=True)
        main = dict(identity, role='tool', model_request_sequence=2)
        result = dict(local_source_call_receipts=[dict(name='vision_analyze', tool_call_id='actual-call',
                      model_image_tool_receipts=[worker])], main_model_image_receipts=[main])
        self.assertEqual(qualify([required], result)['status'], 'passed')
        for field, value in [('sha256', 'b' * 64), ('mime_type', 'text/plain'), ('bytes', True),
                             ('tool_call_id', 'invented'), ('virtual_path', '/chat/other.png'),
                             ('role', 'assistant'), ('model_request_sequence', True)]:
            changed = copy.deepcopy(result)
            changed['main_model_image_receipts'][0][field] = value
            self.assertEqual(qualify([required], changed)['status'], 'failed', field)
        for key in result:
            changed = copy.deepcopy(result)
            changed[key] = []
            self.assertEqual(qualify([required], changed)['status'], 'failed', key)
        spoof = dict(result=dict(final_response=str(result)))
        self.assertEqual(qualify([required], spoof)['status'], 'failed')
