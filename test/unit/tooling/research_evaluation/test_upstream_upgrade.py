# SPDX-License-Identifier: MIT
import importlib.util
from pathlib import Path
import unittest
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[4]
spec = importlib.util.spec_from_file_location('upgrade', ROOT / 'tool/research_evaluation/upstream_upgrade.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class UpgradeTest(unittest.TestCase):
    def test_snapshot_includes_runtime_manifests_and_skills_without_prefix_aliases(self):
        with tempfile.TemporaryDirectory() as directory:
            checkout = Path(directory)
            subprocess.run(['git', 'init', '-q', directory], check=True)
            paths = ['pyproject.toml', 'uv.lock', 'package.json', 'package-lock.json',
                     'skills/research/SKILL.md', 'hermes_cli/auth.py',
                     'tools/search.py', 'run_agent.py', 'run_agent.py.backup']
            for path in paths:
                target = checkout / path
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text('controlled upstream evidence\n')
            subprocess.run(['git', '-C', directory, 'add', '.'], check=True)
            subprocess.run(['git', '-C', directory, '-c', 'user.name=Fixture',
                            '-c', 'user.email=fixture@example.test', 'commit',
                            '-qm', 'controlled upstream'], check=True)
            revision = module.git(checkout, 'rev-parse', 'HEAD').decode().strip()
            result = module.snapshot(checkout, revision)
            self.assertEqual(set(result['files']), set(paths[:-1]))
            self.assertTrue(all(row['materialization'] == 'local'
                                for row in result['files'].values()))

    def test_added_removed_changed_and_reviewed_are_distinct(self):
        before = dict(revision='a'*40, files={'tools/a': {'git_blob': '1'}, 'tools/b': {'git_blob': '2'}})
        after = dict(revision='b'*40, files={'tools/a': {'git_blob': '3'}, 'tools/c': {'git_blob': '4'}})
        result = module.compare(before, after, {'tools/a': dict(decision='adapt', reason='Different language runtime')})
        self.assertEqual([row['change'] for row in result['changes']], ['modified', 'removed', 'added'])
        self.assertEqual(result['unreviewed_count'], 2)
        self.assertEqual(result['adoption'], 'manual_review_required')

    def test_review_requires_rationale_and_full_pin(self):
        with self.assertRaises(ValueError):
            module.snapshot('.', 'main')
        with self.assertRaises(ValueError):
            module.compare(dict(revision='a', files={}), dict(revision='b', files={'tools/a': {}}),
                           {'tools/a': dict(decision='accept')})

    def test_unmaterialized_change_cannot_be_accepted_or_adapted(self):
        before = dict(revision='a'*40, files={})
        after = dict(revision='b'*40, files={'tools/a': {
            'git_blob': '1', 'materialization': 'missing_local_blob'}})
        for decision in ['accept', 'adapt']:
            with self.assertRaises(ValueError):
                module.compare(before, after, {'tools/a': dict(
                    decision=decision, reason='Evidence is not hydrated')})
        result = module.compare(before, after, {'tools/a': dict(
            decision='defer', reason='Missing immutable source needs explicit hydration')})
        self.assertEqual(result['unmaterialized_change_count'], 1)
        self.assertFalse(result['changed_sources_fully_materialized'])


if __name__ == '__main__':
    unittest.main()
