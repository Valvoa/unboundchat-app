# SPDX-License-Identifier: MIT
"""Portable real prepare-to-launch composition; no native execution credit."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
import launch_hermes
import run_hermes_task
from owned_original_model_exchange import TRANSPORT


class NativeBoundaryReached(Exception):
    pass


class PreparedDelegationProfileTest(unittest.TestCase):
    def setUp(self):
        self.owner = tempfile.TemporaryDirectory()
        self.addCleanup(self.owner.cleanup)
        self.root = Path(self.owner.name).resolve()
        self.task = self.root / 'task.json'
        self.exchange = self.root / 'exchange'
        self.profile = self.exchange / 'hermes-profile'
        self.artifact = '/chat/question/report.md'
        self.seed = '/chat/question/source.txt'
        self.body = 'Complete declared source.\n'
        self.task.write_text(json.dumps(dict(
            id='prepared-delegation-control', question='Inspect the supplied source.',
            source_routes=[], seed_files=[dict(path=self.seed, content=self.body)],
            fault_schedule=[], budgets=dict(model_calls=24, seconds=900),
            qualification=dict(source_status='qualified', oracle_status='qualified',
                scope='bounded_composition_not_native_question',
                reasoner_transport=TRANSPORT, reasoner_phases=['main', 'compression']),
            oracles=dict(artifacts=[dict(path=self.artifact)]))))
        self.upstream = self.root / 'upstream'
        self.upstream.mkdir()
        subprocess.run(['git', 'init', '-q', str(self.upstream)], check=True)
        (self.upstream / 'fixture.txt').write_text('Portable source identity fixture.\n')
        subprocess.run(['git', '-C', str(self.upstream), 'add', 'fixture.txt'], check=True)
        subprocess.run(['git', '-C', str(self.upstream), '-c', 'user.name=Fixture',
                        '-c', 'user.email=fixture@example.invalid', 'commit', '-qm',
                        'fixture'], check=True)
        self.revision = subprocess.check_output(
            ['git', '-C', str(self.upstream), 'rev-parse', 'HEAD'], text=True).strip()

    def launch(self, mutation=None, *, verify_seed=True):
        original_run = subprocess.run

        def process_boundary(argv, *args, **kwargs):
            if len(argv) > 1 and Path(argv[1]).name == 'launch_hermes.py':
                if mutation is not None:
                    mutation()
                with patch.object(sys, 'argv', argv[1:]):
                    return launch_hermes.main()
            return original_run(argv, *args, **kwargs)

        def native_boundary(*args, **kwargs):
            mapping = json.loads((self.exchange / 'hermes-corpus/task-mapping.json').read_text())
            self.assertEqual(mapping['artifact_paths'][self.artifact],
                str(self.profile / 'workspace/question/report.md'))
            if verify_seed:
                self.assertEqual(mapping['seed_paths'][self.seed],
                    str(self.profile / 'workspace/question/source.txt'))
                self.assertEqual(Path(mapping['seed_paths'][self.seed]).read_text(), self.body)
            else:
                self.assertEqual(mapping['seed_paths'], {})
            config = json.loads((self.profile / 'config.yaml').read_text())
            self.assertEqual(config['delegation'],
                dict(max_spawn_depth=1, orchestrator_enabled=False))
            self.assertFalse(config['auxiliary']['title_generation']['enabled'])
            raise NativeBoundaryReached()

        argv = ['run_hermes_task.py', '--manifest', str(self.task),
                '--exchange', str(self.exchange), '--run-id', 'composition-control',
                '--python', sys.executable, '--upstream', str(self.upstream),
                '--revision', self.revision, '--contained-tools',
                '--owned-native-delegation']
        with patch.object(sys, 'argv', argv), \
                patch.object(run_hermes_task.subprocess, 'run', side_effect=process_boundary), \
                patch.object(launch_hermes, 'sandbox_command', side_effect=native_boundary):
            run_hermes_task.main()

    def test_real_seeded_prepare_reaches_owned_native_launch_admission(self):
        with self.assertRaises(NativeBoundaryReached):
            self.launch()

    def test_foreign_config_is_refused_before_prepare_and_never_overwritten(self):
        self.profile.mkdir(parents=True)
        config = self.profile / 'config.yaml'
        before = b'{"delegation":{"max_spawn_depth":3}}'
        config.write_bytes(before)
        with self.assertRaisesRegex(ValueError, 'requires_fresh_profile'):
            self.launch()
        self.assertEqual(config.read_bytes(), before)
        self.assertFalse((self.exchange / 'hermes-corpus').exists())

    def test_config_added_after_prepare_still_refuses_without_mutation(self):
        before = b'{"foreign":true}'
        def add_config():
            (self.profile / 'config.yaml').write_bytes(before)
        with self.assertRaisesRegex(ValueError, 'requires_fresh_profile'):
            self.launch(add_config)
        self.assertEqual((self.profile / 'config.yaml').read_bytes(), before)

    def test_undeclared_workspace_file_refuses_without_config_write(self):
        path = self.profile / 'workspace/foreign.txt'
        with self.assertRaisesRegex(ValueError, 'prepared_contents'):
            self.launch(lambda: path.write_text('Undeclared fixture.'))
        self.assertFalse((self.profile / 'config.yaml').exists())
        self.assertEqual(path.read_text(), 'Undeclared fixture.')

    def test_changed_seed_bytes_refuse_before_native_launch(self):
        path = self.profile / 'workspace/question/source.txt'
        with self.assertRaisesRegex(ValueError, 'prepared_seed_changed'):
            self.launch(lambda: path.write_text('Changed fixture.'))
        self.assertFalse((self.profile / 'config.yaml').exists())

    def test_workspace_symlink_refuses_and_target_remains_untouched(self):
        target = self.profile / 'held-workspace'
        def replace():
            workspace = self.profile / 'workspace'
            workspace.rename(target)
            workspace.symlink_to(target, target_is_directory=True)
        with self.assertRaises(ValueError):
            self.launch(replace)
        self.assertFalse((self.profile / 'config.yaml').exists())
        self.assertEqual((target / 'question/source.txt').read_text(), self.body)

    def test_nested_seed_symlink_refuses_even_when_bytes_match(self):
        target = self.root / 'matching-source.txt'
        target.write_text(self.body)
        def replace():
            path = self.profile / 'workspace/question/source.txt'
            path.unlink()
            path.symlink_to(target)
        with self.assertRaises(ValueError):
            self.launch(replace)
        self.assertFalse((self.profile / 'config.yaml').exists())
        self.assertEqual(target.read_text(), self.body)

    def test_foreign_artifact_mapping_is_refused(self):
        def replace():
            path = self.exchange / 'hermes-corpus/task-mapping.json'
            mapping = json.loads(path.read_text())
            mapping['artifact_paths'][self.artifact] = str(self.root / 'foreign.md')
            path.write_text(json.dumps(mapping))
        with self.assertRaisesRegex(ValueError, 'prepared_mapping'):
            self.launch(replace)
        self.assertFalse((self.profile / 'config.yaml').exists())
        self.assertFalse((self.root / 'foreign.md').exists())

    @unittest.skipUnless(hasattr(os, 'mkfifo'), 'Linux evaluator FIFO control')
    def test_nonregular_seed_is_refused_without_blocking(self):
        def replace():
            path = self.profile / 'workspace/question/source.txt'
            path.unlink()
            os.mkfifo(path)
        with self.assertRaisesRegex(ValueError, 'prepared_file'):
            self.launch(replace)
        self.assertFalse((self.profile / 'config.yaml').exists())

    def test_undeclared_empty_directory_is_refused(self):
        with self.assertRaisesRegex(ValueError, 'prepared_contents'):
            self.launch(lambda: (self.profile / 'workspace/foreign-empty').mkdir())
        self.assertFalse((self.profile / 'config.yaml').exists())

    def test_seed_alias_is_preserved_by_actual_prepare_and_admission(self):
        import hashlib
        task = json.loads(self.task.read_text())
        task['seed_files'].append(dict(path='/chat/question/copied.txt',
            content_seed_path=self.seed,
            sha256=hashlib.sha256(self.body.encode()).hexdigest()))
        self.task.write_text(json.dumps(task))
        with self.assertRaises(NativeBoundaryReached):
            self.launch()
        self.assertEqual((self.profile / 'workspace/question/copied.txt').read_text(), self.body)

    def test_empty_declared_workspace_preserves_fresh_launcher_behavior(self):
        task = json.loads(self.task.read_text())
        task['seed_files'] = []
        self.task.write_text(json.dumps(task))
        self.profile.mkdir(parents=True)
        with self.assertRaises(NativeBoundaryReached):
            self.launch(verify_seed=False)


if __name__ == '__main__':
    unittest.main()
