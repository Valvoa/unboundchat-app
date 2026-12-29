# SPDX-License-Identifier: MIT
"""Full evidence remains hash-bound while the driver terminal stays bounded."""
import copy
import hashlib
import json
from pathlib import Path
import tempfile
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "tool/research_reasoner"))

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))

from bridge_driver import serve
from campaign_runner import resolve_terminal_evidence
from owned_request_protocol import OwnedRequestProfile


class OwnedTerminalEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.profile = OwnedRequestProfile(phases=['main', 'compression'])
        self.full = {'version': 1, 'run_id': 'large', 'operation': 'terminal',
                     'payload': {'status': 'measured', 'surface_retired': True,
                                 'evidence': 'x' * 70000}}
        self.write_full()

    def write_full(self):
        raw = json.dumps(self.full).encode()
        (self.root / 'full-terminal-receipt.json').write_bytes(raw)
        self.terminal = {'version': 1, 'run_id': 'large', 'operation': 'terminal',
                         'payload': {'status': 'measured', 'surface_retired': True,
                                     'evidence_receipt': {
                                         'file': 'full-terminal-receipt.json',
                                         'bytes': len(raw),
                                         'sha256': hashlib.sha256(raw).hexdigest()}}}

    def resolve(self, terminal=None):
        return resolve_terminal_evidence(terminal or self.terminal, self.root,
                                         'large', owned_profile=self.profile)

    def test_driver_accepts_bounded_terminal_and_consumer_retains_all_evidence(self):
        (self.root / 'terminal.json').write_text(json.dumps(self.terminal))
        outcome = serve(self.root, seconds=1, calls=1, tokens=100,
                        per_call_seconds=1, owned_profile=self.profile)
        self.assertEqual(outcome['status'], 'executor_terminal')
        self.assertEqual(outcome['executor_status'], 'measured')
        self.assertEqual(self.resolve(), self.full)
        self.assertFalse(list(self.root.glob('model-*.request.json')))

    def test_legacy_small_terminal_is_unchanged(self):
        small = {'payload': {'status': 'runner_failed'}}
        self.assertIs(resolve_terminal_evidence(small, self.root, 'large'), small)

    def test_changed_evidence_cannot_be_scored(self):
        path = self.root / 'full-terminal-receipt.json'
        path.write_bytes(path.read_bytes().replace(b'xxx', b'yyy', 1))
        with self.assertRaisesRegex(ValueError, 'digest'):
            self.resolve()

    def test_missing_evidence_cannot_be_scored(self):
        (self.root / 'full-terminal-receipt.json').unlink()
        with self.assertRaises(OSError):
            self.resolve()

    def test_identity_status_and_retirement_must_join(self):
        for field, value in [('run_id', 'different'), ('status', 'passed'),
                             ('surface_retired', False)]:
            with self.subTest(field=field):
                changed = copy.deepcopy(self.terminal)
                target = changed if field == 'run_id' else changed['payload']
                target[field] = value
                with self.assertRaises(ValueError):
                    self.resolve(changed)

    def test_reference_path_bounds_and_legacy_profile_fail_closed(self):
        for key, value in [('file', '../evidence.json'), ('bytes', 8388609),
                           ('bytes', True), ('bytes', 65536)]:
            with self.subTest(key=key, value=value):
                changed = copy.deepcopy(self.terminal)
                changed['payload']['evidence_receipt'][key] = value
                with self.assertRaises(ValueError):
                    self.resolve(changed)
        with self.assertRaises(ValueError):
            resolve_terminal_evidence(self.terminal, self.root, 'large')

    def test_symbolic_link_is_rejected(self):
        path = self.root / 'full-terminal-receipt.json'
        destination = self.root / 'moved.json'
        path.rename(destination)
        path.symlink_to(destination)
        with self.assertRaisesRegex(ValueError, 'file'):
            self.resolve()
