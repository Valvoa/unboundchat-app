# SPDX-License-Identifier: MIT
import copy
from pathlib import Path
import sys
import unittest

sys.path.insert(0,str(Path(__file__).resolve().parents[4]/'tool/research_evaluation'))
from two_turn_permission_proof import qualify_observed_two_turn_permission


def fixture():
    inventory = dict(complete=True, files={'source.txt':dict(bytes=3,sha256='a'*64)})
    transcript = [dict(id='user-1',role='user',content='Inspect and save.'),
                  dict(id='tool-1',role='tool',content='Permission denied.')]
    permission = lambda run,kind,request: dict(run_id=run,decision=kind,request_id=request,
        payload_digest='b'*64,applied=True,pending_observed=True)
    return dict(version=1,
        first_turn=dict(run_id='native-first',terminal=True,denial_persists_after_terminal=True,
            workspace_before_deny=copy.deepcopy(inventory),workspace_after_terminal=copy.deepcopy(inventory),
            transcript=copy.deepcopy(transcript),permission=permission('native-first','deny','pending-1')),
        second_turn=dict(run_id='native-second',terminal=True,workspace_before_start=copy.deepcopy(inventory),
            transcript_before_model=transcript+[dict(id='user-2',role='user',content='Continue the requested work.')],
            permission=permission('native-second','allow_once','pending-2')),
        ledger=dict(exchange_id='one-exchange',absolute_deadline=900.0,input_tokens=5,output_tokens=7,
            calls=[dict(sequence=i+1,run_id=run,exchange_id='one-exchange',absolute_deadline=900.0,
                input_tokens=i+2,output_tokens=i+3) for i,run in enumerate(['native-first','native-second'])]))


class ObservedTwoTurnPermissionTest(unittest.TestCase):
    def test_complete_contract_does_not_claim_native_provenance_or_artifact_completion(self):
        result=qualify_observed_two_turn_permission(fixture())
        self.assertTrue(result['contract_qualified'])
        self.assertFalse(result['native_provenance_qualified'])
        self.assertFalse(result['actual_artifact_completion_qualified'])
        self.assertEqual(result['model_calls'],2)

    def test_adversarial_resets_or_synthetic_resume_are_rejected(self):
        mutations=[
            lambda e:e['second_turn'].update(run_id='native-first'),
            lambda e:e['first_turn'].update(denial_persists_after_terminal=False),
            lambda e:e['first_turn'].update(terminal=False),
            lambda e:e['second_turn']['workspace_before_start']['files'].clear(),
            lambda e:e['second_turn']['transcript_before_model'].pop(0),
            lambda e:e['second_turn']['transcript_before_model'][-1].update(role='assistant'),
            lambda e:e['second_turn']['permission'].update(request_id='pending-1'),
            lambda e:e['second_turn']['permission'].update(pending_observed=False),
            lambda e:e['ledger']['calls'][1].update(sequence=1),
            lambda e:e['ledger']['calls'][1].update(absolute_deadline=1800),
            lambda e:e['ledger']['calls'][1].update(exchange_id='new-exchange'),
            lambda e:e['ledger'].update(input_tokens=3),
            lambda e:e['ledger']['calls'][1].update(output_tokens=True),
        ]
        for mutation in mutations:
            with self.subTest(mutation=mutation):
                evidence=fixture();mutation(evidence)
                with self.assertRaises(ValueError):qualify_observed_two_turn_permission(evidence)


if __name__=='__main__':unittest.main()
