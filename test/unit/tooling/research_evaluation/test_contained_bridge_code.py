# SPDX-License-Identifier: MIT
import hashlib
import importlib.util
import os
from pathlib import Path
import tempfile
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[4]
MODULE = ROOT / 'tool/research_evaluation/contained_bridge_code.py'
spec = importlib.util.spec_from_file_location('contained_bridge_code', MODULE)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


class StagingTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.source = self.root / 'source'
        self.source.mkdir()
        for name in m.BRIDGE_MODULES:
            (self.source / name).write_bytes(('# controlled ' + name + '\n').encode())
        self.pins = {n: hashlib.sha256((self.source / n).read_bytes()).hexdigest()
                     for n in m.BRIDGE_MODULES}
        self.dest = self.root / 'staged'

    def tearDown(self):
        if self.dest.is_dir():
            self.dest.chmod(0o700)
        self.temp.cleanup()

    def stage(self):
        return m.stage_contained_bridge_code(self.source, self.dest,
                                            expected_sha256=self.pins)

    def test_fixed_closure_exact_bytes_modes_no_operator_reports(self):
        for name in ('oracle.json', 'test_secret.py', 'run_native.py', 'freeze.json'):
            (self.source / name).write_text('CONTROLLED EXCLUDED')
        receipt = self.stage()
        self.assertEqual(set(self.dest.iterdir()), {self.dest / n for n in m.BRIDGE_MODULES})
        self.assertEqual(self.dest.stat().st_mode & 0o777, 0o555)
        for name in m.BRIDGE_MODULES:
            self.assertEqual((self.dest / name).read_bytes(), (self.source / name).read_bytes())
            self.assertEqual((self.dest / name).stat().st_mode & 0o777, 0o444)
            self.assertEqual(receipt['files'][name]['copy']['sha256'], self.pins[name])
        self.assertTrue(receipt['requires_existing_readonly_mount'])

    def test_existing_destination_refused_unchanged(self):
        self.dest.mkdir()
        (self.dest / 'neighbor').write_text('PRESERVE')
        with self.assertRaises(FileExistsError): self.stage()
        self.assertEqual((self.dest / 'neighbor').read_text(), 'PRESERVE')

    def test_source_symlink_refused(self):
        leaf = self.source / m.BRIDGE_MODULES[0]
        target = self.root / 'outside'; target.write_bytes(leaf.read_bytes())
        leaf.unlink(); leaf.symlink_to(target)
        with self.assertRaises(OSError): self.stage()
        self.assertEqual(target.read_bytes(), b'# controlled dispatcher_faults.py\n')

    def test_parent_alias_refused(self):
        alias = self.root / 'alias'; alias.symlink_to(self.source, target_is_directory=True)
        with self.assertRaises(OSError):
            m.stage_contained_bridge_code(alias, self.dest, expected_sha256=self.pins)
        self.assertFalse(self.dest.exists())

    def test_changed_hash_refused(self):
        (self.source / m.BRIDGE_MODULES[0]).write_text('CHANGED')
        with self.assertRaisesRegex(ValueError, 'hash_changed'): self.stage()

    def test_missing_or_extra_pin_refused_before_publication(self):
        for pins in ({k:v for k,v in self.pins.items() if k != m.BRIDGE_MODULES[0]},
                     dict(self.pins, **{'operator.py': 'a'*64})):
            with self.assertRaisesRegex(ValueError, 'exact_bridge_closure'):
                m.stage_contained_bridge_code(self.source, self.dest, expected_sha256=pins)
        self.assertFalse(self.dest.exists())

    def test_replaced_source_during_read_refused(self):
        original = m._read
        replaced = False
        def read(fd):
            nonlocal replaced
            data = original(fd)
            if not replaced:
                replaced = True
                leaf = self.source / m.BRIDGE_MODULES[0]
                leaf.unlink(); leaf.write_bytes(data)
            return data
        with patch.object(m, '_read', side_effect=read):
            with self.assertRaisesRegex(ValueError, 'identity_changed'): self.stage()

    def test_late_source_epoch_mutation_refused(self):
        original = m._source
        count = 0
        def source(fd, name, expected):
            nonlocal count
            result = original(fd, name, expected)
            count += 1
            if count == 2 * len(m.BRIDGE_MODULES):
                (self.source / m.BRIDGE_MODULES[0]).write_text('LATE CHANGE')
            return result
        with patch.object(m, '_source', side_effect=source):
            with self.assertRaisesRegex(ValueError, 'hash_changed'): self.stage()

    def test_cleanup_attempts_all_handles_preserving_primary(self):
        real_directory = m._directory
        real_close = os.close
        handles = []
        closed = []
        def directory(path):
            fd = real_directory(path)
            handles.append(fd)
            return fd
        def close(fd):
            real_close(fd)
            if fd in handles:
                closed.append(fd)
                raise OSError('controlled_close_failure')
        (self.source / m.BRIDGE_MODULES[0]).write_text('CHANGED')
        with patch.object(m, '_directory', side_effect=directory), patch.object(m.os, 'close', side_effect=close):
            with self.assertRaises(BaseExceptionGroup) as caught:
                self.stage()
        self.assertEqual(set(closed), set(handles))
        self.assertTrue(any(isinstance(e, ValueError) and str(e) == 'bridge_source_hash_changed'
                            for e in caught.exception.exceptions))
        self.assertEqual(sum(isinstance(e, OSError) for e in caught.exception.exceptions), 2)

    def test_directory_close_compound_error_no_retry_or_leak(self):
        real_open, real_close = os.open, os.close
        acquired, closed = [], []
        def opened(*args, **kwargs):
            fd = real_open(*args, **kwargs)
            acquired.append(fd)
            return fd
        def close(fd):
            closed.append(fd)
            real_close(fd)
            raise OSError('controlled_uncertain_close')
        with patch.object(m.os, 'open', side_effect=opened), patch.object(m.os, 'close', side_effect=close):
            with self.assertRaises(BaseExceptionGroup) as caught:
                m._directory(self.source)
        self.assertEqual(closed, acquired)
        self.assertEqual(len(caught.exception.exceptions), 2)
        for fd in acquired:
            with self.assertRaises(OSError): os.fstat(fd)

    def test_destination_parent_replacement_does_not_touch_neighbor(self):
        parent = self.root / 'target-parent'; parent.mkdir()
        self.dest = parent / 'staged'
        retained = self.root / 'retained-parent'
        actual_source = m._source
        count = 0
        def source(fd, name, expected):
            nonlocal count
            result = actual_source(fd, name, expected)
            count += 1
            if count == 2 * len(m.BRIDGE_MODULES):
                parent.rename(retained); parent.mkdir()
                (parent / 'neighbor').write_text('PRESERVE')
            return result
        with patch.object(m, '_source', side_effect=source):
            with self.assertRaisesRegex(ValueError, 'logical_directory_changed'): self.stage()
        self.assertEqual((parent / 'neighbor').read_text(), 'PRESERVE')
        self.assertFalse(self.dest.exists())
        self.assertTrue((retained / 'staged').exists())

    def test_capture_hashes_and_before_mount_verification(self):
        self.assertEqual(m.capture_bridge_source_pins(self.source), self.pins)
        receipt = self.stage()
        self.assertTrue(m.verify_staged_bridge_code(receipt))
        retained = self.root / 'retained-stage'
        self.dest.rename(retained)
        self.dest.mkdir()
        (self.dest / 'neighbor').write_text('PRESERVE')
        try:
            with self.assertRaisesRegex(ValueError, 'logical_directory_changed'):
                m.verify_staged_bridge_code(receipt)
            self.assertEqual((self.dest / 'neighbor').read_text(), 'PRESERVE')
        finally:
            retained.chmod(0o700)

    def test_source_parent_replacement_refused(self):
        holder = self.root / 'source-parent'; holder.mkdir()
        self.source.rename(holder / 'source'); self.source = holder / 'source'
        retained = self.root / 'retained-source-parent'
        actual_source = m._source
        replaced = False
        def source(fd, name, expected):
            nonlocal replaced
            result = actual_source(fd, name, expected)
            if not replaced:
                replaced = True
                holder.rename(retained); holder.mkdir(); (holder / 'source').mkdir()
                (holder / 'neighbor').write_text('PRESERVE')
            return result
        with patch.object(m, '_source', side_effect=source):
            with self.assertRaisesRegex(ValueError, 'logical_directory_changed'): self.stage()
        self.assertEqual((holder / 'neighbor').read_text(), 'PRESERVE')

    def test_nonregular_source_refused_without_blocking(self):
        leaf = self.source / m.BRIDGE_MODULES[0]
        leaf.unlink(); os.mkfifo(leaf)
        with self.assertRaisesRegex(ValueError, 'not_regular'): self.stage()


class SandboxStagingTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.tooling = self.root / 'tooling'
        self.tooling.mkdir()
        for name in m.BRIDGE_MODULES:
            (self.tooling / name).write_text('# controlled runtime module\n')
        (self.tooling / 'oracle.json').write_text('EXCLUDED')
        (self.tooling / 'test_operator.py').write_text('EXCLUDED')
        self.profile = self.root / 'profile'
        self.exchange = self.root / 'exchange'
        # Existing isolation imports the actual helper, not the synthetic files.
        sys.path.insert(0, str(MODULE.parent))
        spec = importlib.util.spec_from_file_location('staging_isolation', MODULE.parent / 'isolation.py')
        self.isolation = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.isolation)
        self.isolation.__file__ = str(self.tooling / 'isolation.py')

    def tearDown(self):
        for root in self.profile.glob('.bridge-code-*') if self.profile.exists() else []:
            root.chmod(0o700)
        sys.path.remove(str(MODULE.parent))
        self.temp.cleanup()

    def command(self, entrypoint='original_tool_worker.py'):
        with patch.object(self.isolation.shutil, 'which', return_value='/usr/bin/bwrap'), \
             patch.object(self.isolation.subprocess, 'check_output', return_value='/usr'):
            return self.isolation.sandbox_command(sys.executable, self.tooling,
                self.tooling, self.profile, self.exchange,
                [str(self.tooling / entrypoint)])

    def test_tooling_aliases_and_entrypoint_use_only_curated_mount(self):
        command = self.command()
        self.assertIsInstance(command, list)
        staged = command.bridge_code_receipt['root']
        self.assertNotIn(str(self.tooling), command)
        self.assertEqual(command[-1], str(Path(staged) / 'original_tool_worker.py'))
        self.assertEqual(command[command.index('PYTHONPATH') + 1], staged + ':' + staged)
        self.assertTrue(self.isolation.verify_sandbox_code(command))
        self.assertFalse((Path(staged) / 'oracle.json').exists())
        self.assertFalse((Path(staged) / 'test_operator.py').exists())

    def test_actual_worker_builder_keeps_staged_aliases_and_list_shape(self):
        import tool_worker_client
        corpus = self.root / 'corpus'; corpus.mkdir()
        workspace = self.root / 'workspace'
        with patch.object(tool_worker_client.subprocess, 'check_output', return_value='/usr'):
            command = tool_worker_client.worker_command(sys.executable, MODULE.parent,
                corpus, self.profile, {}, workspace)
        import isolation
        self.assertIsInstance(command, isolation.SandboxCommand)
        self.assertNotIn(str(MODULE.parent), command)
        self.assertTrue(isolation.verify_sandbox_code(command))
        self.assertEqual(command[-1], str(Path(command.bridge_code_receipt['root']) / 'original_tool_worker.py'))
        self.assertNotIn('UNBOUND_RESEARCH_BRIDGE_DIRECTORY', command)
        self.assertEqual(command[command.index('--chdir') + 1], str(workspace))

    def test_replaced_staging_refused_before_native_launch(self):
        command = self.command()
        staged = Path(command.bridge_code_receipt['root'])
        staged.chmod(0o700)
        leaf = staged / 'original_tool_worker.py'
        leaf.chmod(0o600); leaf.write_text('CHANGED')
        with self.assertRaises(ValueError): self.isolation.verify_sandbox_code(command)

    def test_unknown_helper_entrypoint_and_unreceipted_argv_refused(self):
        with self.assertRaisesRegex(ValueError, 'unreviewed_bridge_entrypoint'):
            self.command('test_operator.py')
        with self.assertRaisesRegex(ValueError, 'receipt_required'):
            self.isolation.verify_sandbox_code(['/usr/bin/bwrap'])


if __name__ == '__main__':
    unittest.main()
