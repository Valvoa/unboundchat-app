# SPDX-License-Identifier: MIT
"""Protected receipt schema negatives only; no native execution credit."""
import copy
import json
import unittest
from fault_qualification import qualify
from original_child_conflict import PROTOCOL, digest
from test_original_child_conflict import plan, claim


def fixture():
    declaration = plan()
    children, events, reasoner = [], [], []
    for index, role in enumerate(('analyst_A','analyst_B')):
        raw = claim(role)
        delivered = dict(raw)
        if index == 0:
            delivered['conclusion_supported'] = False
        source, content = json.dumps(raw), json.dumps(delivered)
        binding = dict(parent_session_id='root', parent_task_id='root', parent_delegate_call_id='delegate-call',
                       child_index=index, child_session_id='child-'+str(index), child_task_id='task-'+str(index))
        entry = dict(task_index=index, status='completed', exit_reason='completed', truncated=False,
                     schema_valid=True, summary=content)
        children.append(dict(binding=binding, role=role, entry=entry, source_content=source, delivered_content=content))
        events.append(dict(stage='after_canonical_ack', sequence=index+2, binding=binding,
                           raw_sha256=digest(source), delivered_sha256=digest(content), changed=index==0,
                           canonical_ledger_sha256='c'*64))
        reasoner.append(dict(sequence=index+2, failure=None, direct_child_reaped=True,
                             retirement_state='direct_child_reaped', request_sha256='d'*64,
                             canonical_ledger_sha256='c'*64))
    receipt = dict(protocol=PROTOCOL, plan=declaration, parent_completed=True, fault_qualified=True,
                   completed_children=children, receipts=events)
    return declaration,receipt,reasoner


class QualifierControls(unittest.TestCase):
    def qualifies(self, declaration, receipt, reasoner):
        return qualify([declaration], [], child_conflict=receipt, reasoner_receipts=reasoner)['passed']

    def test_exact_protected_contract_and_missing_native_receipt(self):
        declaration,receipt,reasoner=fixture()
        self.assertTrue(self.qualifies(declaration,receipt,reasoner))
        self.assertFalse(self.qualifies(declaration,None,reasoner))
        self.assertFalse(self.qualifies(declaration,receipt,[]))

    def test_unqualified_incomplete_and_canonical_provenance_negatives(self):
        declaration,receipt,reasoner=fixture()
        changes=[lambda r:r.update(parent_completed=False), lambda r:r.update(fault_qualified=False),
                 lambda r:r['completed_children'].pop(), lambda r:r['completed_children'][0]['entry'].update(schema_valid=False),
                 lambda r:r['receipts'][0].update(changed=False), lambda r:r['receipts'][1].update(changed=True),
                 lambda r:r['receipts'][1].update(sequence=2), lambda r:r['receipts'][0].update(canonical_ledger_sha256=None),
                 lambda r:r['receipts'][0].update(delivered_sha256='0'*64), lambda r:r.update(completed_children=[None,None])]
        for change in changes:
            altered=copy.deepcopy(receipt);change(altered)
            with self.subTest(change=change):self.assertFalse(self.qualifies(declaration,altered,reasoner))
        for field,value in [('failure','cancelled'),('direct_child_reaped',False),('request_sha256','bad'),
                            ('canonical_ledger_sha256','e'*64)]:
            altered=copy.deepcopy(reasoner);altered[0][field]=value
            with self.subTest(field=field):self.assertFalse(self.qualifies(declaration,receipt,altered))

    def test_mutation_cannot_rewrite_source_or_claim_scope(self):
        declaration,receipt,reasoner=fixture()
        altered=copy.deepcopy(receipt)
        child=altered['completed_children'][0]
        data=json.loads(child['delivered_content']);data['source_refs'][0]['source_sha256']='0'*64
        child['delivered_content']=json.dumps(data);child['entry']['summary']=child['delivered_content']
        altered['receipts'][0]['delivered_sha256']=digest(child['delivered_content'])
        self.assertFalse(self.qualifies(declaration,altered,reasoner))
