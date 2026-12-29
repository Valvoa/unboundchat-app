# SPDX-License-Identifier: MIT
import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import threading
import types
import unittest
from unittest.mock import patch

import hosted
import run as runner


class HostedStartup(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(dir=Path(__file__).parent)).resolve()
        source = self.root / 'source/hermes_cli'
        source.mkdir(parents=True)
        (source / 'main.py').write_text('')
        for name, content in {'relay/node_modules/.bin/wrangler': '',
                              'relay/test/cross-stack/hosted-worker.ts': 'export default {};',
                              'relay/test/cross-stack/hosted-wrangler.jsonc': '{}'}.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content)

    def tearDown(self):
        shutil.rmtree(self.root)

    def launch(self, failures, failed_child='idp', during_case=False, exit_code=1, corrupt_timing=False, pairing=None, deadline_progress=None, collide_connector=False):
        attempts = []

        class LocalWorld(runner.World):
            def __init__(world, parent):
                # Retry allocation must happen after every old child has exited.
                for previous in attempts:
                    self.assertTrue(all(child.poll() is not None for child in previous.spawned_children))
                super().__init__(parent)
                world.commands = {}
                world.spawned_children = []
                attempts.append(world)
                if pairing is not None:
                    (world.root / 'pairing-diagnostics.json').write_text(json.dumps(pairing))

            def start(world, name, command, env=None, cwd=None, capture_stderr=False):
                world.commands[name] = command
                if name == failed_child and len(attempts) <= len(failures):
                    script = f'import sys; sys.stderr.write({failures[len(attempts) - 1]!r}); sys.exit({exit_code})'
                    if corrupt_timing:
                        script = f'import pathlib; pathlib.Path({str(world.root / "setup-timings.json")!r}).write_text("{{"); ' + script
                    if during_case:
                        marker = 'idp-ready' if name == 'idp' else 'witness.json'
                        script = (f'import pathlib,time; root=pathlib.Path({str(world.root)!r}); '
                                  f'(root/{marker!r}).write_text({json.dumps(dict(port=12345) if name == "idp" else dict(url="http://127.0.0.1:12346/"))!r}); '
                                  '\nwhile not (root/"case-started").exists(): time.sleep(.01)\n' + script)
                elif name == 'dart':
                    script = ("import pathlib,time,json; root=pathlib.Path(" + repr(str(world.root)) + "); "
                              "(root/'pair-code').write_text('private-pair-code'); "
                              "\nwhile not (root/'stock-started').exists(): time.sleep(.01)\n"
                              "time.sleep(.2)\n"
                              "(root/'case-started').write_text('ready'); time.sleep(.2)\n"
                              "(root/'hosted-cases.json').write_text(json.dumps([dict(id='H_pair_text',status='passed',"
                              "operationCount=1,effectCount=1,reconnectCount=0,durationMs=1)]))")
                    if deadline_progress is not None:
                        script = script.replace(
                            "(root/'case-started').write_text('ready')",
                            "(root/'hosted-progress.json').write_text(" + repr(json.dumps({'H_pair_text': deadline_progress})) + "); "
                            "(root/'case-started').write_text('ready')")
                else:
                    marker = {'idp': 'idp-ready', 'relay': 'relay-ready', 'witness': 'witness.json',
                              'connector': 'connector-ready', 'stock': 'stock-started'}[name]
                    content = json.dumps(dict(port=12345) if name == 'idp' else dict(url='http://127.0.0.1:12346/')) if name in {'idp', 'witness'} else 'ready'
                    script = f'import pathlib,time; pathlib.Path({str(world.root / marker)!r}).write_text({content!r}); time.sleep(120)'
                    if name == 'stock':
                        script = f'import pathlib,time; pathlib.Path({str(world.root / "stock-ready")!r}).write_text("ready"); ' + script
                if collide_connector and name == 'connector' and len(attempts) == 1:
                    # A real competing listener wins the external-CLI handoff.
                    world.port_reservations.pop('connector_port').close()
                    holder = ('import socket,pathlib,time; s=socket.socket(); '
                              f's.bind(("127.0.0.1", {world.connector_port})); s.listen(); '
                              f'pathlib.Path({str(world.root / "holder-ready")!r}).touch(); time.sleep(120)')
                    super().start('port-holder', [sys.executable, '-c', holder])
                    world.spawned_children.append(world.children['port-holder'])
                    world.wait('port-holder', lambda: (world.root / 'holder-ready').exists(), seconds=5)
                super().start(name, [sys.executable, '-c', script], env, capture_stderr=capture_stderr)
                world.spawned_children.append(world.children[name])

            def health(world, url):
                marker = 'connector-ready' if '/health' in url and '__harness' not in url else 'relay-ready'
                return (world.root / marker).exists()

        base = types.SimpleNamespace(REPO=self.root, World=LocalWorld, machine_guard=lambda: None)
        args = types.SimpleNamespace(cases='H_pair_text', hosted_serial=False, out=self.root / 'report', seed=6021)
        output = io.StringIO()
        clock = types.SimpleNamespace(
            time=hosted.time.time, sleep=hosted.time.sleep,
            monotonic=lambda: original_monotonic() + (466 if deadline_progress is not None and
                any((world.root / 'case-started').exists() for world in attempts) else 0))
        original_monotonic = hosted.time.monotonic
        with patch.object(hosted, 'stock_paths', return_value=(self.root / 'source', Path(sys.executable))), \
                patch.object(hosted, 'time', clock), \
                patch('workspace.prepare', return_value=self.root), \
                patch.dict(os.environ, {'CROSS_STACK_KEEP_PRIVATE': '0'}), contextlib.redirect_stdout(output):
            status = hosted.run_hosted(base, args)
        result = json.loads((args.out / 'result.json').read_text())
        self.assertTrue(all(not world.root.exists() for world in attempts))
        return status, result, output.getvalue(), attempts

    def test_child_exit_survives_private_cleanup_in_report_and_printed_tail(self):
        secret = 'fake-secret-that-must-never-escape'
        status, result, output, _ = self.launch([
            f'Authorization: Bearer {secret}\napi_key={secret}\nerror: manual_cli_failed\n'])
        self.assertEqual(status, 1)
        diagnostic = result['childDiagnostics'][0]
        self.assertEqual(diagnostic['child'], 'idp')
        self.assertEqual(diagnostic['exitCode'], 1)
        self.assertIn('manual_cli_failed', json.dumps(diagnostic['tail']))
        self.assertIn('[REDACTED]', json.dumps(diagnostic['tail']))
        self.assertIn('HOSTED CHILD ', output)
        self.assertNotIn(secret, json.dumps(result) + output)

    def test_failure_report_and_case_diagnostics_survive_reused_checkout_cleanup(self):
        destination = self.root / 'failures'
        pairing = {'state': 'timedOut', 'elapsedMs': 20001,
                   'operations': {'select': {'timedOut': 1, 'inFlight': 0}}}
        secret = 'private-pairing-payload-sentinel'
        with patch.dict(os.environ, {'HERMES_STOCK_FAILURE_ROOT': str(destination)}):
            status, result, output, _ = self.launch([secret + '\nmanual_cli_failed\n'], pairing=pairing)
        self.assertEqual(status, 1)
        self.assertEqual(result['worldSetup'][0]['pairing'], pairing)
        self.assertIn('"qualification": "hosted_failure_retention", "retained": true', output)
        shutil.rmtree(self.root / 'report')
        artifact, = destination.iterdir()
        self.assertEqual(artifact.stat().st_mode & 0o777, 0o700)
        self.assertEqual({path.name for path in artifact.iterdir()}, {'result.json'})
        report = artifact / 'result.json'
        self.assertEqual(report.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(report.read_text()), result)
        self.assertNotIn(secret, report.read_text())

    def test_success_does_not_create_persistent_failure_evidence(self):
        destination = self.root / 'failures'
        with patch.dict(os.environ, {'HERMES_STOCK_FAILURE_ROOT': str(destination)}):
            status, _, output, _ = self.launch([])
        self.assertEqual(status, 0)
        self.assertFalse(destination.exists())
        self.assertNotIn('hosted_failure_retention', output)

    def test_refused_failure_destination_preserves_original_failure(self):
        destination = self.root / 'failures'
        destination.mkdir(mode=0o755)
        destination.chmod(0o755)
        with patch.dict(os.environ, {'HERMES_STOCK_FAILURE_ROOT': str(destination)}):
            status, result, output, _ = self.launch(['manual_cli_failed\n'])
        self.assertEqual(status, 1)
        self.assertEqual(result['failure'], 'idp_exited')
        self.assertIn('"retained": false, "failureCategory": "ValueError"', output)
        self.assertEqual(list(destination.iterdir()), [])

    def test_dart_compile_exit_keeps_stage_time_and_stderr_after_cleanup(self):
        status, result, output, worlds = self.launch([
            '/private/source.dart:12:3: Error: private compiler detail\n'], failed_child='dart')
        self.assertEqual(status, 1)
        summary = result['dartEarlyExit']
        self.assertEqual(summary['stage'], 'compile')
        self.assertEqual(summary['firstErrorType'], 'Error')
        self.assertEqual(summary['exitCode'], 1)
        self.assertGreater(summary['elapsedMs'], 0)
        self.assertIn('compilation_failed', summary['codes'])
        self.assertIn('compilation_failed', str(summary['stderrTail']))
        self.assertIn('HOSTED DART EARLY EXIT ', output)
        self.assertNotIn('/private/source.dart', json.dumps(result) + output)
        self.assertTrue(all(row['code'] == 'case_not_completed' for row in result['cases']))
        self.assertIn('--no-pub', worlds[0].commands['dart'])
        self.assertEqual(result['cases'][0]['progress'][0]['phase'], 'not_started')

    def test_unfinished_case_retains_last_step_and_elapsed_without_payload(self):
        world = types.SimpleNamespace(root=self.root, cases=['H_readd_qa205'], variant=None)
        row = {'phase': 'reenrollment_owner_match', 'elapsedMs': 160123,
               'phaseMs': {'revoke': 205}, 'payload': 'private-content-sentinel'}
        (self.root / 'hosted-progress.json').write_text(json.dumps({'H_readd_qa205': row}))
        rows = hosted.unfinished_receipts(['H_readd_qa205'], [], [world])
        self.assertEqual(rows[0]['code'], 'case_not_completed')
        progress, = rows[0]['progress']
        self.assertEqual(progress['phase'], row['phase'])
        self.assertEqual(progress['elapsedMs'], 160123)
        self.assertEqual(progress['phaseMs'], {'revoke': 205})
        self.assertGreaterEqual(progress['sinceProgressMs'], 0)
        self.assertNotIn('private-content-sentinel', json.dumps(rows))
        self.assertEqual(hosted.unfinished_receipts(['H_readd_qa205'], rows, [world]), [])

    def test_deadline_report_keeps_progress_after_owned_world_cleanup(self):
        progress = {'phase': 'paired_text', 'elapsedMs': 1200, 'phaseMs': {'started': 10}}
        status, result, output, _ = self.launch([], deadline_progress=progress)
        self.assertEqual(status, 1)
        self.assertEqual(result['failure'], 'hosted_timeout_unknown')
        self.assertEqual(result['failureType'], 'TimeoutError')
        row, = result['cases']
        self.assertEqual(row['status'], 'unknown')
        saved, = row['progress']
        self.assertEqual(saved['phase'], 'paired_text')
        self.assertEqual(saved['elapsedMs'], 1200)
        self.assertEqual(saved['phaseMs'], {'started': 10})
        self.assertIn('"phase": "paired_text"', output)

    def test_address_in_use_child_exit_reallocates_and_retries_once(self):
        status, result, output, attempts = self.launch(['error: address already in use\n'])
        self.assertEqual(status, 0)
        self.assertEqual(len(attempts), 2)
        self.assertNotEqual(attempts[0].relay_port, attempts[1].relay_port)
        self.assertEqual([row['code'] for row in result['startupRetries']], ['startup_address_in_use_retry'])
        self.assertIn('startup_address_in_use_retry', output)
        self.assertEqual(result['childDiagnostics'][0]['exitCode'], 1)

    def test_relay_retry_rebuilds_all_worlds_and_flutter_consumes_final_inputs(self):
        selected = ['H_pair_text', 'H_reconnect']
        worlds = {1: [], 2: []}
        generation = 0
        connected = set()
        original_attempt = hosted.run_attempt
        lock = threading.Lock()

        def run_attempt(*args):
            nonlocal generation
            generation = args[-1]
            if generation == 2:
                self.assertTrue(all(child.poll() is not None for world in worlds[1]
                                    for child in world.spawned))
            return original_attempt(*args)

        class LocalWorld(runner.World):
            def __init__(world, parent):
                super().__init__(parent)
                world.generation = generation
                world.spawned = []
                os.mkfifo(world.root / 'cohort-connected')
                with lock:
                    worlds[generation].append(world)

            def start(world, name, command, env=None, cwd=None, capture_stderr=False):
                prefix = f'import pathlib,json,signal,os; root=pathlib.Path({str(world.root)!r}); '
                if name == 'relay' and world.generation == 1 and world.cases == [selected[0]]:
                    # Old receipts/state must never qualify any part of attempt 2.
                    script = prefix + (
                        '(root/"app-state").write_text("old"); '
                        '(root/"hosted-cases.json").write_text(json.dumps(['
                        'dict(id="H_pair_text",status="failed",observedAttempt=1)])); '
                        'raise SystemExit("EADDRINUSE")')
                elif name == 'dart':
                    # Consume exactly the manifest/environment the real Flutter
                    # owner receives, rather than looking up the latest World.
                    script = prefix + '''
configuration=json.loads(pathlib.Path(os.environ['CROSS_STACK_INPUTS']).read_text())
for inputs in configuration['worlds']:
    root=pathlib.Path(inputs['root'])
    assert not (root/'hosted-cases.json').exists()
    assert not (root/'app-state').exists()
    (root/'app-state').write_text('new')
    (root/'pair-code').touch()
with (pathlib.Path(configuration['root'])/'cohort-connected').open() as ready:
    assert ready.read() == 'ready'
for inputs in configuration['worlds']:
    root=pathlib.Path(inputs['root'])
    assert (root/'stock-ready').exists()
    (root/'hosted-cases.json').write_text(json.dumps([
        dict(id=case,status='passed',operationCount=1,effectCount=1,
             reconnectCount=0,durationMs=1,observedAttempt=2,
             observedRoot=str(root),observedRelay=inputs['relay'],
             observedControl=inputs['control']) for case in inputs['cases']]))
'''
                else:
                    marker = {'idp': 'idp-ready', 'relay': 'relay-ready',
                              'witness': 'witness.json', 'connector': 'connector-ready',
                              'stock': 'stock-ready'}[name]
                    content = json.dumps({'port': 12345} if name == 'idp' else
                                         {'url': 'http://127.0.0.1:12346/'})
                    script = prefix + f'(root/{marker!r}).write_text({content!r}); signal.pause()'
                super().start(name, [sys.executable, '-c', script], env, capture_stderr=capture_stderr)
                world.spawned.append(world.children[name])

            def wait(world, name, predicate, seconds=45):
                super().wait(name, predicate, seconds)
                if name == 'stock':
                    with lock:
                        connected.add(world.root)
                        if len(connected) == len(selected):
                            with (worlds[generation][0].root / 'cohort-connected').open('w') as ready:
                                ready.write('ready')

            def health(world, url):
                return (world.root / ('relay-ready' if '__harness' in url else 'connector-ready')).exists()

        base = types.SimpleNamespace(REPO=self.root, World=LocalWorld, machine_guard=lambda: None)
        args = types.SimpleNamespace(cases=','.join(selected), hosted_serial=False,
                                     out=self.root / 'report', seed=6021)
        with patch.object(hosted, 'run_attempt', side_effect=run_attempt), \
                patch.object(hosted, 'stock_paths', return_value=(self.root / 'source', Path(sys.executable))), \
                patch('workspace.prepare', return_value=self.root), \
                patch.dict(os.environ, {'CROSS_STACK_KEEP_PRIVATE': '0'}), \
                contextlib.redirect_stdout(io.StringIO()):
            status = hosted.run_hosted(base, args)
        result = json.loads((args.out / 'result.json').read_text())
        self.assertEqual(status, 0, result)
        self.assertEqual(result['attempts'], 2)
        self.assertEqual(result['startupRetries'][0]['child'], 'relay')
        self.assertEqual(result['startupRetries'][0]['stage'], 'child_startup')
        self.assertEqual(result['cleanupErrors'], [])
        self.assertEqual(len(worlds[1]), 2)
        self.assertEqual(len(worlds[2]), 2)
        ports = lambda group: {getattr(world, attribute) for world in group for attribute in
                               ['relay_port', 'inspector_port', 'connector_port', 'control_port']}
        self.assertTrue(ports(worlds[1]).isdisjoint(ports(worlds[2])))
        final = {case: world for world in worlds[2] for case in world.cases}
        self.assertCountEqual([row['id'] for row in result['cases']], selected)
        for row in result['cases']:
            world = final[row['id']]
            self.assertEqual(row['observedAttempt'], 2)
            self.assertEqual(row['observedRoot'], str(world.root))
            self.assertEqual(row['observedRelay'], world.url)
            self.assertEqual(row['observedControl'], f'http://127.0.0.1:{world.control_port}')
        self.assertTrue(all(not world.root.exists() for group in worlds.values() for world in group))

    def test_dart_early_exit_summary_survives_a_successful_collision_retry(self):
        status, result, output, _ = self.launch(['SocketException: EADDRINUSE\n'], failed_child='dart')
        self.assertEqual(status, 0)
        self.assertIsNone(result['dartEarlyExit'])
        self.assertEqual(len(result['dartEarlyExits']), 1)
        self.assertEqual(result['dartEarlyExits'][0]['attempt'], 1)
        self.assertEqual(result['dartEarlyExits'][0]['firstErrorType'], 'SocketException')
        self.assertIn('HOSTED DART EARLY EXIT ', output)

    def test_corrupt_timing_receipt_does_not_erase_child_diagnostics_or_skip_cleanup(self):
        status, result, output, _ = self.launch(['error: manual_cli_failed\n'], corrupt_timing=True)
        self.assertEqual(status, 1)
        self.assertIn('setup_timing_read_JSONDecodeError', result['cleanupErrors'])
        self.assertEqual(result['childDiagnostics'][0]['exitCode'], 1)
        self.assertIn('manual_cli_failed', output)

    def test_second_bind_failure_is_reported_without_a_third_attempt(self):
        status, result, _, attempts = self.launch(['code: "EADDRINUSE"\n'] * 2)
        self.assertEqual(status, 1)
        self.assertEqual(len(attempts), 2)
        self.assertEqual(len(result['startupRetries']), 1)
        self.assertEqual(len([row for row in result['childDiagnostics'] if row['child'] == 'idp']), 2)

    def test_bind_cause_before_the_last_twenty_lines_still_triggers_retry(self):
        status, result, _, attempts = self.launch(['code: "EADDRINUSE"\n' + 'private trace\n' * 25])
        self.assertEqual(status, 0)
        self.assertEqual(len(attempts), 2)
        self.assertIn('address_in_use', result['childDiagnostics'][0]['codes'])
        self.assertEqual(len(result['childDiagnostics'][0]['tail']), 20)

    def test_connector_collision_after_pairing_restarts_with_fresh_authority(self):
        status, result, _, attempts = self.launch(['code: "EADDRINUSE"\n'], failed_child='connector')
        self.assertEqual(status, 0)
        self.assertEqual(len(attempts), 2)
        self.assertEqual(result['startupRetries'][0]['child'], 'connector')
        self.assertNotEqual(attempts[0].root, attempts[1].root)
        self.assertNotEqual(attempts[0].control_port, attempts[1].control_port)

    def test_live_holder_is_reaped_before_retry_uses_fresh_ports(self):
        status, result, output, attempts = self.launch([], collide_connector=True)
        self.assertEqual(status, 0)
        self.assertEqual(len(attempts), 2)
        configured = ['relay_port', 'inspector_port', 'connector_port', 'control_port']
        old = {getattr(attempts[0], key) for key in configured}
        fresh = {getattr(attempts[1], key) for key in configured}
        self.assertTrue(old.isdisjoint(fresh))
        self.assertEqual(result['startupRetries'][0]['child'], 'connector')
        self.assertEqual(result['cleanupErrors'], [])
        self.assertEqual(result['startupRetries'][0]['stage'], 'port_preflight')
        self.assertEqual(result['startupRetries'][0]['endpoint'], 'connector_port')
        self.assertEqual(result['startupRetries'][0]['port'], attempts[0].connector_port)
        self.assertIn('startup_address_in_use_retry', output)

    def test_allocated_ports_reach_all_hosted_listener_commands(self):
        status, result, _, worlds = self.launch([])
        self.assertEqual(status, 0)
        self.assertIsNone(result['dartEarlyExit'])
        self.assertEqual(result['dartEarlyExits'], [])
        world = worlds[0]
        for name, attribute in [('idp', 'idp_port'), ('witness', 'witness_port')]:
            self.assertEqual(world.commands[name][-1], '0')
            self.assertGreater(getattr(world, attribute), 0)
        relay = world.commands['relay']
        self.assertEqual(relay[relay.index('--port') + 1], str(world.relay_port))
        self.assertEqual(relay[relay.index('--inspector-port') + 1], str(world.inspector_port))
        self.assertEqual(world.commands['connector'][-2:], [str(world.connector_port), str(world.control_port)])
        self.assertEqual(world.env['CROSS_STACK_CONTROL_PORT'], str(world.control_port))

    def test_dependencies_exiting_during_a_case_are_not_hidden_by_flutter_success(self):
        for child in ['idp', 'witness']:
            with self.subTest(child=child):
                status, result, output, _ = self.launch(['Permission denied\n'], failed_child=child,
                                                       during_case=True, exit_code=0)
                self.assertEqual(status, 1)
                self.assertEqual(result['failure'], child + '_exited')
                diagnostic = next(row for row in result['childDiagnostics'] if row['child'] == child)
                self.assertEqual(diagnostic['exitCode'], 0)
                self.assertIn('permission_denied', str(diagnostic['tail']))
                self.assertIn('permission_denied', output)
                self.assertEqual(result['startupRetries'], [])


if __name__ == '__main__':
    unittest.main()
