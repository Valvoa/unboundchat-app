# SPDX-License-Identifier: MIT
"""Opt-in original vision tool-to-model seam qualification; never runs inference.

The contained worker loads pinned original handlers. CaptureExchange stops before
any model response and never invents a graphic answer. This is not agent parity.
"""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from datetime import datetime, timezone

PIN = 'b7200efef01dce2097c3c5556843ff3cd2764789'
IMAGE_SHA = '689f5a0931198e7205b30db778ac27fabe1aeb9605c20a51a734da9b9e9141be'


def sha(data):
    return hashlib.sha256(data).hexdigest()


def authorize_image(candidate, workspace, expected_sha=IMAGE_SHA):
    """Only the exact copied PNG is authorized, without symlink traversal."""
    workspace = Path(workspace).absolute()
    target = Path(candidate)
    if not target.is_absolute():
        target = workspace / target
    if not target.is_relative_to(workspace):
        raise ValueError('image_outside_workspace')
    current = workspace
    for part in target.relative_to(workspace).parts:
        if part in {'', '.', '..'}:
            raise ValueError('noncanonical_image_path')
        current /= part
        if current.is_symlink():
            raise ValueError('image_symlink_denied')
    if target != workspace / 'siemens-sg8-page5.png':
        raise ValueError('image_not_explicitly_allowed')
    data = target.read_bytes()
    if len(data) != 179177 or sha(data) != expected_sha:
        raise ValueError('image_bytes_mismatch')
    return str(target)


def config(profile, vision):
    value = dict(model=dict(default='gpt-6.1-sol', provider='custom',
        base_url='https://evaluation.invalid/v1', supports_vision=vision),
        agent=dict(image_input_mode='auto'), terminal=dict(env='local'),
        compression=dict(enabled=False))
    path = Path(profile) / 'config.yaml'
    path.write_text(json.dumps(value))
    path.chmod(0o600)
    return value


def image_receipts(messages):
    images = []
    for index, message in enumerate(messages):
        content = message.get('content')
        if not isinstance(content, list):
            continue
        for part in content:
            if not isinstance(part, dict) or part.get('type') != 'image_url':
                continue
            url = part['image_url']['url']
            prefix, encoded = url.split(',', 1)
            if prefix != 'data:image/png;base64':
                raise ValueError('unexpected_image_transport')
            data = base64.b64decode(encoded, validate=True)
            images.append(dict(message_index=index, role=message['role'],
                tool_name=message.get('tool_name'), sha256=sha(data), bytes=len(data)))
    return images


def worker(args):
    from isolation import assert_network_namespace, install_socket_guard
    assert_network_namespace()
    violations = []
    install_socket_guard({}, violations)
    from hermes_cli.config import load_config
    from tools.registry import registry
    import tools.vision_tools as vision
    from agent.vision_message_prep import VisionMessagePrepMixin
    from agent.tool_dispatch_helpers import make_tool_result_message
    from original_hermes_bridge import SeamClient

    class QualificationStop(BaseException):
        pass

    auxiliary = []
    async def deny_auxiliary(*unused, **kwargs):
        auxiliary.append('auxiliary_vision_attempt')
        raise QualificationStop('auxiliary_vision_denied')
    vision.vision_analyze_tool = deny_auxiliary
    # Configuration comes from the real original loader, not a patched gate.
    loaded = load_config()
    if loaded.get('model', {}).get('supports_vision') is not True:
        raise ValueError('vision_capability_not_explicit')
    if not vision._should_use_native_vision_fast_path():
        raise ValueError('original_native_fast_path_unavailable')
    workspace = Path(os.environ['TERMINAL_CWD'])
    path = authorize_image(workspace / 'siemens-sg8-page5.png', workspace)
    outside_denied = False
    try:
        authorize_image('/etc/passwd', workspace)
    except ValueError:
        outside_denied = True
    entry = registry.get_entry('vision_analyze')
    if not entry or entry.toolset != 'vision':
        raise ValueError('original_vision_tool_not_registered')
    arguments = dict(image_url=path, question='Inspect the complete source page. Do not infer missing content.')
    import model_tools
    if args.broker:
        from tool_broker import DispatcherProxy
        dispatcher = DispatcherProxy(0)
    else:
        # Observe the actual registry return against the independently read seed;
        # outgoing message bytes alone cannot establish tool provenance.
        from original_vision_proof import authorize_image as authorize_seed, tool_image_receipt
        class LocalDispatcher:
            def __init__(self):
                self.calls = []
            def __call__(self, name, arguments, task_id, *, tool_call_id):
                descriptor = authorize_seed(arguments, workspace, [dict(
                    path=path, virtual_path='/chat/siemens-sg8-page5.png',
                    sha256=IMAGE_SHA, mime_type='image/png', bytes=179177)], True)
                result = registry.dispatch(name, arguments)
                proof = tool_image_receipt(result, descriptor, tool_call_id, 1)
                self.calls.append(dict(name=name, tool_call_id=tool_call_id,
                                       model_image_tool_receipts=[proof]))
                return result
            def trusted_model_image_calls(self):
                return self.calls
        dispatcher = LocalDispatcher()
    model_tools.handle_function_call = dispatcher
    result = dispatcher('vision_analyze', arguments, 'vision-qualification',
                        tool_call_id='qualification-image')
    if not isinstance(result, dict) or not result.get('_multimodal') or not result.get('meta', {}).get('native_vision'):
        raise ValueError('original_tool_did_not_return_native_image')

    class MainMessagePrep(VisionMessagePrepMixin):
        provider = 'custom'
        model = 'gpt-6.1-sol'
        api_mode = 'chat_completions'
        _no_list_tool_content_models = set()
    prep = MainMessagePrep()
    if not prep._model_supports_vision():
        raise ValueError('message_prep_vision_unavailable')
    content = prep._tool_result_content_for_active_model('vision_analyze', result)
    messages = [dict(role='user', content='Inspect the complete supplied primary-source page.'),
        dict(role='assistant', content=None, tool_calls=[dict(id='qualification-image',
            type='function', function=dict(name='vision_analyze', arguments=json.dumps(dict(image_url=path))))]),
        make_tool_result_message('vision_analyze', content, 'qualification-image')]
    messages = prep._prepare_messages_for_non_vision_model(messages)
    captured = []
    class CaptureExchange:
        sequence = 0
        def request(self, outgoing, tools, *, request_kind, max_tokens):
            captured.extend(image_receipts(outgoing))
            raise QualificationStop('capture_complete_before_model_response')
    class NoToolAuthorization:
        vision_enabled = True
        seeded_images = [dict(path=path, virtual_path='/chat/siemens-sg8-page5.png',
            sha256=IMAGE_SHA, mime_type='image/png', bytes=179177)]
        def authorize(self, calls):
            raise QualificationStop('unexpected_model_response')
    client = SeamClient(CaptureExchange(), NoToolAuthorization())
    stopped = False
    try:
        client.create(messages=messages, tools=[registry.get_schema('vision_analyze')],
                      model='gpt-6.1-sol', stream=False)
    except QualificationStop as stop:
        stopped = str(stop) == 'capture_complete_before_model_response'
    if not stopped or len(captured) != 1 or captured[0]['sha256'] != IMAGE_SHA or captured[0]['role'] != 'tool':
        raise ValueError('main_model_image_capture_mismatch')
    broker_negative_receipts = []
    if args.broker:
        def require_refusal(label, negative_args):
            refusal = dispatcher('vision_analyze', negative_args, 'vision-qualification',
                                 tool_call_id='qualification-negative-' + label)
            if not isinstance(refusal, dict) or refusal.get('error') != 'original_vision_seed_scope_denied':
                raise ValueError('Actual broker negative image scope not denied')
            broker_negative_receipts.append(dict(case=label, typed_refusal=refusal['error']))
        for label, negative_args in [
            ('outside', dict(image_url='/etc/passwd')),
            ('remote', dict(image_url='https://example.com/image.png')),
            ('data-url', dict(image_url='data:image/png;base64,AAAA')),
            ('unseeded', dict(image_url=str(workspace / 'unseeded.png'))),
            ('crop', dict(image_url=path, region=[0, 0, 1, 1]))]:
            require_refusal(label, negative_args)
        source = Path(path)
        raw = source.read_bytes()
        try:
            source.write_bytes(raw[:-1] + bytes([raw[-1] ^ 1]))
            require_refusal('source-sha-mismatch', dict(image_url=path))
        finally:
            source.write_bytes(raw)
        sibling = source.with_name('unqualified-alias-target.png')
        source.rename(sibling)
        try:
            source.symlink_to(sibling)
            require_refusal('symlink', dict(image_url=path))
        finally:
            source.unlink(missing_ok=True)
            sibling.rename(source)
        if sha(source.read_bytes()) != IMAGE_SHA:
            raise ValueError('Original image restore failed')

    # A false capability must be refused by this qualification adapter before
    # invoking the original handler, whose legacy branch otherwise uses aux LLM.
    config(Path(os.environ['HERMES_HOME']), False)
    false_config = load_config()
    from agent.image_routing import _lookup_supports_vision
    false_capability = _lookup_supports_vision('custom', 'gpt-6.1-sol', false_config)
    false_held = false_capability is False
    if not false_held:
        raise ValueError('nonvision_false_not_honored')
    if violations or auxiliary or not outside_denied:
        failure = Path(args.output).with_name('containment-failure.json')
        failure.write_text(json.dumps(dict(socket_violations=violations, auxiliary_attempts=auxiliary, outside_workspace_denied=outside_denied, captured_images=captured, inference_calls=0), indent=2))
        failure.chmod(0o600)
        raise ValueError('qualification_containment_failed')
    receipt = dict(version=1, status='passed_zero_inference_transport_only',
        created_utc=datetime.now(timezone.utc).isoformat(), original_commit=PIN,
        actual_original_tool='vision_analyze', original_toolset='vision',
        contained_broker_dispatch=args.broker, broker_negative_receipts=broker_negative_receipts,
        native_fast_path=True, source_path=path, source_sha256=IMAGE_SHA,
        main_model_image_receipts=client.main_model_image_receipts,
        capture_exchange_image_receipts=captured, capture_sentinel_before_response=stopped,
        outside_workspace_denied=outside_denied, nonvision_false_held_before_dispatch=false_held,
        network_namespace_isolated=True, socket_violations=violations,
        auxiliary_attempts=auxiliary, inference_calls=0,
        model_metadata=dict(model='gpt-6.1-sol', supports_vision=True,
                            input_price=None, output_price=None, origin='explicit_offline_own_model_capability'),
        limitations=['controlled handler/message-preparation/client seam only',
                    'no agent tool choice or graphic interpretation',
                    'normal original launcher vision integration not implemented'])
    output = Path(args.output)
    output.write_text(json.dumps(receipt, indent=2) + '\n')
    output.chmod(0o600)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--worker', action='store_true')
    parser.add_argument('--broker', action='store_true')
    parser.add_argument('--upstream', required=True)
    parser.add_argument('--python', required=True)
    parser.add_argument('--image', required=True)
    parser.add_argument('--output', required=True)
    args = parser.parse_args()
    if args.worker:
        worker(args)
        return
    upstream = Path(args.upstream).resolve()
    head = subprocess.check_output(['git', '-C', str(upstream), 'rev-parse', 'HEAD'], text=True).strip()
    if head != PIN:
        raise ValueError('unexpected_original_commit')
    image = Path(args.image).read_bytes()
    if sha(image) != IMAGE_SHA or len(image) != 179177:
        raise ValueError('unexpected_source_image')
    output = Path(args.output).absolute()
    if output.exists():
        raise ValueError('refusing_receipt_overwrite')
    run = output.parent / (output.stem + '-isolated')
    run.mkdir(mode=0o700)
    profile, exchange, fixtures = run / 'profile', run / 'exchange', run / 'fixtures'
    for path in (profile, exchange, fixtures):
        path.mkdir(mode=0o700)
    workspace = profile / 'workspace'
    workspace.mkdir(mode=0o700)
    copied = workspace / 'siemens-sg8-page5.png'
    copied.write_bytes(image)
    copied.chmod(0o600)
    config(profile, True)
    # Fresh isolated metadata cache prevents original provider-profile routing
    # checks from attempting models.dev. This is an explicitly offline fixture,
    # with no invented prices and no assertion of vendor catalogue availability.
    cache = profile / 'models_dev_cache.json'
    cache.write_text(json.dumps({'custom': {'id': 'custom', 'name': 'Own-model offline fixture',
        'models': {'gpt-6.1-sol': {'id': 'gpt-6.1-sol',
            'modalities': {'input': ['text', 'image'], 'output': ['text']}, 'cost': {}}}}}))
    cache.chmod(0o600)
    from isolation import sandbox_command
    contained_output = exchange / 'receipt.json'
    command = sandbox_command(args.python, upstream, fixtures, profile, exchange,
        [str(Path(__file__).resolve()), '--worker', '--upstream', str(upstream),
         '--python', args.python, '--image', str(copied), '--output', str(contained_output)])
    broker = None
    if args.broker:
        from tool_worker_client import OriginalToolWorker
        from tool_broker import ParentToolBroker
        manifest = dict(sources={}, search={}, model_profile=dict(supports_vision=True),
            seeded_images=[dict(path=str(copied), virtual_path='/chat/siemens-sg8-page5.png',
                sha256=IMAGE_SHA, mime_type='image/png', bytes=len(image))])
        tool_worker = OriginalToolWorker(args.python, upstream, fixtures, run / 'tool-profile',
            manifest, workspace=workspace, toolsets=('vision',))
        broker = ParentToolBroker(tool_worker)
        broker.start()
        command.append('--broker')
    try:
        completed = subprocess.run(command, capture_output=True, text=True, timeout=120,
            stdin=broker.child if broker else None)
    finally:
        if broker:
            broker.close()
            broker_receipt = run / 'trusted-tool-broker-receipt.json'
            broker_receipt.write_text(json.dumps(dict(failure=broker.failure, calls=broker.worker.receipts), indent=2))
            broker_receipt.chmod(0o600)
    (run / 'worker.log').write_text(completed.stdout + completed.stderr)
    (run / 'worker.log').chmod(0o600)
    if completed.returncode != 0 or not contained_output.is_file():
        raise RuntimeError('contained qualification failed; inspect protected worker.log')
    receipt = json.loads(contained_output.read_text())
    if broker:
        receipt['trusted_broker_calls'] = broker.worker.receipts
        proofs = [proof for call in broker.worker.receipts for proof in call.get('model_image_tool_receipts', [])]
        if broker.failure or len(proofs) != 1 or proofs[0]['sha256'] != IMAGE_SHA or proofs[0]['tool_call_id'] != 'qualification-image':
            raise ValueError('Trusted broker image binding failed')
    receipt['qualification_driver_sha256'] = sha(Path(__file__).read_bytes())
    receipt['original_source_hashes'] = {name:sha((upstream / name).read_bytes()) for name in [
        'tools/vision_tools.py','tools/image_source.py','agent/image_routing.py',
        'agent/vision_message_prep.py','agent/tool_dispatch_helpers.py']}
    output.write_text(json.dumps(receipt, indent=2) + '\n')
    output.chmod(0o600)
    print(json.dumps(dict(status=receipt['status'], receipt=str(output), inference_calls=0)))


if __name__ == '__main__':
    main()
