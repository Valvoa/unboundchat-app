# SPDX-License-Identifier: MIT
"""Process-isolated r7 add qualification against the localhost hosted stack."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import time

import hosted
from diagnostics import child_output
from ports import available
from workspace import prepare
from r7_timeline import Timeline

OWNER_BOUNDARIES = ('creation', 'publication', 'stored', 'ready', 'approval', 'plan', 'commit')
JOINER_BOUNDARIES = ('intent', 'selected', 'context', 'chain', 'proof', 'commit', 'install')
BOUNDARIES = tuple('owner_' + b for b in OWNER_BOUNDARIES) + tuple('joiner_' + b for b in JOINER_BOUNDARIES)
IDS = [f'R{i:02d}' for i in range(1, 15)] + [f'X{i:02d}' for i in range(1, 6)]
EXPANDED = [f'{case}_{boundary}' if boundary else case for case in IDS for boundary in (
    tuple('owner_' + b for b in OWNER_BOUNDARIES) if case == 'R05' else
    tuple('joiner_' + b for b in JOINER_BOUNDARIES) if case == 'R06' else
    BOUNDARIES if case in {'R07', 'R13'} else ('',))]
GUARD = 'while pgrep -f "quality_gate[.]dart (nightly|premerge|release)|tool/release[.]dart|tool/affected_checks[.]dart" >/dev/null; do sleep 60; done'


def write_json(path, value):
    path = Path(path)
    temporary = path.with_name(path.name + '.new')
    temporary.write_text(json.dumps(value))
    temporary.replace(path)


def read_json(path, default=None):
    path = Path(path)
    return json.loads(path.read_text()) if path.exists() else default


class Refused(Exception):
    """A named, content-free failed invariant, never a transport success."""


class Actor:
    def __init__(self, campaign, role, enabled, *, resume=False):
        self.campaign, self.role, self.enabled = campaign, role, enabled
        self.root = campaign.world.root / ('actor-' + role)
        self.root.mkdir(exist_ok=True)
        self.storage = campaign.world.root if role == 'owner' else self.root
        self.sequence = 0
        self.inputs = {
            'root': str(campaign.world.root), 'storageRoot': str(self.storage),
            'actorRoot': str(self.root), 'actorRole': 'owner' if role == 'owner' else 'joiner',
            'identity': 'hosted-fixture-0' if role == 'owner' else 'r7-' + role,
            'relay': campaign.world.url, 'control': campaign.control,
            'cases': [campaign.case], 'bootstrap': role == 'owner' and not resume,
            'resume': resume, 'binding': campaign.binding,
        }
        self.input_path = self.root / 'inputs.json'
        write_json(self.input_path, self.inputs)

    def start(self):
        c = self.campaign
        workspace = getattr(self, 'workspace', c.workspaces[self.enabled])
        self.workspace = workspace
        self.ready_path = self.root / 'ready.json'
        self.ready_path.unlink(missing_ok=True)
        self.root.joinpath('state.json').unlink(missing_ok=True)
        env = {**c.world.env, **{key: os.environ[key] for key in
            ['HOME', 'LANG', 'LC_ALL', 'FLUTTER_ROOT', 'PUB_CACHE'] if key in os.environ},
            'CROSS_STACK_INPUTS': str(self.input_path)}
        subprocess.run(['bash', '-c', GUARD], check=True)
        c.world.start('app-' + self.role, [shutil.which('flutter'), 'test', '--no-pub',
            '--concurrency=2', '--reporter=expanded',
            '--dart-define=UNBOUND_TRUSTED_ADD_AUTO_ENABLED=' + str(self.enabled).lower(),
            'test/unit/services/e2e/cross_stack/add_matrix_test.dart'], env,
            cwd=workspace, capture_stderr=True)

    def ready(self):
        self.campaign.wait(lambda: self.ready_path.exists(), 'actor_start_unknown', 180)
        ready = read_json(self.ready_path)
        if ready['flag'] is not self.enabled:
            raise Refused('build_switch_mismatch')
        return ready

    def state(self):
        return read_json(self.root / 'state.json', {})

    def begin(self, operation, **fields):
        self.sequence += 1
        identifier = f'{time.monotonic_ns()}-{self.sequence:04d}'
        write_json(self.root / (identifier + '.command.json'),
                   {'id': identifier, 'operation': operation, **fields})
        return identifier

    def result(self, identifier, seconds=65):
        path = self.root / (identifier + '.response.json')
        self.campaign.wait(lambda: path.exists(), 'actor_action_unknown', seconds)
        result = read_json(path)
        if result['ok'] is not True:
            self.campaign.evidence['actorFailure'] = {
                key: result[key] for key in ('errorType', 'locations') if key in result}
            raise Refused('actor_action_failed')
        return result

    def command(self, operation, **fields):
        return self.result(self.begin(operation, **fields))

    def arm(self, boundary):
        for name in ('reached.json', 'release'):
            self.root.joinpath(name).unlink(missing_ok=True)
        write_json(self.root / 'arm.json', {'boundary': boundary})

    def release(self):
        self.root.joinpath('release').touch()

    def restart(self):
        self.campaign.world.stop('app-' + self.role, hard=True)
        # No witness helper is needed: a killed VM loses every monotonic witness.
        self.inputs.update(bootstrap=False, resume=True, binding=self.campaign.binding)
        write_json(self.input_path, self.inputs)
        self.release()
        self.start()
        self.ready()


class Campaign:
    def __init__(self, base, case, parent, scratch, deadline):
        self.base, self.case, self.deadline = base, case, deadline
        self.world = base.World(parent)
        self.world.shutdown_seconds = 1
        self.control = f'http://127.0.0.1:{self.world.control_port}'
        self.binding = 'gw-matrix-unassigned'
        self.started = time.monotonic()
        self.phase_ms, self.evidence, self.actors = {}, {}, []
        self.workspaces = {}
        self.scratch = scratch
        self.observed_events = {}
        self.timeline = Timeline(self.world.root)

    def mark(self, phase):
        self.phase_ms[phase] = round((time.monotonic() - self.started) * 1000)
        write_json(self.world.root / 'hosted-progress.json', {self.case: {
            'phase': phase, 'elapsedMs': self.phase_ms[phase], 'phaseMs': self.phase_ms}})

    def observe(self):
        if hasattr(self, 'timeline'):
            self.timeline.observe()
        for actor in self.actors:
            for event in read_json(actor.root / 'events.json', []):
                self.observed_events.setdefault(actor.role + '_' + event['boundary'], time.monotonic())
            state = actor.state()
            if state.get('phase') in ('added', 'addedBeforeCancel'):
                self.observed_events.setdefault(actor.role + '_ui', time.monotonic())

    def wait(self, predicate, code, seconds=60):
        end = min(self.deadline, time.monotonic() + seconds)
        while True:
            self.observe()
            if predicate():
                return
            if time.monotonic() >= end:
                raise Refused(code)
            for name, process in self.world.children.items():
                if process.poll() is not None:
                    self.evidence['childFailure'] = {'child': name,
                        'exitCode': process.returncode, 'stdout': child_output(self.world.root / (name + '.log')),
                        'stderr': child_output(self.world.root / (name + '.stderr.log'))}
                    raise Refused('child_exited')
            time.sleep(.02)

    def json(self, url):
        with self.world.http.open(url, timeout=10) as response:
            return json.load(response)

    def list(self):
        return self.json(self.control + '/list')['body']

    def members(self, expected):
        self.wait(lambda: len(self.list()['devices']) == expected, 'membership_count')
        members = self.list()['devices']
        if len({row['id'] for row in members}) != expected:
            raise Refused('duplicate_membership')
        self.evidence['membershipCount'] = expected
        return members

    def setup(self):
        self.mark('setup')
        base, w = self.base, self.world
        source, python = hosted.stock_paths()
        if not python.is_file() or not (source / 'hermes_cli/main.py').is_file():
            raise Refused('stock_prerequisite_missing')
        if not (base.REPO / 'relay/node_modules/.bin/wrangler').is_file():
            raise Refused('installed_wrangler_missing')
        # Each build mode owns its cache. No compiler output or source is shared
        # with the repository gate or an app using another compile-time flag.
        required = {True, False} if self.case.startswith(('X02', 'X03', 'X04')) else {True}
        for flag in required:
            destination = self.scratch / ('flutter-r7-on' if flag else 'flutter-r7-off')
            workspace = prepare(base.REPO, destination)
            target = workspace / 'test/unit/services/e2e/cross_stack'
            for file in (base.REPO / 'test/unit/services/e2e/cross_stack').glob('add_matrix*.dart'):
                shutil.copyfile(file, target / file.name)
            (workspace / 'test/cross_stack').mkdir(exist_ok=True)
            shutil.copyfile(base.REPO / 'test/cross_stack/r7_actor.dart', workspace / 'test/cross_stack/r7_actor.dart')
            self.workspaces[flag] = workspace
        # Two simultaneous Flutter processes must not write the same compiler
        # cache, even when their build flags agree.
        for flag, workspace in list(self.workspaces.items()):
            destination = self.scratch / ('flutter-r7-joiner-on' if flag else 'flutter-r7-joiner-off')
            if not destination.exists():
                shutil.copytree(workspace, destination)
                prepare(base.REPO, destination)
            else:
                prepare(base.REPO, destination)
                target = destination / 'test/unit/services/e2e/cross_stack'
                for file in (base.REPO / 'test/unit/services/e2e/cross_stack').glob('add_matrix*.dart'):
                    shutil.copyfile(file, target / file.name)
                (destination / 'test/cross_stack').mkdir(exist_ok=True)
                shutil.copyfile(base.REPO / 'test/cross_stack/r7_actor.dart', destination / 'test/cross_stack/r7_actor.dart')
        w.env.update({'NODE_EXTRA_CA_CERTS': str(w.root / 'tls.crt'), 'PYTHONPATH': str(source),
                      'PYTHONUNBUFFERED': '1', 'CROSS_STACK_ROOT': str(w.root),
                      'UNBOUND_TRUSTED_ADD_AUTO_ENABLED': 'false' if self.case.startswith('X01') else 'true'})
        binary = w.root / 'bin'
        binary.mkdir()
        shim = binary / 'hermes'
        shim.write_text(f'#!{python}\nimport os, runpy, sys\nlog = open({str(w.root / "enroll.log")!r}, "a")\nos.dup2(log.fileno(), 1)\nos.dup2(log.fileno(), 2)\nsys.path.insert(0, {str(base.REPO / "test/cross_stack")!r})\nrunpy.run_module("hosted_enroll", run_name="__main__")\n')
        shim.chmod(0o700)
        w.env['PATH'] = str(binary) + os.pathsep + w.env['PATH']
        w.start('idp', [shutil.which('bun'), '--no-env-file', 'test/cross_stack/hosted_idp.ts', str(w.root), str(w.idp_port)])
        self.wait(lambda: (w.root / 'idp-ready').exists(), 'idp_start_unknown', 45)
        fixture = w.root / 'relay-fixture'
        fixture.mkdir()
        worker = (base.REPO / 'test/cross_stack/r7_worker.ts').read_text()
        worker = worker.replace('../../relay/test/cross-stack/hosted-worker',
                                str(base.REPO / 'relay/test/cross-stack/hosted-worker'))
        (fixture / 'hosted-worker.ts').write_text(worker)
        self.relay_config = json.loads((base.REPO / 'relay/test/cross-stack/hosted-wrangler.jsonc').read_text())
        self.relay_config['vars'].update(TRUSTED_ADD_CODE_ENABLED='true', TRUSTED_ADD_AUTO_ENABLED='true')
        write_json(fixture / 'wrangler.jsonc', self.relay_config)
        self.start_relay()
        w.start('witness', [shutil.which('bun'), '--no-env-file', 'test/cross_stack/witness.ts', str(w.root), str(w.witness_port)])
        self.wait(lambda: (w.root / 'witness.json').exists(), 'witness_start_unknown', 45)
        owner_flag = not self.case.startswith('X03')
        self.owner = Actor(self, 'owner', owner_flag)
        self.actors.append(self.owner)
        self.owner.start()
        self.wait(lambda: (w.root / 'pair-code').exists(), 'bootstrap_pairing_unknown', 180)
        w.start('connector', [shutil.which('bun'), '--no-env-file', 'connector/test/cross-stack/hosted-service.ts',
                            str(w.root), str(w.connector_port), str(w.control_port)])
        self.wait(lambda: self.health(self.control + '/health'), 'connector_start_unknown', 60)
        w.start('stock', [str(python), '-B', str(base.REPO / 'test/cross_stack/hosted_stock.py'), str(w.root)], w.env)
        self.wait(lambda: (w.root / 'stock-ready').exists(), 'stock_start_unknown', 60)
        self.binding = self.owner.ready()['binding']
        self.joiner = self.add_joiner('joiner', not self.case.startswith(('X02', 'X04')))
        self.evidence['switches'] = {'relay': True, 'connector': not self.case.startswith('X01'),
            'ownerApp': owner_flag, 'joinerApp': self.joiner.enabled}
        self.evidence['oldSimulation'] = 'compile_or_environment_switch_off' if self.case.startswith('X') else None
        if self.case == 'X01':
            from origin_connector import export, OfflineExportUnavailable
            try:
                exported = export(base.REPO, self.world.root / 'origin-master-connector')
                self.evidence['originMasterConnector'] = {'status': 'source_available', **exported}
            except OfflineExportUnavailable as error:
                self.evidence['originMasterConnector'] = {'status': 'not_run', 'reason': str(error)}
        metrics = self.json(self.world.url + '/__harness/metrics')['endpoints']
        self.initial_reconnects = sum(max(0, row['connects'] - 1) for row in metrics.values())
        self.mark('warm')

    def health(self, url):
        try:
            return self.json(url).get('instance') == self.world.instance or self.json(url).get('ok') is True
        except (OSError, ValueError):
            return False

    def start_relay(self, *, retiring=False):
        w, base = self.world, self.base
        if retiring:
            # Wrangler children can retain listeners after their leader exits.
            self.wait(lambda: all(available(port) for port in
                                  (w.relay_port, w.inspector_port)),
                      'relay_restart_listener_busy', 10)
        w.start('relay', [str(base.REPO / 'relay/node_modules/.bin/wrangler'), 'dev', '--config',
            str(w.root / 'relay-fixture/wrangler.jsonc'), '--local', '--var', f'HARNESS_INSTANCE:{w.instance}',
            '--var', f'SUPABASE_URL:http://127.0.0.1:{w.idp_port}', '--inspector-port', str(w.inspector_port),
            '--persist-to', str(w.root / 'relay-state'), '--ip', '127.0.0.1', '--port', str(w.relay_port),
            '--local-protocol', 'https', '--https-key-path', str(w.root / 'tls.key'),
            '--https-cert-path', str(w.root / 'tls.crt'), '--env-file', '/dev/null'])
        self.wait(lambda: self.health(w.url + '/__harness/health'), 'relay_start_unknown', 45)

    def add_joiner(self, role, enabled=True):
        actor = Actor(self, role, enabled)
        # The owner build and joiner build always use distinct cache directories.
        original = self.workspaces[enabled]
        self.workspaces[enabled] = self.scratch / ('flutter-r7-joiner-on' if enabled else 'flutter-r7-joiner-off')
        try:
            actor.start()
        finally:
            self.workspaces[enabled] = original
        self.actors.append(actor)
        actor.ready()
        return actor

    def offer(self, fresh=False):
        self.mark('offer')
        self.owner.begin('new' if fresh else 'start')
        self.wait(lambda: self.owner.state().get('phase') == 'showingCode', 'owner_offer_unavailable')
        code = self.owner.command('code')['code']
        if not code:
            raise Refused('empty_code')
        return code

    def submit(self, code, qr=False, actor=None):
        actor = actor or self.joiner
        self.mark('scan' if qr else 'submit')
        self.submitted = time.monotonic()
        actor.begin('submit', code=code, qr=qr)

    def added(self, sas=False, actor=None, seconds=60):
        actor = actor or self.joiner
        if sas:
            self.wait(lambda: actor.state().get('phase') == 'comparing', 'joiner_sas_unavailable')
            actor.command('presented')
            sas_b = actor.command('sas')['sas']
            if not sas_b:
                raise Refused('empty_sas')
            actor.begin('match')
            self.wait(lambda: self.owner.state().get('phase') == 'comparing', 'owner_sas_unavailable')
            sas_a = self.owner.command('sas')['sas']
            if sas_a != sas_b:
                raise Refused('sas_mismatch')
            self.owner.begin('match')
            self.evidence['r6SasCompared'] = True
        self.wait(lambda: all(a.state().get('phase') == 'added' for a in (self.owner, actor)),
                  'both_added_unknown', seconds)
        if not sas:
            for a in (self.owner, actor):
                state = a.state()
                if not state['automatic'] or any(t['hasSas'] for t in state['transitions']):
                    raise Refused('automatic_flow_presented_sas')
        self.mark('both_added')

    def chats(self, actor=None):
        for a in (self.owner, actor or self.joiner):
            result = a.command('chat', binding=self.binding)
            self.evidence['chatReplies'] = self.evidence.get('chatReplies', 0) + result['chatReplies']

    def endpoint(self, actor=None):
        endpoint = self.owner.command('enrolled_endpoint').get('endpoint')
        # Lists are canonical/sorted; position does not identify the new peer.
        # The owner projection already verified this exact enrollment receipt.
        if endpoint is None or not any(d['id'] == endpoint for d in self.list()['devices']):
            raise Refused('enrolled_endpoint_missing')
        return endpoint

    def revoke(self, local=False):
        self.mark('local_remove' if local else 'owner_revoke')
        if local:
            self.joiner.command('remove', binding=self.binding)
        else:
            self.owner.command('revoke', endpoint=self.endpoint())
        self.members(1)

    def honest(self, allow_added=True, seconds=60):
        def terminal():
            return all(a.state().get('terminal') for a in (self.owner, self.joiner))
        self.wait(terminal, 'fault_terminal_unknown', seconds)
        a, b = self.owner.state(), self.joiner.state()
        if a['outcome'] != b['outcome']:
            raise Refused('fault_outcome_disagreement')
        if a['outcome'] == 'confirmed':
            if not allow_added:
                raise Refused('cancel_granted_authority')
            self.members(2)
        elif a['outcome'] == 'refused':
            self.members(1)
        else:
            raise Refused('unknown_is_not_terminal')

    def boundary_case(self, base, side, boundary):
        target = self.owner if side == 'owner' else self.joiner
        target.arm(boundary)
        # Arm before the first durable write, not after observing a racing state.
        self.owner.begin('start')
        self.wait(lambda: target.root.joinpath('reached.json').exists() or
                  self.owner.state().get('phase') == 'showingCode', 'boundary_offer_unknown')
        code = None
        if not target.root.joinpath('reached.json').exists():
            code = self.owner.command('code')['code']
            self.submit(code)
        self.wait(lambda: target.root.joinpath('reached.json').exists(), 'durable_boundary_not_reached')
        self.evidence['boundary'] = {'side': side, **read_json(target.root / 'reached.json')}
        self.mark('fault_' + side + '_' + boundary)
        if base in ('R05', 'R06'):
            self.evidence['restartScope'] = 'SIGKILL_app_OS_process_same_protected_storage_and_database'
            target.restart()
        elif base == 'R07':
            self.world.stop('connector', hard=True)
            source = self.world.root / 'connector-restart.ts'
            source.write_text(hosted.connector_restart_source(self.base.REPO))
            self.world.start('connector', [shutil.which('bun'), '--no-env-file', str(source),
                str(self.world.root), str(self.world.connector_port), str(self.world.control_port)])
            self.wait(lambda: self.health(self.control + '/health'), 'connector_restart_unknown', 45)
            target.release()
        else:
            connector = self.list()['connector']['id']
            before = self.json(self.world.url + '/__harness/cut?appsExcept=' + connector)['before']
            if not before:
                raise Refused('socket_cut_no_established_app')
            target.release()
            self.wait(lambda: all(self.json(self.world.url + '/__harness/metrics')['endpoints'][key]['cuts'] > count
                                  for key, count in before.items()), 'socket_cut_not_observed')
            self.evidence['socketCutObserved'] = bool(before)
            self.evidence['socketCutEndpointCount'] = len(before)
        if code is None:
            if base in ('R05', 'R06'):
                # No code was ever displayed. Only the owner's saved work may
                # reconcile; an untouched joiner remains on its entry page.
                self.wait(lambda: self.owner.state().get('terminal'),
                          'restart_owner_terminal_unknown', 130)
                if self.owner.state().get('outcome') != 'refused':
                    raise Refused('restart_created_authority')
                self.members(1)
                return
            self.wait(lambda: self.owner.state().get('phase') == 'showingCode', 'post_fault_code_unavailable')
            code = self.owner.command('code')['code']
            self.submit(code)
        self.honest(seconds=130 if base in ('R05', 'R06') else 60)

    def add_racer(self):
        # Compile and warm the third identity before starting the 120-second
        # code lifetime. A cold Flutter VM is setup, not part of the race.
        source = self.workspaces[True]
        third = self.scratch / 'flutter-r7-racer'
        if third.exists():
            shutil.rmtree(third)
        shutil.copytree(source, third)
        prepare(self.base.REPO, third)
        original = self.workspaces[True]
        self.workspaces[True] = third
        try:
            racer = Actor(self, 'racer', True)
            self.actors.append(racer)
            racer.start()
        finally:
            self.workspaces[True] = original
        racer.ready()
        return racer

    def scenario(self):
        base, *suffix = self.case.split('_')
        a, b = self.owner, self.joiner
        if base in ('R05', 'R06', 'R07', 'R13'):
            self.boundary_case(base, suffix[0], suffix[1])
            return
        if base == 'R14':
            self.evidence['injectedLatencyMsPerRequest'] = 2000
            self.json(self.world.url + '/__harness/matrix?latencyMs=2000')
        if base in ('R08', 'R09'):
            target = a if base == 'R08' else b
            gate = b
            gate.arm('selected')
            code = self.offer()
            self.submit(code)
            self.wait(lambda: gate.root.joinpath('reached.json').exists(), 'cancel_boundary_not_reached')
            target.begin('cancel')
            gate.release()
            self.honest(allow_added=False)
            return
        if base == 'X05':
            b.arm('proof')
        if base == 'R11':
            racer = self.add_racer()
        code = self.offer()
        if base == 'R10':
            journal = a.command('snapshot')['journal']
            remaining = journal['expires'] / 1000 - time.time()
            self.evidence['realExpiryWaitMs'] = round(max(0, remaining) * 1000)
            self.mark('real_120s_expiry')
            # Real elapsed time, no clock injection. Submit after the signed expiry.
            self.wait(lambda: time.time() > journal['expires'] / 1000 + 1,
                      'expiry_wait_unknown', 125)
        if base == 'R11':
            self.submit(code)
            self.submit(code, actor=racer)
            self.wait(lambda: all(x.state().get('terminal') for x in (b, racer)), 'race_refusal_unknown')
            outcomes = [x.state()['outcome'] for x in (b, racer)]
            self.evidence['raceOutcomes'] = outcomes
            if sorted(outcomes) != ['confirmed', 'refused']:
                raise Refused('race_not_exactly_one_winner')
            self.members(2)
            return
        self.submit(code, qr=base == 'R02')
        if base == 'R10':
            self.wait(lambda: b.state().get('terminal'), 'expired_code_refusal_unknown')
            if b.state()['outcome'] != 'refused':
                raise Refused('expired_code_accepted')
            self.members(1)
            return
        if base == 'X05':
            self.wait(lambda: b.root.joinpath('reached.json').exists(), 'rollback_saved_work_unavailable')
            self.world.stop('relay', hard=True)
            self.relay_config['vars']['TRUSTED_ADD_AUTO_ENABLED'] = 'false'
            write_json(self.world.root / 'relay-fixture/wrangler.jsonc', self.relay_config)
            self.start_relay(retiring=True)
            self.evidence['switches']['relayAfterReconnect'] = False
            b.release()
            self.honest(seconds=130)
            # A new public discovery cannot advertise authority after rollback.
            try:
                self.json(self.world.url + '/e2e/v7/add-auto/availability')
            except OSError:
                self.evidence['newAuthorityDisabled'] = True
            else:
                raise Refused('rollback_advertises_creation')
            return
        if base == 'R14':
            self.honest()
            self.evidence['slowOutcome'] = a.state()['outcome']
            self.mark('honest_outcome')
            if a.state()['outcome'] == 'confirmed':
                self.chats()
            return
        self.added(sas=base.startswith('X'))
        self.members(2)
        if base in ('R01', 'R02'):
            self.observe()
            timing = {key: round((value - self.submitted) * 1000) for key, value in
                self.observed_events.items() if key in ('joiner_selected', 'joiner_context', 'joiner_chain',
                    'joiner_proof', 'owner_approval', 'owner_plan', 'owner_commit', 'joiner_commit', 'owner_ui', 'joiner_ui')}
            self.evidence['addTimings'] = {'phaseObservationMs': timing,
                'submitToBothUisMs': round((max(self.observed_events['owner_ui'], self.observed_events['joiner_ui']) - self.submitted) * 1000),
                'targetMs': 5000, 'toleranceMs': 500, 'clock': 'python_monotonic_observation_upper_bound'}
            if self.evidence['addTimings']['submitToBothUisMs'] > 5500:
                raise Refused('submit_latency_target')
        self.chats()
        if base in ('R03', 'R04'):
            self.revoke(local=base == 'R04')
            b.command('new')
            code = self.offer(fresh=True)
            self.submit(code)
            self.added()
            self.members(2)
            self.chats()
        if base == 'R12':
            # Start an independent identity after consumption; never resume B.
            original = self.workspaces[True]
            third = self.scratch / 'flutter-r7-racer'
            if third.exists(): shutil.rmtree(third)
            shutil.copytree(original, third)
            prepare(self.base.REPO, third)
            self.workspaces[True] = third
            second = Actor(self, 'redeemer', True)
            self.actors.append(second)
            second.start()
            self.workspaces[True] = original
            second.ready()
            self.submit(code, actor=second)
            self.wait(lambda: second.state().get('terminal'), 'consumed_code_refusal_unknown')
            if second.state()['outcome'] != 'refused':
                raise Refused('consumed_code_accepted')
            self.members(2)
        if base == 'X04':
            self.evidence['oldSurvivors'] = 1
            # Existing old B stays connected during a fresh add of C.
            a.command('new')
            original = self.workspaces[True]
            third = self.scratch / 'flutter-r7-new-joiner'
            if third.exists(): shutil.rmtree(third)
            shutil.copytree(original, third)
            prepare(self.base.REPO, third)
            self.workspaces[True] = third
            new = Actor(self, 'newjoiner', True)
            self.actors.append(new)
            new.start()
            self.workspaces[True] = original
            new.ready()
            self.wait(lambda: a.state().get('phase') == 'showingCode', 'survivor_offer_unknown')
            code = a.command('code')['code']
            self.submit(code, actor=new)
            self.added(sas=True, actor=new)
            self.members(3)
            self.chats(actor=new)

    def finish(self, violation):
        snapshots = {}
        for actor in self.actors:
            state = actor.state()
            snapshots[actor.role] = {key: state[key] for key in (
                'phase', 'outcome', 'terminal', 'automatic', 'hasSas', 'localRejectionDurable',
                'flag', 'transitions') if key in state}
            # Snapshot requests may block behind the deliberately held write.
            actor.release()
            try:
                snapshots[actor.role]['journal'] = actor.result(actor.begin('snapshot'), seconds=5).get('journal')
            except Refused:
                snapshots[actor.role]['journalUnavailable'] = True
        diagnostics = []
        for actor in self.actors:
            try:
                diagnostics.append(actor.result(actor.begin('diagnostics'), seconds=3))
            except Refused:
                diagnostics.append(read_json(actor.root / 'diagnostics.json', {}))
        for actor in self.actors:
            actor.begin('stop')
        self.evidence['actors'] = snapshots
        self.evidence['observations'] = list(self.observed_events)
        self.evidence['productionCodes'] = sorted({code for diagnostic in diagnostics for code in
            diagnostic.get('codes', [])})
        # Include allowlisted per-process structured outcome fields even when a
        # command callback was spawned outside the logger sink's original zone.
        import re
        for actor in self.actors:
            path = self.world.root / ('app-' + actor.role + '.log')
            if path.exists():
                self.evidence['productionCodes'] = sorted(set(self.evidence['productionCodes']) |
                    set(re.findall(r'errorCode=([a-z][a-z0-9_]{0,63})(?:\s|$)', path.read_text())))
        self.evidence['contentLeak'] = any(diagnostic.get('contentLeak') for diagnostic in diagnostics)
        if self.evidence['contentLeak']:
            violation = violation or 'content_in_app_logs'
        try:
            self.evidence['connectorCodes'] = sorted(set(self.json(self.control + '/diagnostics')['codes']))
        except (OSError, ValueError, KeyError):
            self.evidence['connectorDiagnosticsUnavailable'] = True
        try:
            self.evidence['httpObservations'] = self.json(self.world.url + '/__harness/r7-trace')['observations']
        except (OSError, ValueError, KeyError):
            self.evidence['httpObservationsUnavailable'] = True
        import re
        relay_log = self.world.root / 'relay.log'
        self.evidence['relayCodes'] = []
        if relay_log.exists():
            self.evidence['relayCodes'] = sorted(set(re.findall(
                r'"errorCode":"([a-z][a-z0-9_]{0,63})"', relay_log.read_text())))
        if hasattr(self, 'submitted'):
            if hasattr(self, 'timeline'):
                self.evidence['timeline'] = self.timeline.receipt(self.submitted)
            phases = {key: round((value - self.submitted) * 1000) for key, value in
                      self.observed_events.items() if value >= self.submitted}
            # A re-add has a later submit but retains first-operation events.
            # Missing current-operation timestamps cannot qualify its latency.
            both = all(key in phases for key in ('owner_ui', 'joiner_ui'))
            self.evidence.setdefault('addTimings', {
                'phaseObservationMs': phases, 'bothUisObserved': both,
                'submitToBothUisMs': max(phases['owner_ui'], phases['joiner_ui']) if both else None,
                'observationLowerBoundMs': round((time.monotonic() - self.submitted) * 1000),
                'targetMs': 5000 if self.case in ('R01', 'R02') else None,
                'toleranceMs': 500, 'clock': 'python_monotonic_observation_upper_bound'})
        try:
            self.world.inspect_privacy()
            self.evidence['privacyScanPassed'] = True
        except RuntimeError:
            self.evidence['privacyScanPassed'] = False
            violation = violation or 'hosted_plaintext_canary_leaked'
        operation_count = reconnect_count = None
        try:
            operation_count = len(self.json(self.control + '/state')['inbox'])
            metrics = self.json(self.world.url + '/__harness/metrics')['endpoints']
            reconnect_count = sum(max(0, row['connects'] - 1) for row in metrics.values()) - getattr(self, 'initial_reconnects', 0)
        except (OSError, ValueError, KeyError):
            self.evidence['countsUnavailable'] = True
        self.mark('finished')
        return {'id': self.case, 'status': 'failed' if violation else 'passed',
                'durationMs': round((time.monotonic() - self.started) * 1000),
                'phaseMs': self.phase_ms, 'violations': [{'invariant': 'r7', 'code': violation}] if violation else [],
                'expectedRed': self.case == 'X03',
                'outcomeBoundMs': 130000 if self.case.startswith(('R05', 'R06', 'X05')) else 60000,
                'operationCount': operation_count,
                'effectCount': self.evidence.get('chatReplies', 0), 'reconnectCount': reconnect_count,
                **self.evidence}


def run_attempt(base, args, selected, parent, scratch, started, deadline, attempt):
    if len(selected) != 1:
        raise ValueError('r7_world_must_be_isolated')
    c = Campaign(base, selected[0], parent, scratch, deadline)
    violation, cleanup = None, []
    try:
        c.setup()
        c.scenario()
        c.world.inspect_privacy()
        c.evidence['privacyScanPassed'] = True
    except Refused as error:
        violation = str(error)
    except Exception as error:
        violation = 'harness_' + type(error).__name__
    try:
        receipt = c.finish(violation)
    finally:
        groups = {process.pid for process in c.world.children.values()}
        c.world.close()
        survivors = hosted.owned_survivors(groups)
        if survivors:
            cleanup.append('owned_children_left_after_shutdown')
            for pid in survivors:
                try: os.kill(pid, 9)
                except ProcessLookupError: continue
    # Raw state, bearer command files and logs never become public receipts.
    if os.environ.get('CROSS_STACK_KEEP_PRIVATE') != '1':
        shutil.rmtree(c.world.root)
    passed = receipt['status'] == 'passed' and not cleanup
    result = {'mode': 'hosted-r7', 'status': 'PASS' if passed else 'FAIL',
              'wallSeconds': round(time.monotonic() - started, 3), 'cases': [receipt],
              'cleanupErrors': cleanup, 'failure': violation}
    print('HOSTED CASE ' + json.dumps(receipt), flush=True)
    return result
