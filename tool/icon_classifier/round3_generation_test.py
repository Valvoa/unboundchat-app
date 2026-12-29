# SPDX-License-Identifier: MIT
"""Offline tests of the actual paid-request fence and immutable hash split."""
import copy
import io
import urllib.error
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import round3_generate as gen
from round3_audit import native_fraction


class Round3GenerationTest(unittest.TestCase):
    def setUp(self):
        root = Path('build/icon-classifier-python-tests')
        root.mkdir(parents=True, exist_ok=True)
        self.scratch = tempfile.TemporaryDirectory(dir=root)
        self.addCleanup(self.scratch.cleanup)
        self.addCleanup(gen.STOP.clear)
        gen.STOP.clear()
        self.ledger = {'capUsd': 5.0, 'requests': []}
        self.path = Path(self.scratch.name) / 'cost.json'
        self.patches = [patch.object(gen, 'ledger', self.ledger), patch.object(gen, 'LEDGER', self.path)]
        for p in self.patches:
            p.start()
            self.addCleanup(p.stop)

    def test_generation_redirects_are_refused_before_another_destination(self):
        with self.assertRaises(RuntimeError):
            gen.NoDatasetRedirect().redirect_request(None, None, 302, None, None, 'https://example.test/')

    def test_catalog_parser_includes_multiline_constructors(self):
        self.assertEqual(len(gen.CATALOG), 394)
        self.assertEqual(gen.CATALOG['globe-hemisphere-east'], 'Science & learning')
        self.assertEqual(len(gen.LANGUAGES), 31)

    def test_language_filter_keeps_mixed_native_titles_and_refuses_wrong_script(self):
        self.assertTrue(gen.native_title_ok({'locale':'el', 'title':'Μικρόφωνο vs handsfree'}))
        self.assertFalse(gen.native_title_ok({'locale':'el', 'title':'User role assignment'}))
        self.assertFalse(gen.native_title_ok({'locale':'pl', 'title':'How to make coffee'}))
        self.assertTrue(gen.native_title_ok({'locale':'ja', 'title':'Python入門'}))

    def test_crash_receipt_and_budget_ceiling(self):
        request = gen.reserve('synthetic', 10000, (0.4, 1.6))
        saved = json.loads(self.path.read_text())
        gen.validate_ledger(saved)
        self.assertIsNone(saved['requests'][0]['actual'])
        self.assertGreater(gen.committed(), 0.016)
        with self.assertRaises(RuntimeError):
            gen.reserve('', 4000000, (0.4, 1.6))
        gen.settle(request, {'cost': 0.001})
        self.assertEqual(gen.committed(), 0.001)
        with self.assertRaises(RuntimeError):
            gen.settle(request, {'cost': 0})

    def test_missing_nan_and_overpriced_receipts_refuse_more_spend(self):
        request = gen.reserve('synthetic', 100, (0.4, 1.6))
        with self.assertRaises(RuntimeError):
            gen.settle(request, {})
        self.assertIsNone(self.ledger['requests'][0]['actual'])
        for value in [float('nan'), float('inf'), -1, 8]:
            bad = copy.deepcopy(self.ledger)
            bad['requests'][0]['actual'] = value
            with self.assertRaises(RuntimeError):
                gen.validate_ledger(bad)
        with self.assertRaises(RuntimeError):
            gen.settle(request, {'cost': 0.1})
        with self.assertRaises(RuntimeError):
            gen.validate_ledger(json.loads(self.path.read_text()))

    def test_reservation_bound_counts_utf8_and_persists_first(self):
        gen.reserve('日本語', 1000, (0.4, 1.6))
        saved = json.loads(self.path.read_text())
        self.assertAlmostEqual(saved['requests'][0]['reserved'], ((9 + 1024) * 0.4 + 1600) / 1e6)

    def test_topic_clues_are_old_training_only(self):
        for key, clues in gen.TOPIC_CLUES.items():
            if key == 'chats':
                continue
            train = [r['title'] for r in gen.BASE if r['key']==key and r['locale']=='en' and r['split']=='train']
            self.assertTrue(set(clues).issubset(train))
        self.assertIn('Climate zones explained', gen.TOPIC_CLUES['globe-hemisphere-east'])

    def test_provider_credit_block_stops_after_one_call_without_content(self):
        (Path(self.scratch.name) / 'round3_chunks').mkdir()
        blocked = urllib.error.HTTPError('https://openrouter.ai/api/v1/chat/completions', 402, 'blocked', {}, io.BytesIO(b'{"error":{"message":"insufficient credits"}}'))
        with patch.object(gen, 'ROOT', Path(self.scratch.name)), patch.object(gen, 'runtime_key', return_value='test-secret-canary'), patch.object(gen.urllib.request, 'urlopen', side_effect=blocked) as call:
            with self.assertRaises(RuntimeError):
                gen.generate(('el', ['guitar'], 77))
        self.assertEqual(call.call_count, 1)
        self.assertTrue(gen.STOP.is_set())
        self.assertEqual(len(self.ledger['requests']), 1)
        self.assertIsNone(self.ledger['requests'][0]['actual'])

    def test_partial_json_salvages_only_complete_requested_arrays(self):
        self.assertEqual(gen.decode_titles('{"coffee":["café"],"tea-bag":["thé"', ['coffee', 'tea-bag']), {'coffee':['café']})
        self.assertEqual(gen.decode_titles('{"coffee":["café"],"other":["x"]}', ['coffee']), {'coffee':['café']})
        self.assertEqual(gen.decode_titles('{"coffee":"wrong type"}', ['coffee']), {})

    def test_row_hash_does_not_depend_on_dataset_order_or_size(self):
        row = {'locale': 'fr', 'key': 'coffee', 'title': 'CAFÉ!'}
        other = {'locale': 'fr', 'key': 'coffee', 'title': 'cafe\u0301'}
        self.assertEqual(gen.row_hash(row), gen.row_hash(other))
        before = gen.row_hash(row)
        row.update(key='chats', split='train', cohort='new')
        self.assertEqual(gen.row_hash(row), before)
        self.assertNotEqual(gen.row_hash(row), gen.row_hash(dict(row, locale='en')))

    def test_script_checks_handle_native_and_mixed_text(self):
        for locale, text in [('ja', '旅行の計画'), ('zh', '晚饭'), ('zh_TW', '學習'), ('ko', '여행'), ('el', 'Γειά'), ('th', 'สวัสดี'), ('pl', 'żółć'), ('hu', 'tűz')]:
            self.assertEqual(native_fraction(text, locale), 1)
        self.assertEqual(native_fraction('hello', 'ja'), 0)
        self.assertGreater(native_fraction('日本旅行 AI', 'ja'), 0.5)


if __name__ == '__main__':
    unittest.main()
