# SPDX-License-Identifier: MIT
"""Vision attachment source binding and fail-closed scope contract."""
import base64
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from original_vision_proof import authorize_image, main_image_receipts, supports_vision, tool_image_receipt, validate_task, PNG_MAGIC


class VisionProofTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.data = PNG_MAGIC + b'unit source bytes'
        self.image = self.root / 'page.png'
        self.image.write_bytes(self.data)
        self.row = dict(path=str(self.image), virtual_path='/chat/page.png',
            sha256=hashlib.sha256(self.data).hexdigest(), mime_type='image/png', bytes=len(self.data))
        self.part = dict(type='image_url', image_url=dict(url='data:image/png;base64,' + base64.b64encode(self.data).decode()))

    def test_strict_profile_and_false_default(self):
        self.assertFalse(supports_vision(None))
        for value in ({'supports_vision':'true'}, {'supports_vision':1}, {'supports_vision':True, 'extra':0}):
            with self.assertRaises(ValueError): supports_vision(value)

    def test_seed_source_hash_rechecked_after_mutation(self):
        self.assertEqual(authorize_image({'image_url':str(self.image)}, self.root, [self.row], True), self.row)
        self.image.write_bytes(PNG_MAGIC + b'forged new bytes')
        with self.assertRaises(ValueError): authorize_image({'image_url':str(self.image)}, self.root, [self.row], True)

    def test_remote_unseeded_and_crop_denied(self):
        for args in ({'image_url':'https://example.com/page.png'}, {'image_url':'/etc/passwd'}, {'image_url':str(self.image),'region':[0,0,1,1]}):
            with self.assertRaises(ValueError): authorize_image(args,self.root,[self.row],True)

    def test_symlink_source_denied(self):
        self.image.rename(self.root/'actual.png')
        self.image.symlink_to(self.root/'actual.png')
        with self.assertRaises(ValueError): authorize_image({'image_url':str(self.image)},self.root,[self.row],True)

    def test_false_vision_denies_actual_image(self):
        with self.assertRaises(ValueError): authorize_image({'image_url':str(self.image)},self.root,[self.row],False)

    def test_tool_and_main_metadata_bind_exact_source_and_call(self):
        result={'_multimodal':True,'meta':{'native_vision':True},'content':[self.part]}
        tool=tool_image_receipt(result,self.row,'call-1',1)
        main=main_image_receipts([dict(role='tool',name='vision_analyze',tool_call_id='call-1',content=[self.part])],True,[self.row],2,trusted_calls=[dict(name='vision_analyze',tool_call_id='call-1',model_image_tool_receipts=[tool])])[0]
        self.assertEqual((tool['sha256'],tool['tool_call_id']),(main['sha256'],main['tool_call_id']))
        self.assertEqual(main['role'],'tool')
        with self.assertRaises(ValueError):
            main_image_receipts([dict(role='tool',tool_call_id='call-1',content=[self.part])],True,[self.row],2)

    def test_forged_or_unbound_image_not_proof(self):
        bad=dict(self.row,sha256='0'*64)
        with self.assertRaises(ValueError): tool_image_receipt({'_multimodal':True,'meta':{'native_vision':True},'content':[self.part]},bad,'call-1',1)
        with self.assertRaises(ValueError): main_image_receipts([dict(role='assistant',content=[self.part])],True,[self.row],1)

    def test_required_image_oracle_binds_full_seed_bytes(self):
        required=dict(path='/chat/page.png',sha256=self.row['sha256'],mime_type='image/png',required_tool='vision_analyze')
        task={'model_profile':{'supports_vision':True},'seed_files':[dict(required)],'oracles':{'required_model_images':[required]}}
        descriptors=validate_task(task,{'/chat/page.png':self.data})
        self.assertEqual(descriptors[0]['bytes'],len(self.data))
        with self.assertRaises(ValueError):validate_task(task,{'/chat/page.png':self.data+b'forged'})


if __name__=='__main__':unittest.main()
