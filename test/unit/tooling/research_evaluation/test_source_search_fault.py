# SPDX-License-Identifier: MIT
import sys
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[4]/'tool/research_evaluation'))
from source_faults import SEARCH_PROTOCOL, search_fault_from_schedule

class SearchFaultContractTest(unittest.TestCase):
    def test_exact_optin_and_native_envelope_preserved(self):
        row=dict(boundary='search', kind='empty_search', at_tool_call=1, empty_result_count=1)
        for change in [dict(at_tool_call=True), dict(empty_result_count=True), dict(extra=1)]:
            with self.assertRaises(ValueError):search_fault_from_schedule([dict(row, **change)], SEARCH_PROTOCOL, 'direct_public_search_only')
        for scope in [None, True, 'invented']:
            with self.assertRaises(ValueError):search_fault_from_schedule([row], SEARCH_PROTOCOL, scope)
        fault=search_fault_from_schedule([row], SEARCH_PROTOCOL, 'direct_public_search_only')
        native=dict(success=True, data=dict(web=[{'url':'https://example.org'}]))
        self.assertIs(fault.apply('q', native), native)
        fault.public_call('actual-first-local');fault.public_call('actual-search')
        empty=fault.apply('q', native)
        self.assertEqual(empty['data']['web'], []);self.assertEqual(len(native['data']['web']), 1)
        self.assertIs(fault.apply('q', native), native)
        self.assertEqual(fault.receipts[0]['public_call'], 2)
