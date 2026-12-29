# SPDX-License-Identifier: MIT
import copy
import json
import os
import socket
import sys
import tempfile
import unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[4]/'tool/research_evaluation'))
from fault_qualification import qualify
from network_delivery_ack import DeliveryAcks, content_digest
from tool_broker import DispatcherProxy, ParentToolBroker

class SearchFaultDeliveryQualificationTest(unittest.TestCase):
    def test_trusted_worker_and_main_delivery_both_required(self):
        fault=dict(boundary='search',kind='empty_search',at_tool_call=1,empty_result_count=1)
        receipt=dict(kind='empty_search',applied=True,actual_dispatch_returned=True,tool_call_id='actual-search',public_call=2,result_count=0,actual_result_sha256='a'*64)
        calls=[dict(name='web_search',tool_call_id='actual-search',search_fault_receipts=[receipt])]
        delivery=dict(request_kind='main',observer_contract='trusted_native_search_delivery_v1',tool_call_id='actual-search',public_call=2,raw_result_sha256='a'*64,actual_tool_result_sha256='b'*64,model_request_sequence=3,actual_tool_result_delivered=True)
        self.assertTrue(qualify([fault],calls,search_deliveries=[delivery])['passed'])
        self.assertFalse(qualify([fault],calls)['passed'])
        self.assertFalse(qualify([fault],[],search_deliveries=[delivery])['passed'])
        nested=qualify([fault],[dict(name='execute_code',search_fault_observations=[dict(status='not_qualified')])])
        self.assertEqual(nested['checks'][0]['status'],'not_qualified')
        for key,value in [('request_kind','compression'),('observer_contract','stdout_claim'),('tool_call_id','invented'),('public_call',3),('raw_result_sha256','f'*64),('actual_tool_result_sha256',None),('model_request_sequence',True),('actual_tool_result_delivered',False)]:
            self.assertFalse(qualify([fault],calls,search_deliveries=[dict(delivery,**{key:value})])['passed'],key)
        with self.assertRaises(ValueError):qualify([fault,fault],calls,search_deliveries=[delivery])

    def test_real_ack_observer_requires_exact_actual_tool_message_and_sequence(self):
        # Uses same production-boundary ACK implementation as the actual broker.
        parent, child = socket.socketpair()
        self.addCleanup(parent.close)
        proxy = DispatcherProxy(child.detach(), timeout=2)
        self.addCleanup(proxy.channel.close)
        proxy.search_deliveries=DeliveryAcks('trusted-empty-search-v1');proxy.search_delivery_receipts=[]
        proxy.dispatcher_deliveries=None;proxy.network_delivery=False;proxy.deliveries=None
        proxy.persisted_deliveries=None;proxy.persisted_delivery_receipts=[]
        raw=json.dumps(dict(success=True,data=dict(web=[])))
        proxy.search_deliveries.record(public_call=2,tool_call_id='actual',raw_result=raw,serialized_content=raw)
        self.assertEqual(proxy.search_delivery_receipts,[])
        proxy.acknowledge_messages([dict(role='assistant',tool_call_id='actual',content=raw)],model_request_sequence=3)
        self.assertEqual(proxy.search_delivery_receipts,[])
        with self.assertRaises(ValueError):proxy.acknowledge_messages([dict(role='tool',tool_call_id='actual',content='forged')],model_request_sequence=3)
        with self.assertRaises(ValueError):proxy.acknowledge_messages([dict(role='tool',tool_call_id='actual',content=raw)])
        proxy.acknowledge_messages([dict(role='tool',tool_call_id='actual',content=raw)],model_request_sequence=3)
        self.assertEqual(proxy.search_delivery_receipts[0]['raw_result_sha256'],content_digest(raw))
        self.assertEqual(proxy.search_delivery_receipts[0]['model_request_sequence'],3)
        proxy.acknowledge_messages([dict(role='tool',tool_call_id='actual',content=raw)],model_request_sequence=4)
        self.assertEqual(len(proxy.search_delivery_receipts),1)

    def test_actual_broker_rejects_forged_worker_search_binding(self):
        for changed in [dict(tool_call_id='wrong'),dict(actual_result_sha256='f'*64),dict(actual_dispatch_returned=False)]:
            class Worker:
                receipts=[]
                def call(self,name,args,run_id,tool_call_id,**kwargs):
                    result=json.dumps(dict(success=True,data=dict(web=[])))
                    row=dict(tool_call_id=tool_call_id,actual_result_sha256=content_digest(result),actual_dispatch_returned=True,public_call=1)
                    row.update(changed)
                    self.receipts.append(dict(search_fault_receipts=[row]))
                    return result
                def close(self):pass
            worker=Worker();broker=ParentToolBroker(worker);proxy=DispatcherProxy(os.dup(broker.child.fileno()),timeout=2);broker.start()
            try:
                with self.assertRaises(ValueError):proxy('web_search',dict(query='controlled'),'run','actual')
            finally:proxy.channel.close();broker.close()
