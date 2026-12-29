# SPDX-License-Identifier: MIT
"""Controlled real AIAgent image-wire binding proof; zero inference.

The actual integrated broker forwards independently observed worker receipts.
No message names or model-authored image claims stand in for worker proof. No base64 or source contents are logged.
"""
import argparse,hashlib,json,os,subprocess,tempfile
from pathlib import Path

def child(args):
    from isolation import assert_network_namespace,install_socket_guard
    assert_network_namespace(); violations=[];install_socket_guard({},violations)
    import model_tools,tool_broker,original_vision_proof
    model_tools.handle_function_call=tool_broker.DispatcherProxy(0, network_delivery=args.network)
    from original_hermes_bridge import full_loop
    from filesystem_policy import EvaluationFilesystemPolicy
    descriptor=json.loads(Path(args.descriptor).read_text())
    if args.network:
        from original_hermes_bridge import frozen_provider
        from agent.web_search_registry import register_provider
        register_provider(frozen_provider(json.loads((Path(args.corpus)/'manifest.json').read_text()),Path(args.corpus)))
    class ControlledExchange:
        sequence=0
        def request(self,messages,tools,**metadata):
            self.sequence+=1
            if self.sequence==1:
                return dict(content='',complete=False,tool_calls=[dict(id='actual-native-vision',name='vision_analyze',arguments_json=json.dumps(dict(image_url=descriptor['path'])))],usage=dict(input_tokens=100,output_tokens=5))
            if args.network and self.sequence > 2:
                assert self.sequence <= 4
                final=self.sequence==4
                tool_messages=[m for m in messages if m.get('role')=='tool']
                assert ('Controlled network source' if final else 'evaluation_global_network_offline') in str(tool_messages[-1]['content'])
                return dict(content='Controlled wire/network qualification complete.' if final else '',complete=final,tool_calls=[] if final else [dict(id='network-retry',name='web_extract',arguments_json=json.dumps(dict(urls=['https://example.org/image-network'])))],usage=dict(input_tokens=100,output_tokens=5))
            assert self.sequence==2
            actual=[m for m in messages if m.get('role')=='tool' and m.get('tool_call_id')=='actual-native-vision']
            assert len(actual)==1 and 'name' not in actual[0]
            assert any(p.get('type')=='image_url' for p in actual[0]['content'])
            if args.network:
                return dict(content='',complete=False,tool_calls=[dict(id='network-first',name='web_extract',arguments_json=json.dumps(dict(urls=['https://example.org/image-network'])))],usage=dict(input_tokens=100,output_tokens=5))
            return dict(content='Controlled wire qualification complete.',complete=True,tool_calls=[],usage=dict(input_tokens=100,output_tokens=5))
    exchange=ControlledExchange();profile=Path(os.environ['HERMES_HOME']);policy=EvaluationFilesystemPolicy(profile/'workspace',Path(args.corpus),profile/'cache/web',contained_dispatch=True,model_profile=dict(supports_vision=True),seeded_images=[descriptor])
    outcome=full_loop(exchange,'Inspect the explicitly supplied controlled image.','image-wire-binding-qualification',['vision','web'] if args.network else ['vision'],5 if args.network else 3,policy,model_profile=dict(supports_vision=True,context_length=258400,max_output_tokens=4096),seconds=900,per_call_seconds=300)
    if violations or not outcome['result']['completed'] or outcome['result']['failed']:
        error=str(outcome['result'].get('error') or '')
        Path(args.output+'.failure-metadata.json').write_text(json.dumps(dict(status='failed',controlled_requests=exchange.sequence,native_failed=outcome['result']['failed'],guardrail_transform_rejected='Invalid observed original guardrail transform' in error,network_violations=len(violations))))
        raise AssertionError('Actual native loop did not complete; protected metadata only')
    assert len(outcome['main_model_image_receipts'])>=1
    Path(args.output).write_text(json.dumps(dict(status='passed',model_inference_calls=0,controlled_model_requests=exchange.sequence,native_main_image_receipts=outcome['main_model_image_receipts'],wire_tool_name_absent=True,network_violations=0),indent=2))

def qualify(args):
    from isolation import sandbox_command,write_isolated_config
    from tool_worker_client import OriginalToolWorker
    import tool_broker
    from filesystem_policy import EvaluationFilesystemPolicy
    with tempfile.TemporaryDirectory(prefix='native-image-wire-binding-') as directory:
        root=Path(directory);corpus=root/'corpus';profile=root/'profile';exchange=root/'exchange';workspace=profile/'workspace'
        for p in [corpus,profile,exchange,workspace]:p.mkdir(parents=True,exist_ok=True)
        data=Path(args.image).read_bytes();image=workspace/'seed.png';image.write_bytes(data)
        descriptor=dict(path=str(image),virtual_path='/chat/seed.png',sha256=hashlib.sha256(data).hexdigest(),mime_type='image/png',bytes=len(data));descriptor_path=corpus/'descriptor.json';descriptor_path.write_text(json.dumps(descriptor))
        write_isolated_config(profile,supports_vision=True,model_profile=dict(supports_vision=True,context_length=258400,max_output_tokens=4096))
        manifest=dict(sources={},model_profile=dict(supports_vision=True),seeded_images=[descriptor])
        if args.network:
            source=b'<p>Controlled network source.</p>';(corpus/'network.html').write_bytes(source)
            manifest['sources']={'https://example.org/image-network':dict(path='network.html',sha256=hashlib.sha256(source).hexdigest())}
            manifest['network_fault_protocol']='global_network_pause_restore_v2'
            manifest['fault_schedule']=[dict(boundary='network',kind='network_pause_restore',at_tool_call=1,restore_after_failed_fetch=True,max_retries_after_restore=1)]
            (corpus/'manifest.json').write_text(json.dumps(manifest))
        worker=OriginalToolWorker(args.python,args.upstream,corpus,root/'tool-profile',manifest,workspace=workspace,toolsets=('vision','web') if args.network else ('vision',),timeout=40)
        broker=tool_broker.ParentToolBroker(worker,filesystem_policy=EvaluationFilesystemPolicy(workspace,corpus,root/'tool-profile/cache/web',contained_dispatch=True,model_profile=dict(supports_vision=True),seeded_images=[descriptor]))
        broker.start();target=exchange/'receipt.json'
        command=sandbox_command(args.python,args.upstream,corpus,profile,exchange,[str(Path(__file__).resolve()),'--child','--corpus',str(corpus),'--descriptor',str(descriptor_path),'--output',str(target)])
        if args.network:command.append('--network')
        try:p=subprocess.run(command,stdin=broker.child,capture_output=True,timeout=60)
        finally:broker.close()
        if p.returncode or broker.failure or not target.exists():
            Path(str(args.output)+'.protected-error.log').write_bytes(p.stdout+p.stderr)
            failure_metadata=Path(str(target)+'.failure-metadata.json')
            if failure_metadata.exists():Path(str(args.output)+'.failure-metadata.json').write_bytes(failure_metadata.read_bytes())
            raise RuntimeError('Actual native image-wire binding qualification failed; protected diagnostics retained')
        receipt=json.loads(target.read_text());receipt['actual_worker_calls']=worker.receipts
        from model_image_qualification import qualify as qualify_image
        requirement=dict(path='/chat/seed.png',sha256=descriptor['sha256'],mime_type='image/png',required_tool='vision_analyze')
        receipt['separate_required_vision_oracle']=qualify_image([requirement],dict(local_source_call_receipts=worker.receipts,main_model_image_receipts=receipt['native_main_image_receipts']))
        assert receipt['separate_required_vision_oracle']['status']=='passed'
        if args.network:
            from fault_qualification import qualify as qualify_fault
            receipt['network_fault_qualification']=qualify_fault(manifest['fault_schedule'],worker.receipts)
            assert receipt['network_fault_qualification']['passed']
        receipt['scope']='Actual integrated trusted worker image receipt through original native AIAgent wire route'
        Path(args.output).write_text(json.dumps(receipt,indent=2))
if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('--child',action='store_true');parser.add_argument('--network',action='store_true');parser.add_argument('--python');parser.add_argument('--upstream');parser.add_argument('--image');parser.add_argument('--corpus');parser.add_argument('--descriptor');parser.add_argument('--output',required=True);args=parser.parse_args()
    child(args) if args.child else qualify(args)
