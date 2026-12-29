# SPDX-License-Identifier: MIT
"""Classifier identity contamination contracts; frozen row hashes stay stable."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/icon_classifier'))
import round4_data as data


class IdentityTests(unittest.TestCase):
    def test_punctuation_equivalent_inputs_are_reported_without_moving_rows(self):
        rows = [
            dict(title='Welcher Käfer ist das?', split='train', cohort='old'),
            dict(title='Welcher Käfer ist das', split='test', cohort='luna'),
            dict(title='Welcher Käfer ist das!', split='calibration', cohort='new'),
            dict(title='unrelated', split='test', cohort='luna'),
        ]
        before = [dict(r) for r in rows]
        self.assertEqual(data.classifier_identity(rows[0]['title']),
                         data.classifier_identity(rows[1]['title']))
        self.assertEqual(data.contamination_report(rows), {
            'holdoutRows': 2, 'inputGroups': 1,
            'byCohortAndSplit': {'luna:test': 1, 'new:calibration': 1}})
        self.assertEqual(rows, before)
        self.assertNotEqual(data.normalize('hello!'), data.normalize('hello'))

    def test_classifier_normalization_is_nfc_not_compatibility_folding(self):
        self.assertEqual(data.classifier_identity('CAFE\u0301!'), 'café')
        self.assertNotEqual(data.classifier_identity('①'), data.classifier_identity('1'))
        self.assertEqual(data.classifier_identity('a' * 256 + 'z'), 'a' * 256)
        self.assertEqual(data.classifier_identity('a_b—c'), 'a b c')
        self.assertEqual(data.classifier_identity('İSTANBUL ΟΣ'), 'istanbul οσ')


if __name__ == '__main__':
    unittest.main()
