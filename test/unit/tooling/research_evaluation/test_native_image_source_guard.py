# SPDX-License-Identifier: MIT
import hashlib,os,sys,tempfile,unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[4]/'tool/research_evaluation'))
from tool_worker_client import OriginalToolWorker
@unittest.skipUnless(all(os.environ.get(key) for key in ['UNBOUND_HERMES_UPSTREAM','UNBOUND_HERMES_PYTHON','UNBOUND_VISION_SEED_FILE']),'Pinned native vision fixture required; skip cannot qualify')
class NativeImageSourceGuardTest(unittest.TestCase):
    def test_actual_mutated_and_unseeded_image_sources_do_not_produce_main_image_proof(self):
        for condition in ['mutation','unseeded']:
            with self.subTest(condition=condition),tempfile.TemporaryDirectory() as directory:
                root=Path(directory);workspace=root/'workspace';corpus=root/'corpus';workspace.mkdir();corpus.mkdir()
                data=Path(os.environ['UNBOUND_VISION_SEED_FILE']).read_bytes();image=workspace/'seed.png';image.write_bytes(data)
                descriptor=dict(path=str(image),virtual_path='/chat/seed.png',sha256=hashlib.sha256(data).hexdigest(),mime_type='image/png',bytes=len(data))
                worker=OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'],os.environ['UNBOUND_HERMES_UPSTREAM'],corpus,root/'profile',dict(sources={},model_profile=dict(supports_vision=True),seeded_images=[descriptor]),workspace=workspace,toolsets=('vision',),timeout=30)
                try:
                    if condition=='mutation':image.write_bytes(data+b'controlled mutation')
                    else:image=workspace/'unseeded.png';image.write_bytes(data)
                    result=worker.call('vision_analyze',dict(image_url=str(image)),'controlled','native-image')
                    self.assertNotIn('_multimodal',result)
                    receipt=worker.receipts[-1]
                    self.assertEqual(receipt['model_image_tool_receipts'],[])
                    self.assertEqual(receipt['network_violations'],[])
                finally:worker.close()
