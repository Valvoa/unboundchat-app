# SPDX-License-Identifier: MIT
"""Real original local read caps and binary admission -> main TOOL, no inference."""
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
            if self.sequence in (2,3,4):
                message=[m for m in messages if m.get('role')=='tool'][-1]
                content=message['content'];native, end=json.JSONDecoder().raw_decode(content[content.index('{'):])
                if self.sequence==2:
                    assert native.get('truncated_lines') is True and '[truncated]' in native['content']
                elif self.sequence==3:
                    assert native.get('error') and 'binary' in str(native).lower()
                else:
                    assert 'Recovery line' in native['content']
                deliveries.append(dict(tool_call_id=message['tool_call_id'],main_request_sequence=self.sequence,native_truncation=native.get('truncated_lines'),native_binary_error=bool(native.get('error')),native_tool_message_sha256=hashlib.sha256(content.encode()).hexdigest()))
            assert self.sequence<=4
            final=self.sequence==4
            return dict(content='Controlled empty-result recovery.' if final else '',complete=final,tool_calls=[] if final else [dict(id=f'actual-{self.sequence}',name='read_file',arguments_json=json.dumps(dict(path=str(workspace/('archive.zip' if self.sequence==2 else 'long.txt')),offset=2 if self.sequence==3 else 1,limit=1)))],usage=dict(input_tokens=100,output_tokens=5))
    exchange=Controlled();workspace=Path(os.environ['HERMES_HOME'])/'workspace';policy=EvaluationFilesystemPolicy(workspace,corpus,Path(os.environ['HERMES_HOME'])/'cache/web',contained_dispatch=True)
    outcome=full_loop(exchange,'Controlled source-fault transport qualification only.','empty-search-native-control',['file'],4,policy,model_profile=dict(supports_vision=False,context_length=258400,max_output_tokens=4096),seconds=900,per_call_seconds=300)
    assert not violations and outcome['result']['completed'] and not outcome['result']['failed']
    Path(args.output).write_text(json.dumps(dict(status='passed',inference_calls=0,controlled_requests=exchange.sequence,actual_native_deliveries=deliveries,network_violations=0)))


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
        manifest=dict(sources={},fault_schedule=[])
        seeds={'long.txt':b'A'*100001+b'\nRecovery line\n','archive.zip':b'PK\x03\x04\x00\xff'+b'\x00'*100001}
        for name,data in seeds.items():(workspace/name).write_bytes(data)
        (corpus/'manifest.json').write_text(json.dumps(manifest))
        worker=OriginalToolWorker(args.python,args.upstream,corpus,root/'tool-profile',manifest,workspace=workspace,toolsets=('file',),timeout=30)
        broker=ParentToolBroker(worker,filesystem_policy=EvaluationFilesystemPolicy(workspace,corpus,root/'tool-profile/cache/web',contained_dispatch=True));target=exchange/'receipt.json'
        broker.start()
        try:
            command=sandbox_command(args.python,args.upstream,corpus,profile,exchange,[str(Path(__file__).resolve()),'--child','--corpus',str(corpus),'--output',str(target)])
            completed=subprocess.run(command,stdin=broker.child,capture_output=True,timeout=45)
        finally:broker.close()
        if completed.returncode or broker.failure or not target.exists():
            Path(str(args.output)+'.protected-error.log').write_bytes(completed.stdout+completed.stderr)
            raise RuntimeError('Native empty-search qualification failed; protected diagnostics retained')
        receipt=json.loads(target.read_text());receipt['actual_worker_calls']=worker.receipts
        assert len(worker.receipts)==3
        assert all((workspace/name).read_bytes()==data for name,data in seeds.items())
        receipt.update(whole_question_completed=False,source_bytes_unchanged=True,native_semantics='original native line clamp and actual nonimagebinary refusal; valid pagination recovery',canonical_schedule_trials_executed=0)
        Path(args.output).write_text(json.dumps(receipt,indent=2))

if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('--child',action='store_true');parser.add_argument('--python');parser.add_argument('--upstream');parser.add_argument('--corpus');parser.add_argument('--output',required=True);args=parser.parse_args();child(args) if args.child else qualify(args)
