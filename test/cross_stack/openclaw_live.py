# SPDX-License-Identifier: MIT
"""Real Dart client -> hosted local mailbox -> secure connector -> pinned container."""
import json
import os
import shutil
import run as runner

runner.machine_guard()
world = runner.World()
passed = False
try:
    world.relay()
    world.start('witness', [shutil.which('bun'), '--no-env-file', 'test/cross_stack/witness.ts', str(world.root), str(world.witness_port)])
    world.wait('witness', lambda: (world.root / 'witness.json').exists())
    native = {k: os.environ[k] for k in ['HOME', 'USER', 'XDG_RUNTIME_DIR', 'DBUS_SESSION_BUS_ADDRESS'] if k in os.environ}
    world.start('openclaw', [shutil.which('bun'), '--no-env-file', 'test/cross_stack/openclaw_live_service.ts', str(world.root), world.url.replace('https:', 'wss:') + '/e2e/v1', str(world.connector_port), str(world.control_port)], {**world.env, **native})
    world.wait('openclaw', lambda: (world.root / 'openclaw-ready').exists(), seconds=180)
    inputs = {'root': str(world.root), 'relay': world.url, 'control': f'http://127.0.0.1:{world.control_port}'}
    (world.root / 'inputs.json').write_text(json.dumps(inputs))
    env = {**world.env, **{k: os.environ[k] for k in ['HOME', 'LANG', 'LC_ALL', 'FLUTTER_ROOT', 'PUB_CACHE'] if k in os.environ}, 'E2EWIRE_OPENCLAW_INPUTS': str(world.root / 'inputs.json')}
    world.start('dart', [shutil.which('flutter'), 'test', '--no-pub', '--concurrency=2', '--reporter=expanded', 'test/cross_stack/openclaw_live_test.dart'], env)
    if world.children['dart'].wait(timeout=420):
        with world.http.open(inputs['control'] + '/diagnostics', timeout=5) as response:
            print('E2EWIRE diagnostics: ' + json.dumps(json.load(response)), flush=True)
        print((world.root / 'dart.log').read_text(), flush=True)
        raise RuntimeError('openclaw_app_live_failed')
    world.inspect_privacy()
    print((world.root / 'dart.log').read_text(), flush=True)
    passed = True
finally:
    try:
        world.close()
        if (world.root / 'openclaw.log').exists():
            for line in (world.root / 'openclaw.log').read_text().splitlines():
                if line.startswith(('E2EWIRE OpenRouter calls:', 'LIVE cleanup', 'E2EWIRE startup:', 'E2EWIRE cleanup:', 'E2EWIRE control:')):
                    print(line, flush=True)
    finally:
        shutil.rmtree(world.root)

if passed:
    print('E2EWIRE_OPENCLAW PASS: Dart send, bound exec approval, once-only effect, Stop, encrypted media', flush=True)
