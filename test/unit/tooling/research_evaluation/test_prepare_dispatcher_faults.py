# SPDX-License-Identifier: MIT
import copy,hashlib,json,sys,tempfile,unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[4]/'tool/research_evaluation'))
from prepare_hermes_task import prepare
from dispatcher_faults import PROTOCOL

class PrepareDispatcherFaultTest(unittest.TestCase):
    def test_actual_prepare_optin_and_six_authorities_preserved(self):
        for kind in ['invalid_optional_argument','excessive_batch']:
            routes=[dict(url=f'https://example.org/{i}',body=f'Controlled source {i}.') for i in range(6)]
            task=dict(id='controlled-dispatcher-admission',question='Controlled task.',source_routes=routes,source_receipts=[dict(url=r['url'],sha256=hashlib.sha256(r['body'].encode()).hexdigest()) for r in routes],qualification=dict(source_status='qualified',oracle_status='qualified',scope='bounded_subquestion_not_whole_original',dispatcher_fault_protocol=PROTOCOL),fault_schedule=[dict(boundary='dispatcher',kind=kind,public_dispatcher_validation=True)],oracles=dict(artifacts=[]))
            if kind=='excessive_batch':task['qualification']['dispatcher_fault_urls']=[r['url'] for r in routes]
            with self.subTest(kind=kind),tempfile.TemporaryDirectory() as directory:
                root=Path(directory);path=root/'task.json';path.write_text(json.dumps(task));prepare(path,root/'corpus',root/'profile',allow_supported_faults=True)
                manifest=json.loads((root/'corpus/manifest.json').read_text());self.assertEqual(manifest['dispatcher_fault_protocol'],PROTOCOL);self.assertEqual(manifest['fault_schedule'],task['fault_schedule']);self.assertEqual(set(manifest['sources']),{r['url'] for r in routes})
                for bad in [None,True,'invented']:
                    altered=copy.deepcopy(task);altered['qualification']['dispatcher_fault_protocol']=bad;path.write_text(json.dumps(altered))
                    with self.assertRaises(ValueError):prepare(path,root/'rejected',root/'rejected-profile',allow_supported_faults=True)
