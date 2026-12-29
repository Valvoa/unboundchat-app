# SPDX-License-Identifier: MIT
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from verify_completion import verify

VERIFIER = Path(__file__).resolve().with_name('verify_completion.py')


class CompletionIdentity(unittest.TestCase):
    def test_wrong_or_missing_revision_cannot_certify_even_the_correct_plan_hash(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parents[2] / 'build') as directory:
            root = Path(directory)
            plan = root / 'plan.json'
            plan.write_text(json.dumps({'headSha': 'a' * 40, 'units': [{'id': 'one'}]}))
            receipts = root / 'receipts'
            receipts.mkdir()
            receipt = {'unit': 'one', 'complete': True,
                       'planSha256': hashlib.sha256(plan.read_bytes()).hexdigest()}
            for head in [None, 'b' * 40, 'a' * 40]:
                evidence = dict(receipt)
                if head is not None:
                    evidence['headSha'] = head
                (receipts / 'one.json').write_text(json.dumps(evidence))
                if head == 'a' * 40:
                    verify(plan, receipts)
                else:
                    with self.assertRaises(ValueError):
                        verify(plan, receipts)


class FlakyVerdict(unittest.TestCase):
    """One batch: master gained a test after the branch left, the batch edits one test and adds another."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parents[2] / 'build')
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.repo = self.root / 'repo'
        self.repo.mkdir()
        self.git('init', '-q', '-b', 'master')
        self.commit('old_test.dart', 'edited_test.dart')
        self.git('switch', '-q', '-c', 'batch')
        self.commit('edited_test.dart', 'new_test.dart', 'odd\rname_test.dart')
        self.git('switch', '-q', 'master')
        self.commit('other_test.dart')
        self.git('merge', '-q', '--no-ff', '-m', 'merge', 'batch')

    def git(self, *arguments):
        subprocess.run(['git', '-C', self.repo, '-c', 'user.name=t', '-c', 'user.email=t@example.invalid',
                        '-c', 'commit.gpgsign=false', *arguments], check=True, capture_output=True)

    def commit(self, *files):
        for name in files:
            with open(self.repo / name, 'a', encoding='utf-8') as file:
                file.write('line\n')
        self.git('add', '.')
        self.git('commit', '-q', '-m', 'step')

    def gate(self, flaky, *options):
        """(exit code, output, step summary) of the last gate step for a static and a Flutter unit."""
        planned = [{'file': name, 'slice': None} for name in (
            'old_test.dart', 'edited_test.dart', 'new_test.dart', 'other_test.dart', 'odd\rname_test.dart')]
        plan = self.root / 'plan.json'
        plan.write_text(json.dumps({'headSha': 'a' * 40, 'units': [
            {'id': 'one'}, {'id': 'two', 'kind': 'flutter', 'files': planned}]}))
        receipts = self.root / 'receipts'
        receipts.mkdir(exist_ok=True)
        for unit, extra in (('one', {}), ('two', {} if flaky is None else {'flakyFiles': flaky})):
            (receipts / f'{unit}.json').write_text(json.dumps({
                'unit': unit, 'complete': True, 'headSha': 'a' * 40,
                'planSha256': hashlib.sha256(plan.read_bytes()).hexdigest(), **extra}))
        summary = self.root / 'summary.md'
        summary.write_text('')
        done = subprocess.run([sys.executable, VERIFIER, plan, receipts, *options], cwd=self.repo, text=True,
                              capture_output=True, env={**os.environ, 'GITHUB_STEP_SUMMARY': str(summary)})
        return done.returncode, done.stdout + done.stderr, summary.read_text()

    def test_a_flaky_test_the_batch_touched_is_red(self):
        for name in ('edited_test.dart', 'new_test.dart'):
            code, output, summary = self.gate(['old_test.dart', name], '--batch')
            self.assertEqual(code, 1, name)
            self.assertIn(f'::error file={name}::', output)
            self.assertIn(f'{name} (changed in this batch: RED)', summary)
            self.assertNotIn('old_test.dart (changed', summary)

    def test_an_odd_file_name_is_still_the_same_file(self):
        self.assertEqual(self.gate(['odd\rname_test.dart'], '--batch')[0], 1)

    def test_a_foreign_flake_stays_green_and_is_listed(self):
        code, output, summary = self.gate(['old_test.dart', 'other_test.dart'], '--batch')
        self.assertEqual(code, 0, output)
        self.assertIn('alone): 2', summary)

    def test_outside_a_batch_nothing_turns_red(self):
        self.assertEqual(self.gate(['new_test.dart'])[0], 0)

    def test_no_flake_needs_no_git_and_leaves_no_summary(self):
        self.git('switch', '-q', '--detach', 'HEAD^1')
        self.assertEqual(self.gate([], '--batch')[::2], (0, ''))

    def test_an_unknown_answer_is_red(self):
        for broken in (None, 'new_test.dart', [1], [''], ['not_in_the_plan_test.dart'], [['x']]):
            for options in ((), ('--batch',)):
                self.assertNotEqual(self.gate(broken, *options)[0], 0, broken)
        self.git('switch', '-q', '--detach', 'HEAD^1')             # not a merge commit
        self.assertNotEqual(self.gate(['old_test.dart'], '--batch')[0], 0)


if __name__ == '__main__':
    unittest.main()
