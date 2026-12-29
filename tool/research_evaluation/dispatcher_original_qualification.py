# SPDX-License-Identifier: MIT
"""Actual original loop, scheduled native argument injection, no external inference."""
import argparse,hashlib,json,os,subprocess,tempfile
from pathlib import Path

def child(args):
    from isolation import assert_network_namespace,install_socket_guard
    assert_network_namespace();violations=[];install_socket_guard({'example.org':'8.8.8.8'},violations)
    import model_tools
    from tool_broker import DispatcherProxy
    model_tools.handle_function_call=DispatcherProxy(0)
    from original_hermes_bridge import full_loop,frozen_provider
    from agent.web_search_registry import register_provider
    corpus=Path(args.corpus);manifest=json.loads((corpus/'manifest.json').read_text());register_provider(frozen_provider(manifest,corpus))
    from filesystem_policy import EvaluationFilesystemPolicy
    workspace=Path(os.environ['HERMES_HOME'])/'workspace';urls=list(manifest['sources'])
    class Controlled:
        sequence=0
        def request(self,messages,tools,**metadata):
            self.sequence+=1
            tool_rows=[m for m in messages if m.get('role')=='tool']
            if self.sequence in (2,3):
                content=str(tool_rows[-1]['content'])
                if args.kind=='invalid_optional_argument':
                    assert ('Controlled first line' if self.sequence==2 else 'Controlled second line') in content
                else:
                    assert ('Controlled page 0' if self.sequence==2 else 'Controlled page 5') in content
                    if self.sequence==2:assert 'Controlled page 5' not in content
            assert self.sequence<=3
            final=self.sequence==3;name='read_file' if args.kind=='invalid_optional_argument' else 'web_extract'
            arguments=dict(path=str(workspace/'source.txt'),offset=2,limit=1) if name=='read_file' else dict(urls=[urls[0] if self.sequence==1 else urls[5]])
            return dict(content='Controlled native recovery complete.' if final else '',complete=final,tool_calls=[] if final else [dict(id=f'actual-{self.sequence}',name=name,arguments_json=json.dumps(arguments))],usage=dict(input_tokens=100,output_tokens=5))
    exchange=Controlled();policy=EvaluationFilesystemPolicy(workspace,corpus,Path(os.environ['HERMES_HOME'])/'cache/web',contained_dispatch=True)
    outcome=full_loop(exchange,'Use only supplied controlled sources.','dispatcher-native-control',['file','web'],3,policy,model_profile=dict(supports_vision=False,context_length=258400,max_output_tokens=4096),seconds=900,per_call_seconds=300)
    if violations or outcome['result']['failed'] or not outcome['result']['completed']:
        raise AssertionError('Controlled native argument recovery failed')
    Path(args.output).write_text(json.dumps(dict(status='passed',model_inference_calls=0,controlled_model_requests=exchange.sequence,actual_native_tool_delivery=True,dispatcher_fault_delivery_receipts=outcome['dispatcher_fault_delivery_receipts'],network_violations=0)))

def qualify(args):
    from dispatcher_faults import PROTOCOL
    from isolation import sandbox_command,write_isolated_config
    from tool_worker_client import OriginalToolWorker
    from tool_broker import ParentToolBroker
    from filesystem_policy import EvaluationFilesystemPolicy
    with tempfile.TemporaryDirectory(prefix='dispatcher-native-proof-') as directory:
        root=Path(directory);corpus=root/'corpus';profile=root/'profile';exchange=root/'exchange';workspace=profile/'workspace'
        for p in [corpus,profile,exchange,workspace]:p.mkdir(parents=True,exist_ok=True)
        write_isolated_config(profile,model_profile=dict(supports_vision=False,context_length=258400,max_output_tokens=4096))
        data=b'Controlled first line\nControlled second line\n';(workspace/'source.txt').write_bytes(data)
        sources={}
        for i in range(6):
            body=f'<p>Controlled page {i}.</p>'.encode();(corpus/f'{i}.html').write_bytes(body);sources[f'https://example.org/page-{i}']=dict(path=f'{i}.html',sha256=hashlib.sha256(body).hexdigest())
        manifest=dict(sources=sources,dispatcher_fault_protocol=PROTOCOL,fault_schedule=[dict(boundary='dispatcher',kind=args.kind,public_dispatcher_validation=True)])
        if args.kind=='excessive_batch':manifest['dispatcher_fault_urls']=list(sources)
        (corpus/'manifest.json').write_text(json.dumps(manifest))
        worker=OriginalToolWorker(args.python,args.upstream,corpus,root/'tool-profile',manifest,workspace=workspace,toolsets=('web','file'),timeout=30)
        broker=ParentToolBroker(worker,filesystem_policy=EvaluationFilesystemPolicy(workspace,corpus,root/'tool-profile/cache/web',contained_dispatch=True));target=exchange/'receipt.json'
        broker.start()
        try:
            command=sandbox_command(args.python,args.upstream,corpus,profile,exchange,[str(Path(__file__).resolve()),'--child','--corpus',str(corpus),'--kind',args.kind,'--output',str(target)])
            completed=subprocess.run(command,stdin=broker.child,capture_output=True,timeout=45)
        finally:broker.close()
        if completed.returncode or broker.failure or not target.exists():
            Path(str(args.output)+'.protected-error.log').write_bytes(completed.stdout+completed.stderr)
            raise RuntimeError('Actual native argument proof failed; protected diagnostics retained')
        receipt=json.loads(target.read_text());receipt['actual_worker_calls']=worker.receipts
        assert len(worker.receipts)==2 and worker.receipts[0]['dispatcher_fault_receipts'][0]['actual_dispatch_returned'] and not worker.receipts[1]['dispatcher_fault_receipts']
        assert (workspace/'source.txt').read_bytes()==data
        from fault_qualification import qualify as qualify_fault
        receipt['fault_qualification']=qualify_fault(manifest['fault_schedule'],worker.receipts,dispatcher_deliveries=receipt['dispatcher_fault_delivery_receipts'])
        assert receipt['fault_qualification']['passed']
        receipt['native_behavior']='invalid pagination normalized to first line, valid recovery second line' if args.kind=='invalid_optional_argument' else 'six URL batch silently sliced to first five, sixth retrieved by valid recovery'
        receipt['source_bytes_unchanged']=True
        Path(args.output).write_text(json.dumps(receipt,indent=2))
if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('--child',action='store_true');parser.add_argument('--kind',choices=['invalid_optional_argument','excessive_batch'],required=True);parser.add_argument('--python');parser.add_argument('--upstream');parser.add_argument('--corpus');parser.add_argument('--output',required=True);args=parser.parse_args();child(args) if args.child else qualify(args)
