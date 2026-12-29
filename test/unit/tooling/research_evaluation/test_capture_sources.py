# SPDX-License-Identifier: MIT
"""Whole-response bounds, including reads that outlive socket timeouts."""
import hashlib
import multiprocessing
import json
from pathlib import Path
import signal
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'tool/research_evaluation'))
import capture_sources as module


class Response:
    url = 'https://example.org/source'
    status = 200
    headers = {'content-type': 'text/plain'}
    def __init__(self, body=b'public bytes', delay=0):
        self.body, self.delay = body, delay
    def __enter__(self):
        return self
    def __exit__(self, *args):
        pass
    def read(self, size):
        if self.delay:
            # Simulate a read kept alive by dribbling bytes, even ignoring TERM.
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            time.sleep(self.delay)
        return self.body[:size]


class Opener:
    def __init__(self, response, delay=0):
        self.response, self.delay = response, delay
    def open(self, request, timeout):
        time.sleep(self.delay)
        return self.response


class CaptureSourcesTest(unittest.TestCase):
    def capture(self, root, response, *, timeout=.15, open_delay=0, **kwargs):
        # Fork only in fixtures to inherit the fake HTTPS transport. Production
        # uses spawn so no calling process locks or threads are inherited.
        with patch.object(module, 'build_opener', return_value=Opener(response, open_delay)), \
             patch('multiprocessing.get_context', return_value=multiprocessing.get_context('fork')):
            return module.capture(Response.url, root, {'example.org'}, timeout=timeout, **kwargs)

    def test_dribbling_response_is_cancelled_without_publication_or_live_worker(self):
        with tempfile.TemporaryDirectory() as directory:
            before = {p.pid for p in multiprocessing.active_children()}
            started = time.monotonic()
            with self.assertRaises(TimeoutError):
                self.capture(directory, Response(delay=1.5))
            self.assertLess(time.monotonic() - started, 1.2)
            self.assertEqual(list(Path(directory).iterdir()), [])
            self.assertEqual({p.pid for p in multiprocessing.active_children()}, before)

    def test_open_and_body_share_one_deadline(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(TimeoutError):
                self.capture(directory, Response(delay=.12), open_delay=.12)
            self.assertEqual(list(Path(directory).iterdir()), [])

    def test_capture_keeps_byte_budget_hash_and_unqualified_receipt(self):
        with tempfile.TemporaryDirectory() as directory:
            receipt = self.capture(directory, Response(), timeout=2)
            self.assertEqual(receipt['oracle_status'], 'unqualified')
            self.assertEqual(receipt['sha256'], hashlib.sha256(b'public bytes').hexdigest())
            path = Path(directory) / receipt['path']
            self.assertEqual(path.read_bytes(), b'public bytes')
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaisesRegex(ValueError, 'byte budget'):
                self.capture(directory, Response(), timeout=2, max_bytes=2)
            self.assertEqual(list(Path(directory).iterdir()), [])

    def test_undeclared_final_authority_and_credentials_remain_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            response = Response()
            response.url = 'https://unlisted.invalid/source'
            with self.assertRaisesRegex(ValueError, 'authorities'):
                self.capture(directory, response, timeout=2)
            for url in ('http://example.org/a', 'https://u:p@example.org/a',
                        'https://example.org/a?token=synthetic'):
                with self.assertRaises(ValueError):
                    module.capture(url, directory, {'example.org'})

    def test_spawn_worker_validates_url_without_network(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaisesRegex(ValueError, 'HTTPS authority'):
                module.capture('http://example.org/source', directory, {'example.org'}, timeout=2)

    def test_timeout_is_reported_and_next_source_and_ledger_complete(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            catalog = root / 'catalog.json'
            catalog.write_text(json.dumps(dict(questions=[dict(primary_source_candidates=[
                dict(url='https://example.org/slow', allowed_hosts=['example.org']),
                dict(url='https://example.org/fast', allowed_hosts=['example.org'])])])))
            with patch.object(sys, 'argv', ['capture_sources', '--catalog', str(catalog), '--output', directory]), \
                 patch.object(module, 'capture', side_effect=[TimeoutError('public_source_deadline_exhausted'),
                     dict(sha256='a' * 64, oracle_status='unqualified')]), \
                 patch('builtins.print') as printed:
                module.main()
            ledger = json.loads((root / 'capture-ledger.json').read_text())
            self.assertEqual(ledger['receipts'][0]['status'], 'capture_timed_out')
            self.assertEqual(ledger['receipts'][0]['error_type'], 'TimeoutError')
            self.assertEqual(ledger['receipts'][0]['oracle_status'], 'unqualified')
            self.assertEqual(len(ledger['receipts']), 2)
            printed.assert_called_once_with('{"source_count": 2, "captured": 1}')
