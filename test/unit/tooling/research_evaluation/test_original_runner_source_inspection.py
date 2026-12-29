# SPDX-License-Identifier: MIT
import copy
import sys
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from run_hermes_task import provider_source_requirement_met


class OriginalRunnerSourceInspectionTest(unittest.TestCase):
    def setUp(self):
        self.task = {'qualification': {'source_inspection_contract': 'source_inspection_evidence_v1',
            'local_source_contract': 'stable_native_source_union_v1'},
            'oracles': {'required_source_urls': ['https://example.org/one', 'https://example.org/two']}}
        self.receipt = {'source_inspection_qualification': {'contract': 'source_inspection_evidence_v1',
            'passed': True, 'source_inspection_qualified': True,
            'mandatory_declared_faults_qualified': True}}

    def test_explicit_inspection_retains_false_actual_acquisition_diagnostic(self):
        self.assertTrue(provider_source_requirement_met(self.task, self.receipt, {'https://example.org/one'}))
        self.assertFalse(self.receipt['source_acquisition_observations']['all_required_baseline_provider_bytes_verified'])
        self.assertEqual(self.receipt['source_acquisition_observations']['verified_baseline_provider_urls'], ['https://example.org/one'])

    def test_legacy_requires_every_actual_baseline_even_with_asserted_inspection(self):
        self.task['qualification'] = {}
        self.assertFalse(provider_source_requirement_met(self.task, self.receipt, {'https://example.org/one'}))
        self.assertTrue(provider_source_requirement_met(self.task, self.receipt, set(self.task['oracles']['required_source_urls'])))
        self.assertNotIn('source_acquisition_observations', self.receipt)

    def test_missing_failed_foreign_or_faultless_qualification_remains_fatal(self):
        cases = [None, {}, {'passed': True}, {**self.receipt['source_inspection_qualification'], 'contract': 'foreign'}]
        for field in ['passed', 'source_inspection_qualified', 'mandatory_declared_faults_qualified']:
            for value in [False, None, 1, 'true']:
                cases.append({**self.receipt['source_inspection_qualification'], field: value})
        for value in cases:
            with self.subTest(value=value):
                receipt = {'source_inspection_qualification': value}
                self.assertFalse(provider_source_requirement_met(self.task, receipt, set(self.task['oracles']['required_source_urls'])))

    def test_unknown_or_mismatched_contract_refused(self):
        for contract in [None, 'unknown']:
            task = copy.deepcopy(self.task); task['qualification']['source_inspection_contract'] = contract
            with self.assertRaises(ValueError): provider_source_requirement_met(task, self.receipt, set())
        self.task['qualification']['local_source_contract'] = 'direct'
        with self.assertRaises(ValueError): provider_source_requirement_met(self.task, self.receipt, set())


if __name__ == '__main__': unittest.main()
