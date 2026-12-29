# SPDX-License-Identifier: MIT
import base64
import copy
import hashlib
import sys
from pathlib import Path
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))


class SourceInspectionEvidenceTest(unittest.TestCase):
    def setUp(self):
        self.raw = '<html><h1>Source &amp; method</h1><p>alpha</p><p>beta</p><script>hidden()</script></html>'
        self.derived = b'Source & method\nalpha\nbeta'
        raw_sha = hashlib.sha256(self.raw.encode()).hexdigest()
        derived_sha = hashlib.sha256(self.derived).hexdigest()
        self.task = dict(qualification=dict(source_inspection_contract='source_inspection_evidence_v1',local_source_contract='stable_native_source_union_v1'),
            source_routes=[dict(url='https://www.sqlite.org/doc.html',body=self.raw,status_code=200,headers={'Content-Type':'text/html; charset=utf-8'})],
            source_receipts=[dict(url='https://www.sqlite.org/doc.html',sha256=raw_sha,bytes=len(self.raw.encode()),mime_type='text/html')],
            seed_files=[dict(path='/chat/source.txt',mime_type='text/plain',sha256=derived_sha,content_base64=base64.b64encode(self.derived).decode())],
            local_source_companion_provenance=[dict(path='/chat/source.txt',sha256=derived_sha,origin_url='https://www.sqlite.org/doc.html',parent_raw_sha256=raw_sha,algorithm='html_visible_normalized_v1',full_source=True)],oracles=dict(required_source_urls=['https://www.sqlite.org/doc.html'],required_local_sources=[dict(path='/chat/source.txt',sha256=derived_sha,required_tool='read_file',encoding='text',offset=1,limit=3)]))

    def proof(self, task=None):
        from source_inspection_evidence import reproduce_source_companions
        return reproduce_source_companions(self.task if task is None else task)

    def test_complete_parent_reproduces_allbytes_without_acquisition_or_native_credit(self):
        result = self.proof()
        self.assertEqual(result['status'],'reproduced_pretrial_only')
        self.assertEqual(result['sources'][0]['derived_sha256'], hashlib.sha256(self.derived).hexdigest())
        self.assertFalse(result['source_inspection_qualified'])
        self.assertFalse(result['network_acquisition_qualified'])
        self.assertFalse(result['mandatory_fault_recovery_qualified'])

    def test_forged_parent_url_fullparagraph_only_unknown_transform_and_route_header_refused(self):
        for mutation in ['parent','url','paragraph','transform','header','receipt','whole','oversized']:
            task = copy.deepcopy(self.task)
            row=task['local_source_companion_provenance'][0]
            if mutation=='parent': row['parent_raw_sha256']='0'*64
            elif mutation=='url': row['origin_url']='https://www.sqlite.org/foreign.html'
            elif mutation=='paragraph':
                text=b'alpha'; digest=hashlib.sha256(text).hexdigest(); row['sha256']=digest
                task['seed_files'][0].update(sha256=digest,content_base64=base64.b64encode(text).decode())
            elif mutation=='transform': row['algorithm']='execute arbitrary code'
            elif mutation=='header': task['source_routes'][0]['headers']['Content-Type']='application/pdf'
            elif mutation=='receipt': task['source_receipts'][0]['bytes']=True
            elif mutation=='whole': row['full_source']=False
            else: task['source_routes'][0]['body']='x'*(512*1024+1)
            with self.subTest(mutation=mutation),self.assertRaises(ValueError): self.proof(task)

    def test_fixed_complete_node_transform_entities_crlf_and_suppression(self):
        from source_inspection_evidence import reproduce_html
        output, recipe = reproduce_html(b'<p>A&amp;B\r\nC</p><style>hidden</style>D', 'html_visible_nodes_lf_v1')
        self.assertEqual(output, b'A&B\nC\nD\n')
        self.assertEqual(recipe, 'html_visible_nodes_lf_v1')

    def test_cli_exclusive_output_and_exact_manifest_binding(self):
        import json
        import tempfile
        from source_inspection_evidence import main
        with tempfile.TemporaryDirectory() as directory:
            manifest, output = Path(directory)/'task.json', Path(directory)/'proof.json'
            manifest.write_text(json.dumps(self.task))
            main(['--manifest',str(manifest),'--output',str(output)])
            receipt=json.loads(output.read_text())
            self.assertEqual(receipt['manifest_sha256'], hashlib.sha256(manifest.read_bytes()).hexdigest())
            with self.assertRaises(ValueError): main(['--manifest',str(manifest),'--output',str(output)])
            self.assertFalse(receipt['mandatory_fault_recovery_qualified'])

    def test_malformed_required_source_and_url_fail_closed(self):
        for oracles in [None, True, {'required_source_urls': [{}]}, {'required_source_urls': ['https://www.sqlite.org/missing']}]:
            task=copy.deepcopy(self.task);task['oracles']=oracles
            with self.subTest(oracles=oracles),self.assertRaises(ValueError):self.proof(task)
        task=copy.deepcopy(self.task);task['local_source_companion_provenance'][0]['origin_url']=' https://www.sqlite.org/doc.html'
        with self.assertRaises(ValueError):self.proof(task)

    def test_admission_empty_duplicate_url_missing_and_out_of_bounds_ranges_refuse(self):
        from source_inspection_evidence import validate_inspection_ranges
        for urls in [[], ['https://www.sqlite.org/doc.html']*2]:
            bad=copy.deepcopy(self.task);bad['oracles']['required_source_urls']=urls
            with self.subTest(urls=urls),self.assertRaises(ValueError):self.proof(bad)
        for offset,limit in [(True,3),(1,True),(0,3),(1,4),(1,2001),(1.0,3)]:
            bad=copy.deepcopy(self.task);bad['oracles']['required_local_sources'][0].update(offset=offset,limit=limit)
            with self.subTest(offset=offset,limit=limit),self.assertRaises(ValueError):validate_inspection_ranges(bad,self.proof(bad))

    def test_explicit_inspection_requires_union_ranges_and_actual_declared_fault(self):
        from source_inspection_evidence import enabled, qualify_inspection, validate_inspection_ranges
        task=copy.deepcopy(self.task)
        task['qualification']['local_source_contract']='stable_native_source_union_v1'
        task['oracles']={'required_source_urls':['https://www.sqlite.org/doc.html'],
            'required_local_sources':[dict(path='/chat/source.txt',sha256=task['seed_files'][0]['sha256'],required_tool='read_file',encoding='text',offset=1,limit=3)]}
        self.assertTrue(enabled(task))
        reproduced=self.proof(task)
        native={'contract':'stable_native_source_union_v1','checks':[dict(path='/chat/source.txt',passed=True,covered_intervals=[[1,4]],uncovered_intervals=[],observations=[{'actual_native_processing':True}])]}
        self.assertTrue(qualify_inspection(task,reproduced,native,faults_qualified=True)['passed'])
        self.assertFalse(qualify_inspection(task,reproduced,native,faults_qualified=False)['passed'])
        for mode in ['no_checks','gap','wrong_path','legacy','no_observation']:
            bad=copy.deepcopy(native)
            if mode=='no_checks':bad['checks']=[]
            elif mode=='gap':bad['checks'][0].update(covered_intervals=[[1,3]],uncovered_intervals=[[3,4]])
            elif mode=='wrong_path':bad['checks'][0]['path']='/chat/foreign.txt'
            elif mode=='legacy':bad['contract']='stable_native_source_processing_v1'
            else:bad['checks'][0]['observations']=[]
            with self.subTest(mode=mode):self.assertFalse(qualify_inspection(task,reproduced,bad,faults_qualified=True)['passed'])
        task['oracles']['required_local_sources']=[]
        with self.assertRaises(ValueError):validate_inspection_ranges(task,reproduced)
        task['qualification']['local_source_contract']='legacy'
        with self.assertRaises(ValueError):enabled(task)

    def test_actual_pinned_external_profile_and_forged_profile_refused(self):
        import json,tempfile
        from source_inspection_evidence import reproduce_external_profile,PINNED_PYTHON
        python=Path(PINNED_PYTHON)
        self.assertTrue(python.is_file(), 'Pinned stdlib evaluator interpreter is required')
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory);manifest=root/'task.json';boundary=root/'boundary.json';profile_file=root/'profile.json'
            manifest.write_text(json.dumps(self.task));boundary.write_text('{}')
            module=Path(sys.modules['source_inspection_evidence'].__file__)
            digest=lambda path:hashlib.sha256(path.read_bytes()).hexdigest()
            profile=dict(version=1,profile='fixed_html_reproduction_v1',python=PINNED_PYTHON,
                python_sha256=digest(python),helper_sha256=digest(module),resolver_sha256=digest(module.with_name('fixture_blobs.py')),
                task_sha256=digest(manifest),boundary_sha256=digest(boundary))
            def environment(value):
                profile_file.write_text(json.dumps(value))
                return {'UNBOUND_SOURCE_INSPECTION_PROFILE_FILE':str(profile_file),'UNBOUND_SOURCE_INSPECTION_PROFILE_SHA256':digest(profile_file),'UNBOUND_NATIVE_TASK_BOUNDARY':str(boundary)}
            receipt=reproduce_external_profile(manifest,self.task,{'/chat/source.txt':self.derived},environment(profile))
            self.assertEqual(receipt['prelaunch_interpreter'],PINNED_PYTHON)
            self.assertFalse(receipt['source_inspection_qualified'])
            for mutation in ['binary','task','boundary','helper','extra','bool_version']:
                modified=copy.deepcopy(profile)
                if mutation=='binary':modified['python']=str(root/'unapproved-python')
                elif mutation=='extra':modified['command']='unapproved'
                elif mutation=='bool_version':modified['version']=True
                else:modified[mutation+'_sha256']='0'*64
                with self.subTest(mutation=mutation),self.assertRaises(ValueError):reproduce_external_profile(manifest,self.task,{'/chat/source.txt':self.derived},environment(modified))
            with self.assertRaises(ValueError):reproduce_external_profile(manifest,self.task,{'/chat/source.txt':self.derived},{})

    def test_unknown_contract_unresolved_blob_and_no_metadata_only_credit(self):
        for mode in [None,True,{},'unknown']:
            task=copy.deepcopy(self.task);task['qualification']['source_inspection_contract']=mode
            with self.subTest(mode=mode),self.assertRaises(ValueError):self.proof(task)
        task=copy.deepcopy(self.task);task['seed_files'][0].pop('content_base64');task['seed_files'][0]['content_blob_sha256']=task['seed_files'][0]['sha256']
        with self.assertRaises(ValueError):self.proof(task)
        task=copy.deepcopy(self.task);task['local_source_companion_provenance']=[]
        with self.assertRaises(ValueError):self.proof(task)

if __name__=='__main__':unittest.main()
