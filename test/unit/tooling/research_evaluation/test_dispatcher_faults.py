# SPDX-License-Identifier: MIT
import copy
import sys
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from dispatcher_faults import from_schedule, PROTOCOL, digest


class DispatcherFaultTest(unittest.TestCase):
    def test_strict_explicit_declaration_and_no_implicit_injection(self):
        self.assertIsNone(from_schedule([]))
        row=dict(boundary='dispatcher',kind='invalid_optional_argument',public_dispatcher_validation=True)
        for rows,protocol in [([row],None),([row,row],PROTOCOL),([dict(row,extra=True)],PROTOCOL),([dict(row,public_dispatcher_validation=1)],PROTOCOL),([],PROTOCOL)]:
            with self.assertRaises(ValueError):from_schedule(rows,protocol)

    def test_raw_arguments_preserved_exact_once_and_actual_return_bound(self):
        fault=from_schedule([dict(boundary='dispatcher',kind='invalid_optional_argument',public_dispatcher_validation=True)],PROTOCOL)
        args=dict(path='/chat/source.txt',offset=1,limit=3);saved=copy.deepcopy(args)
        self.assertIs(fault.before('search_files',args,'local-first'),args)
        injected=fault.before('read_file',args,'first-read')
        self.assertEqual(args,saved);self.assertEqual(injected['offset'],'not_an_integer')
        self.assertEqual(fault.receipts[0]['public_call'],2)
        self.assertNotIn('actual_dispatch_returned',fault.receipts[0])
        fault.returned('wrong-id',{'error':'model claim'})
        self.assertNotIn('actual_dispatch_returned',fault.receipts[0])
        fault.returned('first-read',{'content':'controlled'})
        self.assertEqual(fault.receipts[0]['actual_result_sha256'],digest({'content':'controlled'}))
        self.assertIs(fault.before('read_file',args,'recovery'),args)

    def test_excessive_batch_uses_six_distinct_explicit_sources(self):
        row=dict(boundary='dispatcher',kind='excessive_batch',public_dispatcher_validation=True)
        urls=[f'https://example.org/{i}' for i in range(6)]
        for bad in [urls[:5],urls+[urls[0]],[urls[0]]*6]:
            with self.assertRaises(ValueError):from_schedule([row],PROTOCOL,admitted_urls=bad)
        fault=from_schedule([row],PROTOCOL,admitted_urls=urls)
        original={'urls':[urls[0]]}
        self.assertEqual(fault.before('web_extract',original,'batch')['urls'],urls)
        self.assertEqual(original,{'urls':[urls[0]]})

    def test_worker_return_alone_and_forged_delivery_cannot_qualify(self):
        from fault_qualification import qualify
        row=dict(boundary='dispatcher',kind='invalid_optional_argument',public_dispatcher_validation=True)
        worker=dict(kind=row['kind'],applied=True,tool_call_id='actual',actual_dispatch_returned=True,actual_result_sha256='a'*64)
        calls=[dict(dispatcher_fault_receipts=[worker])]
        self.assertFalse(qualify([row],calls)['passed'])
        for delivery in [dict(tool_call_id='wrong',raw_result_sha256='a'*64,actual_tool_result_delivered=True),dict(tool_call_id='actual',raw_result_sha256='b'*64,actual_tool_result_delivered=True),dict(tool_call_id='actual',raw_result_sha256='a'*64,actual_tool_result_delivered=False)]:
            self.assertFalse(qualify([row],calls,dispatcher_deliveries=[delivery])['passed'])
        self.assertTrue(qualify([row],calls,dispatcher_deliveries=[dict(tool_call_id='actual',raw_result_sha256='a'*64,actual_tool_result_delivered=True)])['passed'])
