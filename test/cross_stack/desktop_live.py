# SPDX-License-Identifier: MIT
"""Loopback-only stock Hermes display bridge through the production live lane."""
import json
import os
from pathlib import Path
import shutil
import tempfile
import run as runner

def run_desktop():
    runner.machine_guard()
    world = runner.World()
    short = Path(tempfile.mkdtemp(prefix='d-', dir=runner.REPO / 'test/cross_stack'))
    try:
        world.relay()
        world.start('witness', [shutil.which('bun'), '--no-env-file', 'test/cross_stack/witness.ts', str(world.root), str(world.witness_port)])
        world.wait('witness', lambda: (world.root / 'witness.json').exists())
        (short / 'h').mkdir(mode=0o700)
        env = {**world.env, 'HERMES_HOME': str(short / 'h'), 'PYTHONPATH': str(runner.HERMES), 'PYTHONUNBUFFERED': '1'}
        world.start('display', [str(runner.PYTHON), str(runner.REPO / 'test/cross_stack/desktop_stock.py'), str(world.root)], env)
        world.wait('display', lambda: (world.root / 'desktop-stock.json').exists())
        world.start('desktop', [shutil.which('bun'), '--no-env-file', 'test/cross_stack/desktop_live_service.ts', str(world.root), world.url.replace('https:', 'wss:') + '/e2e/v1', str(world.connector_port), str(world.control_port)])
        world.wait('desktop', lambda: (world.root / 'desktop-ready').exists())
        inputs = {'root': str(world.root), 'relay': world.url, 'control': f'http://127.0.0.1:{world.control_port}'}
        (world.root / 'inputs.json').write_text(json.dumps(inputs))
        env = {**world.env, **{k: os.environ[k] for k in ['HOME', 'LANG', 'LC_ALL', 'FLUTTER_ROOT', 'PUB_CACHE'] if k in os.environ}, 'E2EWIRE_DESKTOP_INPUTS': str(world.root / 'inputs.json')}
        world.start('dart', [shutil.which('flutter'), 'test', '--no-pub', '--concurrency=2', '--reporter=expanded', 'test/cross_stack/desktop_live_test.dart'], env)
        status = world.children['dart'].wait(timeout=180)
        print((world.root / 'dart.log').read_text(), flush=True)
        if status:
            with world.http.open(inputs['control'] + '/diagnostics', timeout=5) as response:
                print('E2EWIRE_DESKTOP codes: ' + json.dumps(json.load(response)), flush=True)
            for line in (world.root / 'display.log').read_text().splitlines():
                if line.startswith('{"code":'): print(line, flush=True)
            raise RuntimeError('desktop_cross_stack_failed')
        world.inspect_privacy()
        print('E2EWIRE_DESKTOP PASS: stock bridge, connector, volatile mailbox and Dart viewer', flush=True)
        return [{'id': 'DESKTOP_LIVE', 'status': 'passed', 'reason': 'stock_bridge_and_production_dart_viewer_passed'}]
    finally:
        try: world.close()
        finally:
            shutil.rmtree(world.root)
            shutil.rmtree(short)

if __name__ == '__main__':
    run_desktop()
