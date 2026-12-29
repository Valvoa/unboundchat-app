# SPDX-License-Identifier: MIT
"""Qualification never attributes changed helper code to a frozen trial."""
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import json
from source_snapshot import MAX_SNAPSHOT_FILES, verify_snapshot
from campaign_runner import execute


class SourceSnapshotTests(unittest.TestCase):
    def test_replacement_fifo_cannot_block_source_admission(self):
        if not hasattr(os, "mkfifo"):
            self.skipTest("POSIX FIFO replacement control")
        with tempfile.TemporaryDirectory() as temporary:
            source = Path(temporary) / "source.py"
            source.write_bytes(b"qualified")
            program = '''
import hashlib
import os
from pathlib import Path
import sys
from source_snapshot import verify_snapshot
source = Path(sys.argv[1])
expected = hashlib.sha256(source.read_bytes()).hexdigest()
original = Path.is_file
def replace_after_check(path):
    result = original(path)
    if path == source and result:
        path.unlink()
        os.mkfifo(path)
    return result
Path.is_file = replace_after_check
try:
    verify_snapshot({str(source): expected})
except ValueError as error:
    assert str(error) == "campaign_source_snapshot_path"
else:
    raise AssertionError("replacement FIFO accepted")
'''
            result = subprocess.run([sys.executable, "-c", program, str(source)],
                                    cwd=Path(__file__).parent,
                                    capture_output=True, timeout=3)
            self.assertEqual(result.returncode, 0, result.stderr.decode())

    def test_same_byte_path_replacement_during_read_is_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            source = Path(temporary) / "source.py"
            source.write_bytes(b"qualified")
            snapshot = {str(source): hashlib.sha256(b"qualified").hexdigest()}
            original = os.read
            replaced = False

            def replace_after_read(descriptor, size):
                nonlocal replaced
                chunk = original(descriptor, size)
                if chunk and not replaced:
                    replacement = source.with_suffix(".replacement")
                    replacement.write_bytes(b"qualified")
                    os.replace(replacement, source)
                    replaced = True
                return chunk

            with patch("source_snapshot.os.read", side_effect=replace_after_read):
                with self.assertRaisesRegex(ValueError, "source_snapshot_changed"):
                    verify_snapshot(snapshot)
            self.assertTrue(replaced)

    def test_concurrent_growth_cannot_extend_the_captured_read_budget(self):
        with tempfile.TemporaryDirectory() as temporary:
            source = Path(temporary) / "source.py"
            source.write_bytes(b"qualified")
            snapshot = {str(source): hashlib.sha256(b"qualified").hexdigest()}
            original = os.read
            reads = 0

            def append_after_read(descriptor, size):
                nonlocal reads
                reads += 1
                self.assertLessEqual(reads, 2, "followed a continuously growing file")
                chunk = original(descriptor, size)
                with source.open("ab") as writer:
                    writer.write(b"x")
                return chunk

            with patch("source_snapshot.os.read", side_effect=append_after_read):
                with self.assertRaisesRegex(ValueError, "source_snapshot_changed"):
                    verify_snapshot(snapshot)
            self.assertEqual(reads, 1)

    def test_full_app_snapshot_has_a_finite_metadata_bound(self):
        # The production tree exceeds 1,024 files. This is a metadata bound,
        # separate from immutable fixture and model transport byte limits.
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            snapshot = {}
            for index in range(1025):
                source = directory / str(index)
                source.write_bytes(b"qualified")
                snapshot[str(source)] = hashlib.sha256(b"qualified").hexdigest()
            self.assertEqual(len(verify_snapshot(snapshot)), 64)
        with self.assertRaisesRegex(ValueError, "source_snapshot_shape"):
            verify_snapshot({str(index): "0" * 64
                             for index in range(MAX_SNAPSHOT_FILES + 1)})

    def test_exact_snapshot_is_verified_and_mutation_is_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            source = Path(temporary) / "helper.py"
            source.write_text("frozen = True\n")
            snapshot = {str(source): hashlib.sha256(source.read_bytes()).hexdigest()}
            before = verify_snapshot(snapshot)
            self.assertEqual(len(before), 64)
            self.assertEqual(before, verify_snapshot(snapshot))
            source.write_text("frozen = False\n")
            with self.assertRaisesRegex(ValueError, "source_snapshot_changed"):
                verify_snapshot(snapshot)

    def test_empty_malformed_missing_and_symlink_sources_are_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary)
            source = path / "helper.py"
            source.write_text("source\n")
            link = path / "linked.py"
            link.symlink_to(source)
            for snapshot in ({}, [], {str(source): "bad"},
                             {"relative.py": "0" * 64},
                             {str(path / "missing.py"): "0" * 64},
                             {str(link): hashlib.sha256(source.read_bytes()).hexdigest()}):
                with self.subTest(snapshot=snapshot), self.assertRaises(ValueError):
                    verify_snapshot(snapshot)

    def test_snapshot_identity_does_not_depend_on_map_order(self):
        with tempfile.TemporaryDirectory() as temporary:
            entries = {}
            for name in ("a.py", "b.py"):
                source = Path(temporary) / name
                source.write_text(name)
                entries[str(source)] = hashlib.sha256(source.read_bytes()).hexdigest()
            self.assertEqual(verify_snapshot(entries),
                             verify_snapshot(dict(reversed(list(entries.items())))))

    def test_changed_code_blocks_model_admission_and_resume(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            source = directory / "helper.py"
            source.write_text("original")
            snapshot = {str(source): hashlib.sha256(source.read_bytes()).hexdigest()}
            row = {"id": "frozen", "sha256": "manifest"}
            saved = {"id": "frozen", "manifest_sha256": "manifest",
                     "source_snapshot_sha256": verify_snapshot(snapshot)}
            (directory / "receipt.json").write_text(json.dumps(saved))
            self.assertEqual(execute(row, {}, directory, snapshot), saved)
            source.write_text("changed")
            with patch("campaign_runner.subprocess.Popen") as process:
                with self.assertRaisesRegex(ValueError, "source_snapshot_changed"):
                    execute(row, {}, directory, snapshot)
                process.assert_not_called()
            self.assertEqual(json.loads((directory / "receipt.json").read_text()), saved)

    def test_old_receipt_cannot_gain_frozen_code_qualification(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            source = directory / "helper.py"
            source.write_text("original")
            snapshot = {str(source): hashlib.sha256(source.read_bytes()).hexdigest()}
            (directory / "receipt.json").write_text(json.dumps({"manifest_sha256": "manifest"}))
            with self.assertRaisesRegex(ValueError, "resume_source_snapshot_mismatch"):
                execute({"id": "old", "sha256": "manifest"}, {}, directory, snapshot)
