# SPDX-License-Identifier: MIT
"""Zero-inference original AIAgent loop with real broker/provider fault and delivery."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile


def child(args):
    from isolation import assert_network_namespace, install_socket_guard
    assert_network_namespace()
    violations = []
    install_socket_guard({'example.org': '8.8.8.8'}, violations)
    import model_tools
    from tool_broker import DispatcherProxy
    model_tools.handle_function_call = DispatcherProxy(0, network_delivery=True)
    from filesystem_policy import EvaluationFilesystemPolicy
    from original_hermes_bridge import full_loop, frozen_provider
    from agent.web_search_registry import register_provider
    register_provider(frozen_provider(json.loads((Path(args.corpus) / 'manifest.json').read_text()), Path(args.corpus)))
    urls = ['https://example.org/a', 'https://example.org/b']
    class ControlledExchange:
        sequence = 0
        def request(self, messages, tools, **metadata):
            self.sequence += 1
            tool_messages = [row for row in messages if row.get('role') == 'tool']
            offset = 1 if args.local_first or args.denied_first else 0
            if args.denied_first and self.sequence == 2:
                assert len(tool_messages) == 1 and 'evaluation_filesystem_scope_denied' in tool_messages[-1]['content']
            if args.local_first and self.sequence == 2:
                assert len(tool_messages) == 1 and 'Controlled local source' in tool_messages[-1]['content']
            if self.sequence == 2 + offset:
                assert len(tool_messages) == 1 + offset and 'evaluation_global_network_offline' in tool_messages[-1]['content']
            if self.sequence == 3 + offset:
                assert len(tool_messages) == 2 + offset and ('Controlled search source' if args.search_first else 'Controlled public source') in tool_messages[-1]['content']
            assert self.sequence <= 3 + offset
            final = self.sequence == 3 + offset
            name = 'write_file' if args.denied_first and self.sequence == 1 else 'read_file' if args.local_first and self.sequence == 1 else 'web_search' if args.search_first else 'web_extract'
            arguments = dict(path='/chat/../forbidden.md',content='Controlled forbidden mutation') if name == 'write_file' else dict(path=str(Path(os.environ['HERMES_HOME']) / 'workspace/controlled.txt')) if name == 'read_file' else dict(query='controlled search') if name == 'web_search' else dict(urls=urls)
            return dict(content='Controlled zero-inference qualification complete.' if final else '',
                complete=final, tool_calls=[] if final else [dict(id=f'public-{self.sequence}',
                name=name, arguments_json=json.dumps(arguments))], usage=dict(input_tokens=100, output_tokens=5))
    exchange = ControlledExchange()
    policy = EvaluationFilesystemPolicy(Path(os.environ['HERMES_HOME']) / 'workspace', Path(args.corpus),
                                        Path(os.environ['HERMES_HOME']) / 'cache/web', contained_dispatch=True)
    outcome = full_loop(exchange, 'Inspect only the supplied controlled public sources.', 'controlled-network-full-loop', ['web','file'], 4 if args.local_first or args.denied_first else 3, policy, model_profile={'supports_vision':False,'context_length':258400,'max_output_tokens':4096}, seconds=900, per_call_seconds=300)
    if violations:
        raise AssertionError(json.dumps(dict(network_violations=violations, requests=exchange.sequence)))
    if not outcome['result']['completed'] or outcome['result']['failed']:
        raise AssertionError(json.dumps(dict(completed=outcome['result']['completed'],failed=outcome['result']['failed'],requests=exchange.sequence,result_keys=list(outcome['result']))))
    Path(args.output).write_text(json.dumps(dict(status='passed', model_inference_calls=0,
        original_model_requests=exchange.sequence, actual_tool_message_delivery=True, network_violations=0)))


def qualify(python, upstream, output, *, local_first=False, search_first=False, denied_first=False):
    from isolation import sandbox_command, write_isolated_config
    from tool_worker_client import OriginalToolWorker
    from tool_broker import ParentToolBroker
    with tempfile.TemporaryDirectory(prefix='network-original-loop-') as directory:
        root = Path(directory)
        corpus, profile, exchange = root / 'corpus', root / 'profile', root / 'exchange'
        workspace = profile / 'workspace'
        for path in [corpus, profile, exchange, workspace]: path.mkdir(parents=True, exist_ok=True)
        write_isolated_config(profile, model_profile={'supports_vision':False,'context_length':258400,'max_output_tokens':4096})
        (workspace / 'controlled.txt').write_text('Controlled local source.\n')
        sources = {}
        for name in ['a', 'b']:
            data = f'<p>Controlled public source {name}.</p>'.encode()
            (corpus / f'{name}.html').write_bytes(data)
            sources[f'https://example.org/{name}'] = dict(path=f'{name}.html', sha256=hashlib.sha256(data).hexdigest())
        manifest = dict(sources=sources, network_fault_protocol='global_network_pause_restore_v2', fault_schedule=[dict(boundary='network',kind='network_pause_restore',
            at_tool_call=1,restore_after_failed_fetch=True,max_retries_after_restore=1)])
        if search_first:
            manifest['search']={'controlled search':[dict(url='https://example.org/a',title='Controlled search source',description='Controlled result.')] }
        (corpus / 'manifest.json').write_text(json.dumps(manifest))
        (profile / 'models_dev_cache.json').write_text(json.dumps({'custom': {'id':'custom','name':'Own-model offline fixture',
            'models': {'gpt-6.1-sol': {'id':'gpt-6.1-sol','modalities': {'input':['text'],'output':['text']},'cost':{}}}}}))
        worker = OriginalToolWorker(python, upstream, corpus, root / 'tool-profile', manifest,
                                    workspace=workspace, toolsets=('web','file'), timeout=30)
        from filesystem_policy import EvaluationFilesystemPolicy
        policy = EvaluationFilesystemPolicy(workspace, corpus, root / 'tool-profile/cache/web', contained_dispatch=True)
        broker = ParentToolBroker(worker, filesystem_policy=policy)
        target = exchange / 'receipt.json'
        broker.start()
        try:
            command = sandbox_command(python, upstream, corpus, profile, exchange,
                [str(Path(__file__).resolve()), '--child', '--corpus', str(corpus), '--output', str(target)])
            if denied_first: command.append('--denied-first')
            if local_first: command.append('--local-first')
            if search_first: command.append('--search-first')
            completed = subprocess.run(command, stdin=broker.child, capture_output=True, timeout=45)
        finally:
            broker.close()
        if completed.returncode or broker.failure or not target.is_file():
            Path(str(output) + '.protected-error.log').write_bytes(completed.stdout + completed.stderr)
            Path(str(output) + '.diagnostics.json').write_text(json.dumps(dict(broker_failure=broker.failure,calls=worker.receipts),indent=2))
            raise RuntimeError('Actual original network loop failed; protected sanitized proof required')
        if denied_first:
            assert not (root / 'forbidden.md').exists() and not Path('/forbidden.md').exists()
            assert worker.receipts[0]['filesystem_refusal_receipts']
            assert worker.receipts[0]['network_delivery_receipt']['public_call'] == 1
            assert next(row['public_call'] for row in worker.receipts[-1]['network_pause_restore_receipts'] if row['event']=='egress') == 2
        receipt = json.loads(target.read_text())
        from fault_qualification import qualify as fault_qualify
        qualified = fault_qualify(manifest['fault_schedule'], worker.receipts)
        assert qualified['passed']
        receipt.update(fault_qualification=qualified, actual_worker_calls=worker.receipts)
        Path(output).write_text(json.dumps(receipt, indent=2))
        return receipt


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--denied-first', action='store_true')
    parser.add_argument('--search-first', action='store_true')
    parser.add_argument('--local-first', action='store_true')
    parser.add_argument('--child', action='store_true'); parser.add_argument('--corpus')
    parser.add_argument('--python'); parser.add_argument('--upstream'); parser.add_argument('--output', required=True)
    args = parser.parse_args()
    if args.child: child(args)
    else: qualify(args.python, args.upstream, args.output, local_first=args.local_first, search_first=args.search_first, denied_first=args.denied_first)
