# SPDX-License-Identifier: MIT
"""Add real fault scenarios to the existing cross-stack world and result file."""
import json
import os
import re
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import threading
import time
from http.server import ThreadingHTTPServer
from faults.control import ControlHandler

from faults.proxy import FaultProxy

HERE = Path(__file__).parent
CASES = json.loads((HERE / 'cases.json').read_text())
BASE_IDS = ['happy_pair_sas', 'happy_text', 'happy_prompt', 'happy_media', 'two_conversations'] + [f'M{i:02d}' for i in range(1, 10)] + ['F_connector_kill', 'F_relay_restart', 'F_app_offline', 'F_disk_full', 'F_clock_skew']


def select_cases(value):
    manifest = json.loads((HERE.parents[1] / 'fixtures/hermes_e2e_hardening/cases.json').read_text())
    required = {c['id'] for c in manifest['cases'] if c['owner'] == 'harness'}
    available = {c['id'] for c in CASES}
    if not required <= available:
        raise ValueError('harness_manifest_case_missing')
    selected = set(value.split(',')) if value else available
    from runtime import APP_IDS
    if not selected <= available | set(BASE_IDS) | set(APP_IDS):
        raise ValueError('unknown_case_filter')
    return [c for c in CASES if c['id'] in selected]


def run_faults(runner, seed, selected, full_gateway, receipts):
    if not selected:
        return
    world = runner.World()
    proxies = {}
    server = None
    try:
        world.relay()
        if any(c.get('operation') in ('family', 'clock') for c in selected):
            runner.machine_guard()
            security = subprocess.run([shutil.which('bun'), '--no-env-file', 'test', '--concurrency=2', 'test/cross_stack/faults/security.test.ts'], cwd=runner.REPO, env={**world.env, 'CROSS_STACK_FAULT_ROOT': str(world.root), 'CROSS_STACK_FAULT_RELAY': world.url}, capture_output=True, text=True, timeout=90)
            print('CROSS_STACK SECURITY ' + ('PASS' if security.returncode == 0 else 'FAIL') + ': family and independent-clock probes', flush=True)
            if security.returncode:
                print('CROSS_STACK SECURITY CODES: ' + ','.join(re.findall(r'error: ([a-z_]{1,64})\b', security.stderr)), flush=True)
                raise RuntimeError('security_scenarios_failed')
        for name, upstream, tls in [('app', world.relay_port, True), ('connector', world.relay_port, True), ('hermes', world.connector_port, False)]:
            proxies[name] = FaultProxy(upstream, seed + len(proxies), world.root / 'tls.crt' if tls else None, world.root / 'tls.key' if tls else None)
        # Each link owns its loopback origin and uses the real mailbox auth.
        world.mailbox_url = f'https://127.0.0.1:{proxies["connector"].port}'
        world.start('witness', [shutil.which('bun'), '--no-env-file', 'test/cross_stack/witness.ts', str(world.root), str(world.witness_port)])
        world.wait('witness', lambda: (world.root / 'witness.json').exists())
        world.connector()
        stock_env = {**world.env, 'PYTHONPATH': str(runner.HERMES), 'PYTHONUNBUFFERED': '1', 'CROSS_STACK_FULL_GATEWAY': '1' if full_gateway else '0', 'CROSS_STACK_FAULTS': '1'}

        def start_stock():
            (world.root / 'stock-ready').unlink(missing_ok=True)
            world.start('stock', [str(runner.PYTHON), str(runner.REPO / 'test/cross_stack/stock.py'), str(world.root), str(proxies['hermes'].port)], stock_env)
            world.wait('stock', lambda: (world.root / 'stock-ready').exists())
        start_stock()
        by_id = {c['id']: c for c in selected}

        class Control(ControlHandler):
            def do_POST(self):
                try:
                    body = self.read_json()
                    case = by_id[body['id']]
                    if self.path == '/arm':
                        if 'process' in case:
                            if case['point'] == 'mid_stream':
                                (world.root / 'model-arm').write_text(json.dumps({'actionId': body['actionId']}))
                            else:
                                proxies['hermes'].arm('hold', 'up', 'inbound_ack' if case['point'] == 'before_ack' else 'reply', identity=body['actionId'], marker=body['marker'])
                        else:
                            proxies[case['link']].arm(case['mode'], seconds=case.get('seconds'))
                        result = {'armed': True}
                    elif self.path == '/restart':
                        end = time.monotonic() + 25
                        while time.monotonic() < end:
                            hit = (world.root / 'model-held').exists() if case['point'] == 'mid_stream' else proxies['hermes'].status()['hits'] > 0
                            if hit:
                                break
                            time.sleep(.025)
                        else:
                            raise TimeoutError('named_boundary_not_reached_unknown')
                        name = case['process']
                        victim = world.children[name]
                        world.stop(name, hard=True)
                        if victim.returncode != -signal.SIGKILL:
                            raise RuntimeError('owned_process_not_killed_at_boundary')
                        if name == 'connector':
                            proxies['hermes'].clear(disconnect=True)
                            world.connector()
                        elif name == 'relay':
                            world.relay()
                            proxies['hermes'].clear()
                        else:
                            proxies['hermes'].clear(disconnect=True)
                            (world.root / 'model-arm').unlink(missing_ok=True)
                            start_stock()
                        (world.root / 'model-arm').unlink(missing_ok=True)
                        (world.root / 'model-held').unlink(missing_ok=True)
                        result = {'restarted': name, 'signal': 'SIGKILL', 'boundary': case['point'], 'exitCode': victim.returncode}
                    elif self.path == '/clear':
                        if os.environ.get('CROSS_STACK_BREAK_RECOVERY') == case['id']:
                            # Preserve the original attack and its hit evidence;
                            # only sabotage repair after the expected refusal.
                            result = {key: proxy.status() for key, proxy in proxies.items()}
                            proxies[case['link']].arm('drop', repeat=True)
                        else:
                            result = {key: proxy.clear() for key, proxy in proxies.items()}
                    elif self.path == '/case':
                        world.inspect_privacy()
                        effects = json.loads((world.root / 'effects.json').read_text())
                        if any(n > 1 for n in effects['counts'].values()) or any(n > 1 for n in effects['tools'].values()):
                            raise AssertionError('duplicate_test_effect')
                        if proxies['hermes'].status()['maxInboundCopies'] > 1:
                            raise AssertionError('unknown_dispatch_automatically_retried')
                        if any(proxy.status()['errors'] for proxy in proxies.values()):
                            raise AssertionError('proxy_internal_error')
                        receipt = {'id': case['id'], 'status': body['status'], 'reason': body['reason'], 'invariants': body['invariants'], 'privacyCanaries': 'clear', 'mailboxPlaintext': 'absent', 'stockMessages': len(effects['counts']), 'toolEffects': len(effects['tools']), 'acceptedCount': body['acceptedCount'], 'actionStates': body['actionStates'], 'faultEvidence': {key: proxy.status() for key, proxy in proxies.items()}}
                        if receipt['status'] == 'known_failure':
                            receipt['skip'] = receipt['reason']
                        if 'process' in case:
                            receipt.update(process=case['process'], point=case['point'], signal='SIGKILL', processExitCode=-signal.SIGKILL)
                        receipts.append(receipt)
                        print(f"CROSS_STACK CASE {receipt['status'].upper()} {case['id']}: {receipt['reason']}", flush=True)
                        result = {'recorded': True}
                    else:
                        self.send_error(404)
                        return
                    self.json_response(200, result)
                except (OSError, ValueError, KeyError, AssertionError, RuntimeError, TimeoutError) as error:
                    safe = str(error) if re.fullmatch(r'[a-z_]{1,80}', str(error)) else 'details_redacted'
                    print(f'CROSS_STACK CONTROL ERROR: {self.path} {type(error).__name__} {safe}', flush=True)
                    self.json_response(503, {'code': 'fault_control_unknown', 'errorType': type(error).__name__})
        server = ThreadingHTTPServer(('127.0.0.1', 0), Control)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        inputs = {'root': str(world.root), 'relay': f'https://127.0.0.1:{proxies["app"].port}', 'appProxy': f'wss://127.0.0.1:{proxies["app"].port}/e2e/v1', 'control': f'http://127.0.0.1:{world.control_port}', 'supervisor': f'http://127.0.0.1:{server.server_port}', 'cases': selected, 'seed': seed, 'fullGateway': full_gateway}
        (world.root / 'fault-inputs.json').write_text(json.dumps(inputs))
        flutter_env = {**world.env, **{key: os.environ[key] for key in ['HOME', 'LANG', 'LC_ALL', 'FLUTTER_ROOT', 'PUB_CACHE', 'JAVA_HOME', 'ANDROID_HOME', 'ANDROID_SDK_ROOT'] if key in os.environ}, 'CROSS_STACK_INPUTS': str(world.root / 'fault-inputs.json')}
        runner.machine_guard()
        world.children['fault-dart'] = subprocess.Popen([shutil.which('flutter'), 'test', '--no-pub', '--concurrency=2', '--reporter=expanded', 'test/cross_stack/faults/live_fault_test.dart'], cwd=runner.REPO, env=flutter_env, start_new_session=True)
        try:
            status = world.children['fault-dart'].wait(timeout=600)
        except subprocess.TimeoutExpired:
            world.stop('fault-dart', hard=True)
            raise TimeoutError('fault_scenarios_unknown')
        if status:
            raise RuntimeError('fault_scenarios_failed')
    finally:
        # Keep case-level failures, even if the test process died before reporting.
        recorded = {c['id'] for c in receipts}
        receipts.extend({'id': c['id'], 'status': 'skip', 'reason': 'not_reached_or_timeout_UNKNOWN'} for c in selected if c['id'] not in recorded)
        original = sys.exc_info()[1]
        errors = []
        operations = ([server.shutdown, server.server_close] if server else []) + [proxy.close for proxy in proxies.values()] + [world.close, world.inspect_privacy]
        for operation in operations:
            try:
                operation()
            except Exception as error:
                errors.append(error)
        try:
            shutil.rmtree(world.root)
        except OSError as error:
            errors.append(error)
        if errors:
            print('CROSS_STACK FAULT CLEANUP ERROR: ' + ','.join(type(error).__name__ for error in errors), flush=True)
            if original is None:
                raise ExceptionGroup('fault_cleanup_failed', errors)
