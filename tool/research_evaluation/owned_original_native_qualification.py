# SPDX-License-Identifier: MIT
"""Zero-inference actual original AIAgent + owned parent subprocess preflight."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import threading


def child(args):
    from isolation import assert_network_namespace, install_socket_guard
    assert_network_namespace()
    violations = []
    install_socket_guard({}, violations)
    from owned_original_model_exchange import OwnedOriginalModelExchange, TRANSPORT
    from original_hermes_bridge import full_loop
    from filesystem_policy import EvaluationFilesystemPolicy
    from protocol import atomic_json
    directory = Path(args.exchange)
    owner = OwnedOriginalModelExchange(directory, 'original-native-owned-control',
        phases=['main', 'compression'], deadline=time.monotonic()+15, timeout=5)
    policy = EvaluationFilesystemPolicy(Path(os.environ['HERMES_HOME'])/'workspace',
        Path(args.corpus), Path(os.environ['HERMES_HOME'])/'cache/web', contained_dispatch=True)
    if args.compression:
        from original_hermes_bridge import SeamClient
        native_create=SeamClient._create
        fixture_history=[]
        for index in range(40):
            text=''.join(hashlib.sha256(f'{index}:{row}'.encode()).hexdigest() for row in range(110))
            fixture_history.append({'role':'user' if index%2==0 else 'assistant','content':text})
        def with_native_manual_compression(core, **kwargs):
            result=native_create(core,**kwargs)
            if core.exchange.sequence==1:
                compressed=core.agent.context_compressor.compress(fixture_history,force=True)
                assert len(compressed)<len(fixture_history)
                directory.joinpath('fixture-compression-metadata.json').write_text(json.dumps(dict(
                    invocation='actual_native_manual_compress_force_true',
                    original_messages=len(fixture_history), compressed_messages=len(compressed))))
            return result
        SeamClient._create=with_native_manual_compression
    stop_events = []
    stopped_clients=[]
    def native_stop():
        until = time.monotonic()+10
        while time.monotonic()<until:
            if (directory/'fixture-child-started').exists():
                with owner._state_lock:
                    operations = list(owner._operations.values())
                if operations:
                    stopped_clients.append(operations[0].client)
                    scope=operations[0].client.scope
                    operations[0].client.agent._abort_request_openai_client(operations[0].client, reason='controlled_owned_native_stop')
                    scope.cancel('controlled_native_stop')
                    stop_events.append('actual_interrupt_scope_cancelled')
                    return
            time.sleep(.01)
        stop_events.append('fixture_child_start_missing')
    stopper = threading.Thread(target=native_stop) if args.stop else None
    if stopper: stopper.start()
    ack_observations=[]
    def release_delayed_ack():
        until=time.monotonic()+10
        while not (directory/'fixture-first-ack-held.json').exists():
            if time.monotonic()>=until: return
            time.sleep(.01)
        with owner._state_lock:
            assert owner._operations and owner._frames
        assert not owner.receipts
        ack_observations.append('native_request_pending_without_positive_receipt')
        directory.joinpath('fixture-release-first-ack').write_text('release')
    release_thread=threading.Thread(target=release_delayed_ack) if args.delayed_ack else None
    if release_thread: release_thread.start()
    result = full_loop(owner, 'Return a concise controlled completion.',
        'original-native-owned-control', ['file'], 4, policy,
        model_profile={'supports_vision':False,'context_length':258400,'max_output_tokens':4096},
        seconds=15, per_call_seconds=5)
    if stopper: stopper.join(timeout=2)
    if release_thread:
        release_thread.join(timeout=2)
        assert ack_observations==['native_request_pending_without_positive_receipt']
    if args.stop:
        assert stop_events == ['actual_interrupt_scope_cancelled']
        assert not owner.receipts
        assert owner.retirement_receipts[0]['failure']=='own_model_cancelled'
        assert (directory/'model-000001.cancel.json').exists()
        stopped_clients[0].agent.clear_interrupt(hard_cancel=True)
        assert stopped_clients[0].cancelled()
        assert stopped_clients[0].closed.is_set()
        assert stopped_clients[0].scope.reason=='controlled_native_stop'
    else:
        assert result['result']['completed'] and not result['result']['failed']
    assert not violations
    if args.compression:
        assert [row['request_kind'] for row in owner.receipts] == ['main','compression','main'], {'phases':[row['request_kind'] for row in owner.receipts], 'native_result_completed':result['result']['completed']}
        assert len(owner.retirement_receipts)==3
    else:
        assert len(owner.receipts) == (0 if args.stop else 1) and len(owner.retirement_receipts) == 1
    assert owner.retirement_receipts[0]['direct_child_reaped']
    receipt = dict(status='passed', inference_calls=0,
        original_native_main_requests=1, native_compression=args.compression, native_stop=args.stop, delayed_ack_rejoined=args.delayed_ack, native_clear_cannot_revive_request=args.stop, positive_native_usage_emitted=not args.stop, native_interrupt_scope_bound=True,
        native_request_client_used=True, namespace_host_pid_credit=False,
        network_violations=0, transport=TRANSPORT,
        owned_receipts=owner.receipts, retired_receipts=owner.retirement_receipts)
    atomic_json(directory/'qualification.json', receipt)
    atomic_json(directory/'terminal.json', dict(version=1,
        run_id=owner.run_id, operation='terminal', payload=dict(status='completed')))


def qualify(args):
    from isolation import sandbox_command, write_isolated_config
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='owned-original-native-') as temporary:
        root=Path(temporary)
        corpus, profile, exchange=[root/name for name in ('corpus','profile','exchange')]
        for path in (corpus, profile, exchange, profile/'workspace'):
            path.mkdir(parents=True, exist_ok=True)
        write_isolated_config(profile, model_profile={'supports_vision':False,
            'context_length':258400,'max_output_tokens':4096})
        cli=root/'controlled-cli'
        cli.write_text('#!/usr/bin/python3\n'+'''import json,sys
sys.stdin.read()
reply={'content':'Controlled completion.','complete':True,'tool_calls':[]}
print(json.dumps({'type':'item.completed','item':{'type':'agent_message','text':json.dumps(reply)}}))
print(json.dumps({'type':'turn.completed','usage':{'input_tokens':11,'cached_input_tokens':0,'output_tokens':3}}))
''')
        if args.compression:
            cli.write_text('#!/usr/bin/python3\n'+'''import json,sys
payload=json.loads(sys.stdin.read().split('APP_MODEL_REQUEST:\\n',1)[1])
first=payload['model_request_seq']==1
reply={'content':'Controlled summary.' if payload['request_kind']=='compression' else 'Controlled completion.','complete':not first,'tool_calls':[{'name':'read_file','arguments_json':'{malformed'}] if first else []}
print(json.dumps({'type':'item.completed','item':{'type':'agent_message','text':json.dumps(reply)}}))
print(json.dumps({'type':'turn.completed','usage':{'input_tokens':11,'cached_input_tokens':0,'output_tokens':3}}))
''')
        if args.stop:
            cli.write_text('#!/usr/bin/python3\n'+'''import os,sys,time,pathlib
sys.stdin.read()
pathlib.Path('''+repr(str(exchange/'fixture-child-started'))+''').write_text(str(os.getpid()))
time.sleep(30)
''')
        if args.held_tool:
            code="import os,time; open("+repr(str(profile/'workspace/held-native-tool.started'))+",'w').write(str(os.getpid())); time.sleep(30)"
            cli.write_text('#!/usr/bin/python3\n'+'''import json,sys
sys.stdin.read()
reply={'content':'','complete':False,'tool_calls':[{'name':'execute_code','arguments_json':json.dumps({'code':CODE})}]}
print(json.dumps({'type':'item.completed','item':{'type':'agent_message','text':json.dumps(reply)}}))
print(json.dumps({'type':'turn.completed','usage':{'input_tokens':11,'cached_input_tokens':0,'output_tokens':3}}))
'''.replace('CODE',repr(code)))
        cli.chmod(0o700)
        counterparty=Path(__file__).resolve().parents[1]/'research_reasoner/owned_request_test_counterparty.py'
        driver_command=['/usr/bin/python3',str(counterparty),str(exchange),
            '--cli',str(cli),'--phases','main,compression','--seconds','20']
        if args.delayed_ack: driver_command.append('--hold-first-ack')
        driver=subprocess.Popen(driver_command,
            stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        try:
            command=sandbox_command(args.python,args.upstream,corpus,profile,exchange,
                [str(Path(__file__).resolve()),'--child','--corpus',str(corpus),'--exchange',str(exchange)])
            if args.launch:
                manifest=corpus/'manifest.json'
                manifest.write_text(json.dumps(dict(sources={},search={},model_profile={
                    'supports_vision':False,'context_length':258400,'max_output_tokens':4096},
                    seeded_images=[])))
                prompt=corpus/'prompt.txt';prompt.write_text('Return a controlled completion.')
                command=['/usr/bin/python3',str(Path(__file__).with_name('launch_hermes.py')),
                    '--python',args.python,'--upstream',str(args.upstream),'--manifest',str(manifest),
                    '--prompt-file',str(prompt),'--profile',str(profile),'--exchange',str(exchange),
                    '--run-id','original-native-owned-control','--mode','full-loop','--max-calls','4',
                    '--seconds','6' if args.held_tool else '3' if args.stop else '15','--per-call-seconds','5',
                    '--contained-tools','--reasoner-transport','structured_argument_fields_v6_owned_native_auxiliary',
                    '--reasoner-phases','main,compression']
            if args.stop and not args.launch: command.append('--stop')
            if args.compression: command.append('--compression')
            if args.delayed_ack: command.append('--delayed-ack')
            completed=subprocess.run(command,capture_output=True,timeout=25)
            try:
                output,error=driver.communicate(timeout=3)
            except subprocess.TimeoutExpired:
                driver.terminate()
                output,error=driver.communicate(timeout=3)
            if args.launch and (exchange/'terminal.json').exists():
                terminal=json.loads((exchange/'terminal.json').read_text())
                assert terminal['payload']['owned_reasoner_retired'] is True
                assert completed.returncode==(1 if args.stop or args.held_tool else 0)
                assert terminal['payload']['tool_worker_reaped'] is True
                assert terminal['payload']['tool_broker_thread_retired'] is True
                if args.held_tool:
                    assert (profile/'workspace/held-native-tool.started').exists()
                    tool_receipt=json.loads((exchange/'tool-worker-receipt.json').read_text())
                    assert terminal['payload']['tool_worker_calls_dispatched']==1
                    assert terminal['payload']['tool_worker_completed_calls']==0
                result={'status':'passed','launch_actual_native':True,'held_native_tool_started':args.held_tool,
                    'tool_worker_reaped':True,'tool_broker_thread_retired':True,'native_stop':args.stop,
                    'inference_calls':0,'retired_receipts':terminal['payload']['owned_reasoner_receipts'],
                    'outer_deadline_failure':terminal['payload'].get('failure'),
                    'native_graceful_retirement':terminal['payload'].get('native_graceful_retirement')}
                (exchange/'qualification.json').write_text(json.dumps(result))
            if (completed.returncode and not (args.launch and (args.stop or args.held_tool))) or driver.returncode or not (exchange/'qualification.json').exists():
                args.output.parent.mkdir(parents=True,exist_ok=True)
                args.output.with_suffix('.protected-error.log').write_bytes(completed.stdout+completed.stderr+error+output)
                metadata=exchange/'fixture-compression-metadata.json'
                if metadata.exists(): args.output.with_suffix('.metadata.json').write_bytes(metadata.read_bytes())
                raise RuntimeError('Original native owned preflight failed; protected diagnostic retained')
            receipt=json.loads((exchange/'qualification.json').read_text())
            ledger=(exchange/'reasoner-ledger.json').read_bytes()
            receipt['canonical_ledger_sha256']=hashlib.sha256(ledger).hexdigest()
            receipt['host_direct_child_absent']=all(not Path('/proc',str(row['owned_pid'])).exists()
                for row in receipt['retired_receipts'])
            assert receipt['host_direct_child_absent']
            args.output.write_text(json.dumps(receipt,indent=2))
            for name in ['reasoner-ledger.json']+[path.name for path in exchange.glob('model-*.json')]:
                args.output.with_name(args.output.stem+'-'+name).write_bytes((exchange/name).read_bytes())
        finally:
            if driver.poll() is None:
                driver.terminate()
                try: driver.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    driver.kill();driver.wait()


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--child',action='store_true')
    parser.add_argument('--stop',action='store_true')
    parser.add_argument('--compression',action='store_true')
    parser.add_argument('--launch',action='store_true')
    parser.add_argument('--delayed-ack',action='store_true')
    parser.add_argument('--held-tool',action='store_true')
    parser.add_argument('--python');parser.add_argument('--upstream',type=Path)
    parser.add_argument('--corpus');parser.add_argument('--exchange')
    parser.add_argument('--output',type=Path)
    args=parser.parse_args()
    child(args) if args.child else qualify(args)
