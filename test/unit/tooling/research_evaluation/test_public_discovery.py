# SPDX-License-Identifier: MIT
import sys
from pathlib import Path
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from probe_original_keyless import relevance, validate_window_separation


class PublicDiscoveryTest(unittest.TestCase):
    def test_repeat_requires_same_corpus_and_gap_after_finish(self):
        previous = dict(corpus_sha256='frozen', started_unix_seconds=100, elapsed_seconds=80)
        with self.assertRaisesRegex(ValueError, '600 seconds'):
            validate_window_separation(previous, 'frozen', 779)
        validate_window_separation(previous, 'frozen', 780)
        with self.assertRaisesRegex(ValueError, 'identical frozen corpus'):
            validate_window_separation(previous, 'changed', 1000)

    def test_primary_host_and_semantics_are_independent(self):
        question = dict(primary_hosts=['arxiv.org'], primary_url='https://arxiv.org/abs/1706.03762',
                        semantic_path_all=['1706.03762'], semantic_text_groups=[['attention'], ['all you need']])
        wrong = relevance([dict(url='https://arxiv.org/abs/9999', title='Unrelated')], question)
        self.assertTrue(wrong['primary_host_in_top5'])
        self.assertFalse(wrong['semantic_in_top5'])
        other = relevance([dict(url='https://example.org/1706.03762', title='Attention Is All You Need')], question)
        self.assertFalse(other['primary_host_in_top5'])
        self.assertTrue(other['semantic_in_top5'])
        correct = relevance([dict(url=question['primary_url'], title='Attention Is All You Need')], question)
        self.assertTrue(all(correct.values()))

    def test_host_spoofing_and_sixth_position_do_not_receive_primary_credit(self):
        question = dict(primary_hosts=['arxiv.org'], primary_url='https://arxiv.org/abs/1706.03762')
        rows = [dict(url='https://arxiv.org.example.com/abs/1706.03762')] * 5
        rows.append(dict(url=question['primary_url']))
        self.assertFalse(relevance(rows, question)['primary_host_in_top5'])


if __name__ == '__main__':
    unittest.main()
