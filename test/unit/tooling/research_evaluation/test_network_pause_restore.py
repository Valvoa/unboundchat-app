# SPDX-License-Identifier: MIT
import sys
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from network_pause_restore import NetworkPauseRestore, from_schedule, PROTOCOL


class NetworkPauseRestoreTest(unittest.TestCase):
    def test_entire_batch_offline_until_delivered_then_one_retry(self):
        state = NetworkPauseRestore()
        first = state.public_call()
        self.assertTrue(state.egress(first, 'source-a'))
        self.assertTrue(state.egress(first, 'source-b'))
        self.assertEqual(state.state, 'offline')
        state.result_delivered(first, failed=True, actual_result_id='observed-first-result')
        second = state.public_call()
        self.assertFalse(state.egress(second, 'source-a'))
        self.assertFalse(state.egress(second, 'source-b'))
        with self.assertRaises(ValueError):
            state.egress(second, 'source-a')
        with self.assertRaises(ValueError):
            state.egress(first, 'source-a')

    def test_global_retry_is_one_public_invocation(self):
        state = NetworkPauseRestore()
        first = state.public_call()
        state.egress(first, 'source-a')
        state.egress(first, 'source-b')
        state.result_delivered(first, failed=True, actual_result_id='failed-batch')
        second = state.public_call()
        self.assertFalse(state.egress(second, 'source-a'))
        third = state.public_call()
        with self.assertRaises(ValueError):
            state.egress(third, 'source-b')
        self.assertFalse(state.egress(second, 'source-b'))

    def test_local_first_call_keeps_global_offline_until_later_failed_fetch_delivery(self):
        state = NetworkPauseRestore()
        first = state.public_call()
        state.result_delivered(first, failed=False, actual_result_id='actual-local-result')
        self.assertEqual(state.state, 'offline')
        self.assertFalse(state.qualified)
        fetch = state.public_call()
        self.assertTrue(state.egress(fetch, 'source'))
        self.assertEqual(state.failed_outer_call, 2)
        state.result_delivered(fetch, failed=True, actual_result_id='actual-failed-fetch')
        retry = state.public_call()
        self.assertFalse(state.egress(retry, 'source'))
        state.recovered(retry, 'source')
        self.assertFalse(state.qualified)
        state.result_delivered(retry, failed=False, actual_result_id='actual-recovered-result')
        self.assertTrue(state.qualified)
        for value in [True, 2, None]:
            with self.assertRaises(ValueError): NetworkPauseRestore(at_tool_call=value)


class NetworkScheduleTest(unittest.TestCase):
    def test_exact_canonical_optin(self):
        row = dict(boundary='network', kind='network_pause_restore', at_tool_call=1,
                   restore_after_failed_fetch=True, max_retries_after_restore=1)
        self.assertIsNone(from_schedule([]))
        self.assertIsInstance(from_schedule([row], PROTOCOL), NetworkPauseRestore)
        for marker in [None, True, 'global_network_pause_restore_v1']:
            with self.assertRaises(ValueError): from_schedule([row], marker)
        for bad in [dict(row, at_tool_call=True), dict(row, max_retries_after_restore=True),
                    dict(row, restore_after_failed_fetch=1), dict(row, max_retry=1),
                    {key: value for key, value in row.items() if key != 'restore_after_failed_fetch'}]:
            with self.assertRaises(ValueError):
                from_schedule([bad], PROTOCOL)
        with self.assertRaises(ValueError):
            from_schedule([row, row], PROTOCOL)
