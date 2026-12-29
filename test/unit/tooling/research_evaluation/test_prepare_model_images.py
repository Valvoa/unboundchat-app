# SPDX-License-Identifier: MIT
import base64
import copy
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from prepare_hermes_task import prepare


class PrepareModelImagesTest(unittest.TestCase):
    def test_actual_seed_manifest_mapping_and_rejections(self):
        data = base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aD1kAAAAASUVORK5CYII=')
        digest = hashlib.sha256(data).hexdigest()
        image = dict(path='/chat/image.png', sha256=digest, mime_type='image/png', required_tool='vision_analyze')
        task = dict(id='image-admission', question='Inspect image.', source_routes=[], source_receipts=[],
                    model_profile={'supports_vision': True}, qualification=dict(source_status='qualified',
                    oracle_status='qualified', scope='bounded_subquestion_not_whole_original'),
                    seed_files=[dict(path=image['path'], sha256=digest, mime_type='image/png', content_base64=base64.b64encode(data).decode())],
                    oracles=dict(artifacts=[], required_model_images=[image]))
        for namespace in [None, 'virtual_chat_v2']:
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                value = copy.deepcopy(task)
                if namespace:
                    value['qualification']['workspace_namespace'] = namespace
                source = root / 'task.json'
                source.write_text(json.dumps(value))
                prepare(source, root / 'corpus', root / 'profile')
                manifest = json.loads((root / 'corpus/manifest.json').read_text())
                descriptor = manifest['seeded_images'][0]
                self.assertEqual(descriptor['path'], image['path'] if namespace else str(root / 'profile/workspace/image.png'))
                self.assertEqual(descriptor['virtual_path'], image['path'])
                self.assertEqual(descriptor['sha256'], digest)
                self.assertEqual(descriptor['bytes'], len(data))
        for mutation in [None, {'supports_vision': False}, {'supports_vision': 'true'}]:
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                value = copy.deepcopy(task)
                value['model_profile'] = mutation
                source = root / 'task.json'
                source.write_text(json.dumps(value))
                with self.assertRaises(ValueError):
                    prepare(source, root / 'corpus', root / 'profile')
