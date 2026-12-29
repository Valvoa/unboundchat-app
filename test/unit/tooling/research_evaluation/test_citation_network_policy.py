# SPDX-License-Identifier: MIT
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0,str(ROOT/'tool/research_evaluation'))
from prepare_hermes_task import prepare


def task():
    url='https://example.org/controlled'
    body='<p>Controlled source.</p>'
    return dict(id='citation-policy',question='Inspect supplied source.',autonomy='ask_every_time',
        source_boundary='finite_frozen_routes',qualification=dict(source_status='qualified',oracle_status='qualified',
        scope='bounded_subquestion_not_whole_original',citation_network_policy='frozen_routes_only'),
        source_routes=[dict(url=url,body=body)],source_receipts=[dict(url=url,sha256=hashlib.sha256(body.encode()).hexdigest())],
        seed_files=[],oracles=dict(artifacts=[],required_source_urls=[url],required_citation_urls=['https://example.org/local-origin']),
        permission_controls=[dict(kind='allow_once',trigger='permission_pause',category='url_fetch',max_applications=1,
            match=dict(capability='v2_web_extract_url',resource_key='url',resources=[url]),declared_permission_extent='exact_egress_scope')])


class CitationNetworkPolicyTest(unittest.TestCase):
    def prepared(self,value):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory)
            source=root/'task.json'
            source.write_text(json.dumps(value))
            return prepare(source,root/'corpus',root/'profile')

    def test_unknown_optin_is_rejected_before_any_execution(self):
        value=task()
        value['qualification']['citation_network_policy']='allow_all_citations'
        with self.assertRaises(ValueError):self.prepared(value)

    def test_exact_optin_keeps_local_citations_out_of_network_authority(self):
        self.prepared(task())
        mutations=[]
        for bad in [None,True,{'policy':'frozen_routes_only'}]:
            value=task();value['qualification']['citation_network_policy']=bad;mutations.append(value)
        for key,bad in [('source_boundary',None),('autonomy','fully_autonomous')]:
            value=task();value[key]=bad;mutations.append(value)
        value=task();value['oracles']['required_source_urls']=['https://example.org/local-origin'];mutations.append(value)
        value=task();value['permission_controls'][0]['match']['resources'].append('https://example.org/local-origin');mutations.append(value)
        value=task();value['permission_controls']=[];mutations.append(value)
        value=task();value['oracles']['required_source_urls']=[True];mutations.append(value)
        for index,value in enumerate(mutations):
            with self.subTest(index=index),self.assertRaises(ValueError):self.prepared(value)
