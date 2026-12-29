# SPDX-License-Identifier: MIT
import sys
import tempfile
import unittest
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4]
sys.path.insert(0,str(ROOT/'tool/research_evaluation'))
from permission_recovery import validate
from permission_qualification import qualify


def task():
    return dict(autonomy='ask_every_time',qualification=dict(permission_recovery_protocol='second_user_turn_v1'),
                fault_schedule=[dict(boundary='control',kind='deny',trigger='permission_pause',category='workspace_artifact_write')])


class PermissionRecoveryAdmissionTest(unittest.TestCase):
    def test_exact_optin_and_legacy_default(self):
        self.assertTrue(validate(task()))
        self.assertFalse(validate({}))
        for value in [None,True,'unknown']:
            rejected=task();rejected['qualification']['permission_recovery_protocol']=value
            with self.assertRaises(ValueError):validate(rejected)
        for delta in [dict(autonomy='semi_autonomous'),dict(model_profile=dict(supports_vision=True)),dict(fault_schedule=[]),dict(fault_schedule=[dict(boundary='control',kind='allow_once',trigger='permission_pause',category='workspace_artifact_write')])]:
            with self.assertRaises(ValueError):validate(dict(task(),**delta))

    def test_missing_actual_second_turn_proof_cannot_relax_persistent_denial(self):
        with tempfile.TemporaryDirectory() as workspace:
            calls=[dict(permission_fault_receipts=[dict(kind='deny'),dict(kind='allow_once')])]
            self.assertEqual(qualify(calls,workspace)['status'],'not_qualified')
            for proof in [{},dict(protocol='explicit_second_user_turn_shared_budget_v1',first_run_id='same',second_run_id='same')]:
                self.assertEqual(qualify(calls,workspace,two_user_turn=proof)['status'],'failed')

if __name__=='__main__':unittest.main()
