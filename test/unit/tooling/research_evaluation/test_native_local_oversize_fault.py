# SPDX-License-Identifier: MIT
"""Real pinned read_file cap/binary outcomes, not injected tool responses."""
import hashlib
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from tool_worker_client import OriginalToolWorker

@unittest.skipUnless(os.environ.get('UNBOUND_HERMES_UPSTREAM') and os.environ.get('UNBOUND_HERMES_PYTHON'), 'Pinned original required; skip cannot qualify')
class NativeLocalOversizeFaultTest(unittest.TestCase):
    def test_actual_longline_and_binary_refusal_preserve_original_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); corpus = root / 'corpus'; workspace = root / 'workspace'
            corpus.mkdir(); workspace.mkdir()
            text = b'A' * 100001 + b'\nRecovery line\n'
            binary = b'PK\x03\x04\x00\xff' + b'\x00' * 100001
            paths = {'long.txt': text, 'archive.zip': binary}
            for name, data in paths.items(): (workspace / name).write_bytes(data)
            worker = OriginalToolWorker(os.environ['UNBOUND_HERMES_PYTHON'], os.environ['UNBOUND_HERMES_UPSTREAM'], corpus, root / 'profile', dict(sources={}, fault_schedule=[]), workspace=workspace, toolsets=('file',), timeout=25)
            try:
                long = json.loads(worker.call('read_file', dict(path=str(workspace/'long.txt'), offset=1, limit=1), 'controlled', 'long'))
                self.assertTrue(long.get('truncated_lines')); self.assertIn('[truncated]', long['content']); self.assertLess(len(long['content']), len(text))
                refused = json.loads(worker.call('read_file', dict(path=str(workspace/'archive.zip')), 'controlled', 'binary'))
                self.assertTrue(refused.get('error')); self.assertIn('binary', str(refused).lower())
                recovery = json.loads(worker.call('read_file', dict(path=str(workspace/'long.txt'), offset=2, limit=1), 'controlled', 'recovery'))
                self.assertIn('Recovery line', recovery['content'])
                for name, data in paths.items(): self.assertEqual(hashlib.sha256((workspace/name).read_bytes()).digest(), hashlib.sha256(data).digest())
                self.assertFalse(any(call['network_violations'] for call in worker.receipts))
            finally: worker.close()
