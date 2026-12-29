# SPDX-License-Identifier: MIT
"""Exercise actual private settlement and copied worker readiness exception seam."""
import os
from contextlib import ExitStack
import tempfile
from pathlib import Path
import sys
ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / "tool/research_evaluation"))
import unittest
from unittest.mock import patch
from owned_spill_publication import OwnedSpillPublication
from startup_tool_graph import settle_tool_graph
import tool_worker_client


class Owner:
    def __init__(self, events, fail=False):
        self.events, self.fail = events, fail
    def close(self, deadline=None):
        self.events.append('worker_closed')
        if self.fail:
            raise RuntimeError('worker_unsettled')


class StartupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.base = Path(self.temp.name)
        self.public = OwnedSpillPublication(self.base / 'publication', self.base / 'anchor')
    def tearDown(self):
        self.public.close_handles()
        self.temp.cleanup()

    def test_failed_before_worker_reference_retains_publication_and_primary(self):
        primary = ValueError('constructor_failure')
        with self.assertRaises(BaseExceptionGroup) as caught:
            settle_tool_graph(None, None, self.public, deadline=None, primary_failure=primary)
        self.assertIs(caught.exception.exceptions[0], primary)
        self.assertFalse(self.public.retired)
        self.assertTrue(self.public.closed)
        self.assertTrue(self.public.root.exists())

    def test_failed_after_worker_acquisition_retires_worker_then_publication(self):
        events = []
        settle_tool_graph(Owner(events), None, self.public, deadline=0,
                          primary_failure=ValueError('broker_construction_failed'))
        self.assertEqual(events, ['worker_closed'])
        self.assertTrue(self.public.retired)
        self.assertTrue(self.public.closed)

    def test_failed_after_broker_acquisition_calls_actual_owner_close(self):
        events = []
        public = self.public
        class Broker:
            def close(self, deadline=None, retire_publication=True):
                events.append('broker_settled')
                public.retire()
        settle_tool_graph(None, Broker(), public, deadline=0,
                          primary_failure=ValueError('parent_Popen_failed'))
        self.assertEqual(events, ['broker_settled'])
        self.assertTrue(public.retired)

    def test_known_worker_retired_but_publication_retained_for_unknown_native_parent(self):
        events = []
        settle_tool_graph(Owner(events), None, self.public, deadline=0,
                          allow_publication_retirement=False)
        self.assertEqual(events, ['worker_closed'])
        self.assertFalse(self.public.retired)
        self.assertTrue(self.public.closed)
        self.assertTrue(self.public.root.exists())

    def test_cleanup_failure_preserves_primary_and_no_retirement_claim(self):
        events = []
        primary = ValueError('parent_start_failed')
        with self.assertRaises(BaseExceptionGroup) as caught:
            settle_tool_graph(Owner(events, fail=True), None, self.public,
                              deadline=0, primary_failure=primary)
        self.assertIs(caught.exception.exceptions[0], primary)
        self.assertEqual(str(caught.exception.exceptions[1]), 'worker_unsettled')
        self.assertFalse(self.public.retired)

    def test_primary_tool_and_handle_cleanup_errors_all_preserved(self):
        primary = ValueError('primary')
        class Publication:
            retired = False
            closed = False
            def close_handles(self): raise OSError('handle')
        with self.assertRaises(BaseExceptionGroup) as caught:
            settle_tool_graph(Owner([], fail=True), None, Publication(),
                              deadline=0, primary_failure=primary)
        self.assertIs(caught.exception.exceptions[0], primary)
        secondary = caught.exception.exceptions[1]
        self.assertEqual([str(e) for e in secondary.exceptions], ['worker_unsettled', 'handle'])

    def test_real_copied_worker_constructor_readiness_error_closes_owner(self):
        # The bounded writer requires real selectable pipe descriptors.
        with ExitStack() as streams:
            def pipe():
                reader, writer = os.pipe()
                return (streams.enter_context(os.fdopen(reader, 'rb', buffering=0)),
                        streams.enter_context(os.fdopen(writer, 'wb', buffering=0)))
            stdin_reader, stdin_writer = pipe()
            stdout_reader, stdout_writer = pipe()
            stderr_reader, stderr_writer = pipe()
            process = type('Process', (), dict(stdin=stdin_writer,
                stdout=stdout_reader, stderr=stderr_reader))()
            events = []
            revision = 'b7200efef01dce2097c3c5556843ff3cd2764789'
            with patch.object(tool_worker_client.subprocess, 'check_output', side_effect=[revision, '']), \
                 patch.object(tool_worker_client.subprocess, 'call', return_value=0), \
                 patch.object(tool_worker_client, 'worker_command', return_value=['controlled']), \
                 patch.object(tool_worker_client, 'verify_sandbox_code'), \
                 patch.object(tool_worker_client.subprocess, 'Popen', return_value=process), \
                 patch.object(tool_worker_client.OriginalToolWorker, '_read', return_value={'operation': 'bad'}), \
                 patch.object(tool_worker_client.OriginalToolWorker, 'close', side_effect=lambda: events.append('closed')):
                with self.assertRaisesRegex(ValueError, 'readiness'):
                    tool_worker_client.OriginalToolWorker('python', self.base, self.base, self.base,
                        {'sources': {}}, workspace=self.base, spill_publication=self.public)
            self.assertEqual(events, ['closed'])
            self.assertTrue(self.public.retired)


if __name__ == '__main__':
    unittest.main()
