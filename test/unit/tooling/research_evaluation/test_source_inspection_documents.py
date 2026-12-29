# SPDX-License-Identifier: MIT
import base64
import copy
import hashlib
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from source_inspection_documents import reproduce_document_graph
from document_source_reproduction import reproduce


def sha(data):
    return hashlib.sha256(data).hexdigest()


class DocumentGraphTest(unittest.TestCase):
    def setUp(self):
        raw = b'<h1>complete title</h1><p>complete body</p>'
        from source_representation import source_text_v1
        output = source_text_v1(raw.decode()).encode()
        capture = dict(url='https://official.example/document', raw_sha256=sha(raw), raw_bytes=len(raw),
            mime_type='text/html', captured_utc='2026-10-03T00:00:00Z', authority='controlled official fixture')
        parent = dict(path='/chat/source.html', source_url=capture['url'], sha256=sha(raw), bytes=len(raw),
            mime_type='text/html', capture_provenance_sha256=sha(json.dumps(capture,sort_keys=True,separators=(',',':')).encode()))
        node = dict(path='/chat/source.txt', origin_url=capture['url'], sha256=sha(output), bytes=len(output),
            mime_type='text/plain', parent_sha256=sha(raw), recipe='html_source_text_v1_strict_utf8', full_source=True)
        self.task = dict(qualification=dict(source_reproduction_contract='fixed_document_reproduction_v2',
            source_inspection_contract='source_inspection_evidence_v1',local_source_contract='stable_native_source_union_v1'),
            source_document_parents=[parent],source_receipts=[capture],local_source_companion_provenance=[node],
            source_routes=[dict(url=capture['url'],body=raw.decode(),headers={'content-type':'text/html'},status_code=200)],
            seed_files=[dict(path=parent['path'],sha256=sha(raw),mime_type='text/html',content_base64=base64.b64encode(raw).decode()),
                dict(path=node['path'],sha256=sha(output),mime_type='text/plain',content_base64=base64.b64encode(output).decode())],
            oracles=dict(required_source_urls=[capture['url']]))
        self.authority = copy.deepcopy(self.task['source_document_parents'])

    def call(self, task=None):
        return reproduce_document_graph(task or self.task,approved_parents=self.authority)

    def test_complete_graph_is_only_preprocessing(self):
        r=self.call()
        self.assertEqual(len(r['sources']),1)
        self.assertEqual(r['reproduction_contract'],'fixed_document_reproduction_v2')
        for key in ['native_consumption_qualified','source_inspection_qualified','network_acquisition_qualified','mandatory_fault_recovery_qualified']:
            self.assertIs(r[key],False)

    def test_parent_authority_and_capture_must_all_join(self):
        for field,value in [('sha256','0'*64),('source_url','https://other.example/'),('bytes',1),('mime_type','application/pdf'),('capture_provenance_sha256','0'*64)]:
            d=copy.deepcopy(self.task);d['source_document_parents'][0][field]=value
            with self.subTest(field=field),self.assertRaises(ValueError):self.call(d)
        d=copy.deepcopy(self.task);d['source_receipts'][0]['captured_utc']='changed'
        with self.assertRaises(ValueError):self.call(d)

    def test_changed_parent_bytes_reject_before_recipe(self):
        d=copy.deepcopy(self.task);d['seed_files'][0]['content_base64']=base64.b64encode(b'<p>changed</p>').decode()
        with self.assertRaises(ValueError):self.call(d)

    def test_partial_output_cannot_self_authorize_its_new_digest(self):
        d=copy.deepcopy(self.task);partial=b'complete title'
        d['seed_files'][1].update(sha256=sha(partial),content_base64=base64.b64encode(partial).decode())
        d['local_source_companion_provenance'][0].update(sha256=sha(partial),bytes=len(partial))
        with self.assertRaises(ValueError):self.call(d)

    def test_unknown_recipe_task_executable_and_false_complete_reject(self):
        for delta in [{'recipe':'paragraph_selection'},{'executable':'/usr/bin/pdftotext'},{'full_source':False},{'sha256':'0'*64}]:
            d=copy.deepcopy(self.task);d['local_source_companion_provenance'][0].update(delta)
            with self.subTest(delta=delta),self.assertRaises(ValueError):self.call(d)

    def test_duplicate_parent_output_seed_capture_route_and_conflict_reject(self):
        for key in ['source_document_parents','local_source_companion_provenance','seed_files','source_receipts','source_routes']:
            d=copy.deepcopy(self.task);d[key].append(copy.deepcopy(d[key][0]))
            with self.subTest(key=key),self.assertRaises(ValueError):self.call(d)

    def test_missing_cycle_or_wrong_origin_parent_reject(self):
        for delta in [{'parent_sha256':'0'*64},{'parent_sha256':self.task['local_source_companion_provenance'][0]['sha256']},{'origin_url':'https://other.example/'}]:
            d=copy.deepcopy(self.task);d['local_source_companion_provenance'][0].update(delta)
            with self.subTest(delta=delta),self.assertRaises(ValueError):self.call(d)

    def test_route_failure_or_changed_body_is_not_accepted_capture(self):
        for delta in [{'status_code':403},{'status_code':True},{'body':'different'},{'headers':{'content-type':'application/pdf'}}]:
            d=copy.deepcopy(self.task);d['source_routes'][0].update(delta)
            with self.subTest(delta=delta),self.assertRaises(ValueError):self.call(d)

    def test_unknown_mode_missing_native_contract_and_empty_required_reject(self):
        for delta in [{'source_reproduction_contract':'unknown'},{'local_source_contract':None}]:
            d=copy.deepcopy(self.task);d['qualification'].update(delta)
            with self.assertRaises(ValueError):self.call(d)
        for urls in [[],['https://missing.example/'],self.task['oracles']['required_source_urls']*2]:
            d=copy.deepcopy(self.task);d['oracles']['required_source_urls']=urls
            with self.assertRaises(ValueError):self.call(d)


if __name__=='__main__':unittest.main()
