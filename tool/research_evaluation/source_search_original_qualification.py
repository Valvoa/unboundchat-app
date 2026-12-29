# SPDX-License-Identifier: MIT
"""Real selected original provider -> native web_search -> main TOOL, no inference."""
import argparse
import hashlib
import json
import os
import subprocess
import tempfile
from pathlib import Path


def child(args):
    from isolation import assert_network_namespace, install_socket_guard
    assert_network_namespace(); violations=[];install_socket_guard({'example.org':'8.8.8.8'},violations)
    import model_tools
    from tool_broker import DispatcherProxy
    model_tools.handle_function_call=DispatcherProxy(0)
    from original_hermes_bridge import full_loop, frozen_provider
    from agent.web_search_registry import register_provider
    from filesystem_policy import EvaluationFilesystemPolicy
    corpus=Path(args.corpus);manifest=json.loads((corpus/'manifest.json').read_text());register_provider(frozen_provider(manifest,corpus))
    deliveries=[]
    class Controlled:
        sequence=0
        def request(self,messages,tools,**metadata):
            self.sequence+=1
            if self.sequence in (2,3):
                message=[m for m in messages if m.get('role')=='tool'][-1]
                content=message['content'];native, end=json.JSONDecoder().raw_decode(content[content.index('{'):])
                assert native['success'] is True
                assert len(native['data']['web'])==(0 if self.sequence==2 else 1)
                deliveries.append(dict(tool_call_id=message['tool_call_id'],main_request_sequence=self.sequence,result_count=len(native['data']['web']),native_tool_message_sha256=hashlib.sha256(content.encode()).hexdigest()))
            assert self.sequence<=3
            final=self.sequence==3
            return dict(content='Controlled empty-result recovery.' if final else '',complete=final,tool_calls=[] if final else [dict(id=f'actual-{self.sequence}',name='web_search',arguments_json=json.dumps(dict(query='controlled query' if self.sequence==1 else 'recovery query')))],usage=dict(input_tokens=100,output_tokens=5))
    exchange=Controlled();workspace=Path(os.environ['HERMES_HOME'])/'workspace';policy=EvaluationFilesystemPolicy(workspace,corpus,Path(os.environ['HERMES_HOME'])/'cache/web',contained_dispatch=True)
    outcome=full_loop(exchange,'Controlled source-fault transport qualification only.','empty-search-native-control',['web'],3,policy,model_profile=dict(supports_vision=False,context_length=258400,max_output_tokens=4096),seconds=900,per_call_seconds=300)
    assert not violations and outcome['result']['completed'] and not outcome['result']['failed']
    Path(args.output).write_text(json.dumps(dict(status='passed',inference_calls=0,controlled_requests=exchange.sequence,actual_native_deliveries=deliveries,search_fault_delivery_receipts=outcome['search_fault_delivery_receipts'],network_violations=0)))


def qualify(args):
    from source_faults import SEARCH_PROTOCOL
    from isolation import sandbox_command,write_isolated_config
    from tool_worker_client import OriginalToolWorker
    from tool_broker import ParentToolBroker
    from filesystem_policy import EvaluationFilesystemPolicy
    with tempfile.TemporaryDirectory(prefix='empty-search-native-proof-') as directory:
        root=Path(directory);corpus=root/'corpus';profile=root/'profile';exchange=root/'exchange';workspace=profile/'workspace'
        for path in (corpus,profile,exchange,workspace):path.mkdir(parents=True,exist_ok=True)
        write_isolated_config(profile,model_profile=dict(supports_vision=False,context_length=258400,max_output_tokens=4096))
        manifest=dict(sources={},search={query:[dict(url='https://example.org/source',title='Controlled source',description='Controlled evidence')] for query in ('controlled query','recovery query')},search_fault_protocol=SEARCH_PROTOCOL,search_fault_scope='direct_public_search_only',fault_schedule=[dict(boundary='search',kind='empty_search',at_tool_call=1,empty_result_count=1)])
        (corpus/'manifest.json').write_text(json.dumps(manifest))
        worker=OriginalToolWorker(args.python,args.upstream,corpus,root/'tool-profile',manifest,workspace=workspace,toolsets=('web',),timeout=30)
        broker=ParentToolBroker(worker,filesystem_policy=EvaluationFilesystemPolicy(workspace,corpus,root/'tool-profile/cache/web',contained_dispatch=True));broker.start();target=exchange/'receipt.json'
        command=sandbox_command(args.python,args.upstream,corpus,profile,exchange,[str(Path(__file__).resolve()),'--child','--corpus',str(corpus),'--output',str(target)])
        try:completed=subprocess.run(command,stdin=broker.child,capture_output=True,timeout=45)
        finally:broker.close()
        if completed.returncode or broker.failure or not target.exists():
            Path(str(args.output)+'.protected-error.log').write_bytes(completed.stdout+completed.stderr)
            raise RuntimeError('Native empty-search qualification failed; protected diagnostics retained')
        receipt=json.loads(target.read_text());receipt['actual_worker_calls']=worker.receipts
        assert len(worker.receipts)==2 and len(worker.receipts[0]['search_fault_receipts'])==1 and not worker.receipts[1]['search_fault_receipts']
        fault=worker.receipts[0]['search_fault_receipts'][0];assert fault['tool_call_id']==receipt['actual_native_deliveries'][0]['tool_call_id']
        from fault_qualification import qualify as qualify_fault
        receipt['fault_qualification']=qualify_fault(manifest['fault_schedule'],worker.receipts,search_deliveries=receipt['search_fault_delivery_receipts'])
        assert receipt['fault_qualification']['passed']
        receipt.update(whole_question_completed=False,native_semantics='successful empty selected-provider envelope; alternate admitted query retrieves source; same-query native cache preserved',canonical_schedule_trials_executed=0)
        Path(args.output).write_text(json.dumps(receipt,indent=2))

if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('--child',action='store_true');parser.add_argument('--python');parser.add_argument('--upstream');parser.add_argument('--corpus');parser.add_argument('--output',required=True);args=parser.parse_args();child(args) if args.child else qualify(args)
