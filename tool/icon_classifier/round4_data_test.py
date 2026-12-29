# SPDX-License-Identifier: MIT
"""Local tests for hostile inputs, Unicode leakage and frozen Luna splits."""
import collections
import unittest

import round4_data as data


class Round4DataTest(unittest.TestCase):
    def test_untrusted_rows_are_rejected_without_coercion(self):
        good = {'locale': 'en', 'key': 'chats', 'title': 'Hello', 'source': 'luna'}
        self.assertIsNone(data.invalid_reason(good, {'chats'}, {'en'}))
        for row in [None, [], 'instructions', good | {'key': []}, good | {'locale': []},
                    good | {'title': None}, good | {'title': ''}, good | {'title': ' '},
                    good | {'title': 'a' * 81}, good | {'title': 'hi\nthere'},
                    good | {'title': 'hi\u200bthere'}, good | {'title': '\ud800'},
                    good | {'key': 'missing'}, good | {'locale': 'xx'},
                    good | {'source': 'other'}]:
            self.assertIsNotNone(data.invalid_reason(row, {'chats'}, {'en'}))

    def test_leakage_normalization_covers_compatibility_case_and_space(self):
        self.assertEqual(data.normalize('  ＣＡＦÉ\u00a0  time  '), data.normalize('cafe\u0301 TIME'))
        self.assertNotEqual(data.normalize('hello!'), data.normalize('hello'))

    def test_script_filter_handles_native_and_mixed_product_names(self):
        for locale, title in [('ja', '日本語の学習'), ('zh', '学习'), ('zh_TW', '學習'),
                              ('ko', '한국어'), ('el', 'Ελληνικά'), ('th', 'ภาษาไทย'),
                              ('pl', 'żółć'), ('hu', 'tűz')]:
            self.assertEqual(data.native_fraction(title, locale), 1)
        self.assertEqual(data.native_fraction('hello', 'ja'), 0)
        self.assertEqual(data.native_fraction('hello', 'pl'), 1)  # Script cannot identify a language.
        self.assertGreaterEqual(data.native_fraction('Python日本語入門学習', 'ja'), 0.5)
        self.assertEqual(data.native_fraction('123', 'th'), 0)

    def test_hash_split_is_stable_stratified_and_close_to_eight_percent(self):
        rows = [{'locale': 'en', 'key': str(k), 'title': f'title {k} {i}'}
                for k in range(200) for i in range(20)]
        hashes = data.choose_test(rows)
        self.assertEqual(hashes, data.choose_test(list(reversed(rows))))
        self.assertTrue(0.07 < len(hashes) / len(rows) < 0.09)
        selected = set(hashes)
        counts = collections.Counter(r['key'] for r in rows if data.row_hash(r) in selected)
        self.assertEqual(len(counts), 200)
        self.assertTrue(all(n >= 1 for n in counts.values()))
        row = rows[0]
        self.assertEqual(data.row_hash(row), data.row_hash(row | {'split': 'test', 'source': 'luna'}))
        self.assertNotEqual(data.row_hash(row), data.row_hash(row | {'locale': 'fr'}))
        self.assertNotEqual(data.row_hash(row), data.row_hash(row | {'key': 'other'}))


if __name__ == '__main__':
    unittest.main()
