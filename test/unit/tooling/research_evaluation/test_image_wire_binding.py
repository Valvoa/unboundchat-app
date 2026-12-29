# SPDX-License-Identifier: MIT
import base64,copy,hashlib,sys,unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[4]/'tool/research_evaluation'))
from original_image_wire_binding import bind
class ImageWireBindingTest(unittest.TestCase):
    def setUp(self):
        self.data=b'\x89PNG\r\n\x1a\ncontrolled image bytes'
        self.seed=dict(path='/chat/seed.png',virtual_path='/chat/seed.png',sha256=hashlib.sha256(self.data).hexdigest(),mime_type='image/png',bytes=len(self.data))
        self.worker=dict(self.seed,source_sha256=self.seed['sha256'],tool_call_id='actual-vision',tool_name='vision_analyze',native_vision=True,sequence=1)
        self.calls=[dict(name='vision_analyze',tool_call_id='actual-vision',model_image_tool_receipts=[self.worker])]
        self.message=dict(role='tool',tool_call_id='actual-vision',content=[dict(type='image_url',image_url=dict(url='data:image/png;base64,'+base64.b64encode(self.data).decode()))])
    def check(self,message=None,calls=None,seeds=None):
        return bind([message or self.message],enabled=True,seeded_images=seeds or [self.seed],trusted_calls=self.calls if calls is None else calls,sequence=2)
    def test_name_stripped_wire_binds_actual_worker_and_keeps_vision_oracle(self):
        row=self.check()[0]
        self.assertEqual(row['tool_name'],'vision_analyze');self.assertEqual(row['sha256'],self.seed['sha256'])
        from model_image_qualification import qualify
        requirement=dict(path='/chat/seed.png',sha256=self.seed['sha256'],mime_type='image/png',required_tool='vision_analyze')
        self.assertEqual(qualify([requirement],dict(local_source_call_receipts=self.calls,main_model_image_receipts=[row]))['status'],'passed')
    def test_wrong_identity_changed_bytes_unseeded_mutation_and_name_only_spoof_rejected(self):
        for kind in ['identity','bytes','unseeded','mutation','name_only','wrong_name','wrong_role','read_file']:
            with self.subTest(kind=kind):
                message=copy.deepcopy(self.message);calls=copy.deepcopy(self.calls);seeds=[copy.deepcopy(self.seed)]
                if kind=='identity':message['tool_call_id']='forged'
                if kind=='bytes':message['content'][0]['image_url']['url']='data:image/png;base64,'+base64.b64encode(self.data+b'changed').decode()
                if kind=='unseeded':seeds[0]['path']='/chat/other.png'
                if kind=='mutation':calls[0]['model_image_tool_receipts'][0]['source_sha256']='0'*64
                if kind=='name_only':message['name']='vision_analyze';calls=[]
                if kind=='wrong_name':message['name']='read_file'
                if kind=='wrong_role':message['role']='user'
                if kind=='read_file':calls[0]['name']='read_file'
                with self.assertRaises(ValueError):self.check(message,calls,seeds)
