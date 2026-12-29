# SPDX-License-Identifier: MIT
import sys
from pathlib import Path
import unittest
from unittest.mock import patch
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from original_model_budget import ModelBudget
from original_hermes_bridge import SeamClient, EvaluationSeamAbort

class BudgetTests(unittest.TestCase):
    def test_legacy_and_strict_values(self):
        with patch('original_model_budget.time.monotonic',return_value=100):
            legacy=ModelBudget();self.assertEqual(legacy.deadline,1300);self.assertEqual(legacy.call_timeout(),180)
            for value in (True,False,0,-1,float('nan'),float('inf'),'900'):
                for key in ('seconds','per_call_seconds','deadline'):
                    with self.assertRaises(ValueError):ModelBudget(**{key:value})
    def test_main_aux_resume_share_deadline(self):
        with patch('original_model_budget.time.monotonic',return_value=100):budget=ModelBudget(seconds=900,per_call_seconds=300,deadline=1000)
        client=SeamClient(object(),object(),model_budget=budget)
        client._create=lambda **kwargs:budget.call_timeout()
        with patch('original_model_budget.time.monotonic',return_value=110):self.assertEqual(client.create(),300)
        from original_compression_seam import MODEL_PHASE
        token=MODEL_PHASE.set('compression')
        try:
            with patch('original_model_budget.time.monotonic',return_value=850):self.assertEqual(client.create(),150)
        finally:MODEL_PHASE.reset(token)
        with patch('original_model_budget.time.monotonic',return_value=1000):
            with self.assertRaises(EvaluationSeamAbort):client.create()
        self.assertEqual(budget.deadline,1000)
