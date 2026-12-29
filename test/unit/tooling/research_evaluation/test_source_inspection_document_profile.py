# SPDX-License-Identifier: MIT
import copy
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0,str(Path(__file__).resolve().parents[4]/'tool/research_evaluation'))
from source_inspection_document_profile import validate_profile,read_profile


def sha(path):return hashlib.sha256(path.read_bytes()).hexdigest()


class DocumentProfileTest(unittest.TestCase):
    def setUp(self):
        self.owner=tempfile.TemporaryDirectory();self.addCleanup(self.owner.cleanup);self.root=Path(self.owner.name)
        names=['source_inspection_evidence.py','fixture_blobs.py','document_source_reproduction.py','source_inspection_documents.py',
            'source_inspection_document_profile.py','source_representation.py','task.json','boundary.json','source_inspection_owner.py']
        for name in names:(self.root/name).write_text('controlled '+name)
        self.exe=self.root/'pdftotext';self.exe.write_text("#!/bin/sh\nprintf 'controlled Poppler\\n' >&2\n");self.exe.chmod(0o700)
        self.python=Path(sys.executable).resolve()
        self.profile=dict(owner_module_sha256=sha(self.root/'source_inspection_owner.py'),namespace_owner_contract='bounded_document_namespace_owner_v1',namespace_tool=dict(executable=str(self.exe),executable_sha256=sha(self.exe)),version=2,profile='fixed_document_reproduction_v2',python=str(self.python),python_sha256=sha(self.python),
            helper_sha256=sha(self.root/names[0]),resolver_sha256=sha(self.root/names[1]),document_module_sha256=sha(self.root/names[2]),
            graph_module_sha256=sha(self.root/names[3]),profile_module_sha256=sha(self.root/names[4]),representation_module_sha256=sha(self.root/names[5]),
            task_sha256=sha(self.root/'task.json'),boundary_sha256=sha(self.root/'boundary.json'),
            pdf_tool=dict(executable=str(self.exe),executable_sha256=sha(self.exe),version_response='controlled Poppler',operator_authority_receipt='controlled external fixture authority'),
            raw_parent_bindings=[dict(path='/chat/raw.pdf',source_url='https://official.example/',sha256='a'*64,bytes=17,mime_type='application/pdf',capture_provenance_sha256='b'*64)])

    def call(self,profile=None):return validate_profile(profile or self.profile,manifest=self.root/'task.json',boundary=self.root/'boundary.json',helper=self.root/'source_inspection_evidence.py',pinned_python=str(self.python),validate_tool=True)

    def test_explicit_external_complete_pins_validate(self):
        pins,tool=self.call();self.assertEqual(tool.executable,self.exe);self.assertEqual(pins['task_sha256'],self.profile['task_sha256'])

    def test_changed_each_pinned_module_manifest_boundary_and_operator_binary_refuse(self):
        for name in ['source_inspection_evidence.py','fixture_blobs.py','document_source_reproduction.py','source_inspection_documents.py',
                     'source_inspection_document_profile.py','source_representation.py','source_inspection_owner.py','task.json','boundary.json','pdftotext']:
            p=self.root/name;old=p.read_bytes();p.write_bytes(old+b'changed')
            with self.subTest(name=name),self.assertRaises(ValueError):self.call()
            p.write_bytes(old)

    def test_unknown_profile_bool_version_extra_keys_and_changed_version_refuse(self):
        for delta in [{'version':True},{'version':2.0},{'profile':'fixed_html_reproduction_v1'},{'command':'injected'}]:
            p=copy.deepcopy(self.profile);p.update(delta)
            with self.assertRaises(ValueError):self.call(p)
        p=copy.deepcopy(self.profile);p['pdf_tool']['version_response']='different'
        with self.assertRaises(ValueError):self.call(p)
        p=copy.deepcopy(self.profile);p['pdf_tool']['arguments']=['-f','1']
        with self.assertRaises(ValueError):self.call(p)

    def test_symlink_tool_and_unknown_profile_file_hash_refuse(self):
        link=self.root/'tool-link';link.symlink_to(self.exe);p=copy.deepcopy(self.profile);p['pdf_tool']['executable']=str(link)
        with self.assertRaises(ValueError):self.call(p)
        f=self.root/'profile.json';f.write_text(json.dumps(self.profile))
        self.assertEqual(read_profile(f,sha(f)),self.profile)
        with self.assertRaises(ValueError):read_profile(f,'0'*64)


if __name__=='__main__':unittest.main()
