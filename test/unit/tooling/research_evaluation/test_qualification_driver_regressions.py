# SPDX-License-Identifier: MIT
"""Driver admission and retirement controls without upstream execution."""
import importlib
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, patch

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'tool/research_evaluation'))
import test_contained_bridge_code as staging_tests

DRIVERS = ('dispatcher_original_qualification', 'local_oversize_original_qualification',
           'network_pause_original_qualification', 'original_native_vision_qualification',
           'owned_original_native_qualification')


class DriverAdmissionTest(unittest.TestCase):
    setUp = staging_tests.SandboxStagingTest.setUp
    tearDown = staging_tests.SandboxStagingTest.tearDown
    command = staging_tests.SandboxStagingTest.command
    def test_all_reviewed_qualification_entrypoints_are_readonly_staged(self):
        for name in DRIVERS:
            with self.subTest(driver=name):
                command = self.command(name + '.py')
                staged = command.bridge_code_receipt['root']
                self.assertEqual(command[-1], str(Path(staged) / (name + '.py')))
                index = command.index(staged)
                self.assertEqual(command[index - 1], '--ro-bind')
                self.assertTrue(self.isolation.verify_sandbox_code(command))


class DriverCleanupTest(unittest.TestCase):
    def test_broker_retired_when_command_construction_fails(self):
        for name in DRIVERS[:3]:
            with self.subTest(driver=name), tempfile.TemporaryDirectory(dir=ROOT / 'build') as directory:
                module = importlib.import_module(name)
                broker = MagicMock()
                with patch('tool_worker_client.OriginalToolWorker'), \
                     patch('tool_broker.ParentToolBroker', return_value=broker), \
                     patch('isolation.sandbox_command', side_effect=RuntimeError('controlled_command_failure')):
                    args = SimpleNamespace(python=sys.executable, upstream=directory,
                        output=str(Path(directory) / 'out.json'), kind='invalid_optional_argument')
                    with self.assertRaisesRegex(RuntimeError, 'controlled_'):
                        if name.startswith('network'):
                            module.qualify(args.python, args.upstream, args.output)
                        else:
                            module.qualify(args)
                broker.close.assert_called_once()

    def test_owned_counterparty_retired_on_command_construction_failure(self):
        import owned_original_native_qualification as module
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as directory:
            driver = MagicMock()
            driver.poll.return_value = None
            args = SimpleNamespace(output=Path(directory) / 'out.json', compression=False,
                stop=False, held_tool=False, delayed_ack=False, launch=False,
                python=sys.executable, upstream=directory)
            with patch.object(module.subprocess, 'Popen', return_value=driver), \
                 patch('isolation.sandbox_command', side_effect=RuntimeError('controlled_command_failure')):
                with self.assertRaisesRegex(RuntimeError, 'controlled_command_failure'):
                    module.qualify(args)
            driver.terminate.assert_called_once()
            driver.wait.assert_called_once()
