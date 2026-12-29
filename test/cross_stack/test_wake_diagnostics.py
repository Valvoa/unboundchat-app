# SPDX-License-Identifier: MIT
import unittest
from wake_diagnostics import format_wake, observe_wake_host, finish_wake_host


class WakeDiagnostics(unittest.TestCase):
    def test_bounded_numeric_allowlist(self):
        secret = 'secret-message-token-https://private'
        row = dict(publishToEngineMs=2001, publishToRelayAcceptMs=5,
                   relayAcceptToFetchStartMs=1000, fetchStartToEngineMs=996,
                   budgetBefore=dict(budgetDelayMs=0, windowRemainingMs=50000,
                                     fetchesUsed=35, token=secret), text=secret)
        case = dict(status='failed', phase='burst_request_9',
                    wakeLatencies=[row] * 1000, wakeBurst=[row] * 1000,
                    wakeBudgetAfter=dict(fetchesUsed=36, url=secret),
                    wakeHost={'failure': dict(load1=2.5, children=8, text=secret)})
        output = format_wake(case)
        self.assertLessEqual(len(output.splitlines()), 19)
        self.assertLess(len(output), 8000)
        self.assertNotIn(secret, output)
        self.assertNotIn('token', output)
        self.assertIn('phase=burst_request_9', output)
        self.assertIn('publishToEngineMs=2001', output)
        self.assertIn('fetchesUsed=35', output)
        self.assertIn('fetchesUsed=36', output)
        self.assertIn('children=8', output)

    def test_rejects_strings_nonfinite_booleans_and_unknown_phases(self):
        row = dict(publishToEngineMs='private', publishToFetchMs=float('nan'),
                   fetchStartToEngineMs=float('inf'), phaseDelayMs=True,
                   budgetBefore={'fetchesUsed': 'private'})
        output = format_wake(dict(phase='private', wakeBurst=[row]))
        self.assertNotIn('private', output)
        self.assertNotIn('nan', output)
        self.assertNotIn('inf', output)
        self.assertNotIn('True', output)
        self.assertIn('phase=unknown', output)

    def test_pass_is_one_line_with_max_and_median(self):
        output = format_wake(dict(status='passed', wakeBurst=[
            {'publishToEngineMs': value} for value in [100, 300, 200]]))
        self.assertEqual(output, 'HOSTED WAKE maxMs=300 medianMs=200')

    def test_host_samples_once_and_clock_brackets_exclude_poll_delay(self):
        import tempfile
        from pathlib import Path
        from unittest.mock import patch
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as directory:
            root = Path(directory)
            marker = root / 'wake-start.clock'
            marker.write_text('1000')
            marker_ms = marker.stat().st_mtime_ns / 1_000_000
            observations = {}
            with patch('os.getloadavg', return_value=(1., 2., 3.)) as load:
                observe_wake_host(root, observations, lambda: 7)
                observe_wake_host(root, observations, lambda: 99)
            self.assertEqual(load.call_count, 1)
            host = finish_wake_host({'wakeClock_start': {
                'beforeMs': marker_ms - 1, 'afterMs': marker_ms + 2}}, observations)
            self.assertEqual(host['start']['children'], 7)
            self.assertEqual(host['start']['dartMinusHarnessMinMs'], -1)
            self.assertEqual(host['start']['dartMinusHarnessMaxMs'], 3)

    def test_extreme_numbers_and_malformed_rows_stay_bounded(self):
        case = dict(phase={'token': 'private'}, wakeBurst=[
            {'publishToEngineMs': 10**10000}, None, 'private',
            {'publishToEngineMs': -10**15, 'budgetBefore': {'fetchesUsed': 10**15}},
        ])
        output = format_wake(case)
        self.assertNotIn('private', output)
        self.assertLess(len(output), 8000)

    def test_failure_block_is_last_in_step_stdout_and_result_keeps_evidence(self):
        import contextlib
        import io
        import json
        import os
        import tempfile
        from pathlib import Path
        from types import SimpleNamespace
        from unittest.mock import patch
        import hosted
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            repo = Path(tmp).resolve()
            retained = repo / 'retained'
            retained.mkdir()
            case = dict(id='H_wake_latency', status='failed', phase='burst_request_0',
                        wakeBurst=[dict(index=0, publishToEngineMs=2001,
                                        budgetBefore={'fetchesUsed': 5})])
            result = dict(status='FAIL', cases=[case], wallSeconds=60,
                          phaseSeconds={}, worldSetup=[], childDiagnostics=[],
                          dartEarlyExit=None, startupCollision=None, cleanupErrors=[])
            output = io.StringIO()
            with patch.object(hosted, 'run_attempt', return_value=result), \
                 patch.object(hosted, 'private_failure_directory', return_value=retained), \
                 patch.dict(os.environ, {'CROSS_STACK_HOSTED_REPORT_DIR': ''}), \
                 contextlib.redirect_stdout(output):
                old_umask = os.umask(0o077)
                try:
                    exit_code = hosted.run_hosted(SimpleNamespace(REPO=repo, machine_guard=lambda: None),
                                                 SimpleNamespace(cases='H_wake_latency', out=repo / 'run'))
                finally:
                    os.umask(old_umask)
            self.assertEqual(exit_code, 1)
            self.assertTrue(output.getvalue().endswith(format_wake(case) + '\n'))
            self.assertIn('publishToEngineMs=2001', output.getvalue()[-12000:])
            report = json.loads((repo / 'run/result.json').read_text())
            self.assertEqual(report['cases'][0]['wakeBurst'], case['wakeBurst'])

    def test_unavailable_post_slow_observation_is_explicit(self):
        output = format_wake({'status': 'failed', 'wakeBudgetAfter': {'observationFailed': 1}})
        self.assertIn('HOSTED WAKE after observationFailed=1', output)
