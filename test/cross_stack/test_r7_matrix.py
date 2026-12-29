# SPDX-License-Identifier: MIT
"""Contracts for first-attempt r7 qualification, selection and build isolation."""
import json
from pathlib import Path
import tempfile
import types
import unittest
from unittest.mock import patch

import r7_hosted as r7
import test_add_matrix as matrix


class SelectionTests(unittest.TestCase):
    def test_all_durable_boundaries_are_independent_cases(self):
        self.assertEqual(matrix.select_cases('R05'), ['R05_owner_' + b for b in r7.OWNER_BOUNDARIES])
        self.assertEqual(matrix.select_cases('R06'), ['R06_joiner_' + b for b in r7.JOINER_BOUNDARIES])
        for case in ('R07', 'R13'):
            self.assertEqual(matrix.select_cases(case), [case + '_' + b for b in r7.BOUNDARIES])
        selected = matrix.select_cases(None)
        self.assertEqual(len(selected), len(set(selected)))
        self.assertTrue(set(r7.EXPANDED) <= set(selected))
        self.assertTrue(set(f'X{i:02d}' for i in range(1, 6)) <= set(selected))

    def test_old_matrix_remains_complete(self):
        self.assertEqual(len([c for c in matrix.select_cases(None) if c.startswith('M')]), 33)
        self.assertEqual(matrix.select_cases('M14_joiner_receipt'), ['M14_joiner_receipt'])

    def test_overlap_is_rejected_for_r7_boundaries(self):
        for value in ('R05,R05_owner_ready', 'X03,X03', 'R99'):
            with self.assertRaises(ValueError): matrix.select_cases(value)


class ActorTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=Path(__file__).parent)
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.campaign = types.SimpleNamespace(world=types.SimpleNamespace(root=self.root, url='https://127.0.0.1:2'),
            case='X03', control='http://127.0.0.1:1', binding='gw-test')

    def test_owner_switch_is_real_and_bootstrap_is_not_repeated(self):
        actor = r7.Actor(self.campaign, 'owner', False)
        self.assertFalse(actor.enabled)
        self.assertTrue(actor.inputs['bootstrap'])
        saved = json.loads(actor.input_path.read_text())
        self.assertEqual(saved['actorRole'], 'owner')
        self.assertEqual(saved['storageRoot'], str(self.root))
        recovered = r7.Actor(self.campaign, 'owner', False, resume=True)
        self.assertFalse(recovered.inputs['bootstrap'])
        self.assertTrue(recovered.inputs['resume'])

    def test_racing_joiners_have_distinct_protected_roots(self):
        a = r7.Actor(self.campaign, 'joiner', True)
        b = r7.Actor(self.campaign, 'racer', True)
        self.assertNotEqual(a.inputs['identity'], b.inputs['identity'])
        self.assertNotEqual(a.inputs['storageRoot'], b.inputs['storageRoot'])

    def test_commands_and_boundary_arming_do_not_expose_bearers_in_state(self):
        actor = r7.Actor(self.campaign, 'joiner', True)
        identifier = actor.begin('submit', code='private-synthetic-bearer')
        self.assertEqual(json.loads((actor.root / (identifier + '.command.json')).read_text())['code'],
                         'private-synthetic-bearer')
        self.assertEqual(actor.state(), {})
        actor.arm('proof')
        self.assertEqual(r7.read_json(actor.root / 'arm.json'), {'boundary': 'proof'})
        actor.release()
        self.assertTrue((actor.root / 'release').is_file())

    def test_failed_action_never_becomes_success(self):
        actor = r7.Actor(self.campaign, 'joiner', True)
        self.campaign.wait = lambda predicate, code, seconds: self.assertTrue(predicate())
        self.campaign.evidence = {}
        r7.write_json(actor.root / 'one.response.json', {'ok': False, 'errorType': 'TimeoutException',
            'locations': ['source.dart:12'], 'rawError': 'private-sentinel'})
        with self.assertRaisesRegex(r7.Refused, 'actor_action_failed'):
            actor.result('one')
        self.assertNotIn('private-sentinel', json.dumps(self.campaign.evidence))
        self.assertEqual(self.campaign.evidence['actorFailure']['errorType'], 'TimeoutException')


class TimingTests(unittest.TestCase):
    def test_timeline_waits_for_a_complete_log_line(self):
        from r7_timeline import Timeline
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as temp:
            root = Path(temp)
            path = root / 'app-owner.log'
            path.write_text('event=add_auto.plan.started side=')
            trace = Timeline(root)
            trace.observe()
            self.assertEqual(trace.rows, [])
            with path.open('a') as stream:
                stream.write('owner\n')
            trace.observe()
            trace.observe()
            self.assertEqual(len(trace.rows), 1)
            self.assertEqual(trace.rows[0]['side'], 'owner')

    def test_timeline_correlates_layers_without_exporting_wire_or_content(self):
        from r7_timeline import Timeline
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as temp:
            root = Path(temp)
            (root / 'app-owner.log').write_text(
                'event=add_auto.plan.started side=owner operationId=3 secret=PRIVATE\n')
            (root / 'connector.log').write_text(json.dumps({
                'code': 'r7_trace.send', 'operation': 'add_auto_read_result',
                'count': 2, 'state': 'complete',
                'envelope': 'PRIVATE'}) + '\n')
            (root / 'relay.log').write_text(json.dumps({
                'code': 'add_auto.read.ok', 'duration': 12, 'body': 'PRIVATE'}) + '\n')
            trace = Timeline(root)
            with patch('r7_timeline.time.monotonic', return_value=10):
                trace.observe()
                trace.observe()
            receipt = trace.receipt(9)
            self.assertEqual(len(receipt), 3)
            self.assertEqual({r['ms'] for r in receipt}, {1000})
            self.assertEqual({r['source'] for r in receipt},
                             {'app-owner', 'connector', 'relay'})
            self.assertNotIn('PRIVATE', json.dumps(receipt))
            connector = next(r for r in receipt if r['source'] == 'connector')
            self.assertEqual(connector['count'], 2)
            self.assertEqual(connector['state'], 'complete')

    def test_observer_keeps_first_monotonic_boundary_and_ui_observations(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as temp:
            root = Path(temp)
            r7.write_json(root / 'events.json', [{'boundary': 'proof'}])
            actor = types.SimpleNamespace(role='joiner', root=root,
                                          state=lambda: {'phase': 'added'})
            campaign = object.__new__(r7.Campaign)
            campaign.actors, campaign.observed_events = [actor], {}
            with patch.object(r7.time, 'monotonic', side_effect=[5, 6, 100, 101]):
                campaign.observe()
                campaign.observe()
            self.assertEqual(campaign.observed_events, {'joiner_proof': 5, 'joiner_ui': 6})

    def test_readd_receipt_does_not_reuse_ui_observations_before_submit(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as temp:
            campaign = object.__new__(r7.Campaign)
            campaign.case, campaign.actors = 'R03', []
            campaign.evidence, campaign.phase_ms = {}, {}
            campaign.observed_events = {'owner_ui': 1, 'joiner_ui': 2}
            campaign.submitted, campaign.started = 10, 0
            campaign.control = 'http://127.0.0.1:1'
            campaign.world = types.SimpleNamespace(
                root=Path(temp), url='https://127.0.0.1:2',
                inspect_privacy=lambda: None)
            campaign.mark = lambda phase: None
            def response(url):
                if url.endswith('/diagnostics'): return {'codes': []}
                if url.endswith('/r7-trace'): return {'observations': []}
                if url.endswith('/state'): return {'inbox': []}
                if url.endswith('/metrics'): return {'endpoints': {}}
                self.fail('unexpected receipt request')
            campaign.json = response
            with patch.object(r7.time, 'monotonic', return_value=20):
                receipt = campaign.finish(None)
            timing = receipt['addTimings']
            self.assertEqual(receipt['status'], 'passed')
            self.assertEqual(timing['phaseObservationMs'], {})
            self.assertFalse(timing['bothUisObserved'])
            self.assertIsNone(timing['submitToBothUisMs'])


class ScenarioContractTests(unittest.TestCase):
    def test_socket_fault_cuts_every_established_app_not_retired_endpoints(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as temp:
            root = Path(temp)
            r7.write_json(root / 'reached.json', {'boundary': 'commit'})
            cut = set()
            actor = types.SimpleNamespace(
                root=root, arm=lambda boundary: None, begin=lambda op: None,
                release=lambda: None, state=lambda: {'phase': 'showingCode'},
                command=lambda op: {'code': 'private-synthetic-code'})
            campaign = object.__new__(r7.Campaign)
            campaign.owner = campaign.joiner = actor
            campaign.world = types.SimpleNamespace(url='https://127.0.0.1:1')
            campaign.evidence = {}
            campaign.mark = lambda phase: None
            campaign.list = lambda: {'connector': {'id': 'connector'}}
            campaign.submit = lambda code: None
            campaign.honest = lambda **kwargs: None
            def response(url):
                if '/__harness/cut?' in url:
                    self.assertTrue(url.endswith('appsExcept=connector'))
                    cut.add('owner')
                    return {'before': {'owner': 0}}
                return {'endpoints': {
                    'connector': {'active': 1, 'cuts': 0},
                    'owner': {'active': 1, 'cuts': int('owner' in cut)},
                    'retired-pair': {'active': 0, 'cuts': 0},
                    'null': {'active': 1, 'cuts': 0},
                }}
            campaign.json = response
            def wait(predicate, code, seconds=60):
                if not predicate():
                    raise r7.Refused(code)
            campaign.wait = wait
            campaign.boundary_case('R13', 'owner', 'commit')
            self.assertEqual(cut, {'owner'})
            self.assertTrue(campaign.evidence['socketCutObserved'])

    def test_racing_identities_are_warm_before_the_code_is_issued(self):
        campaign = object.__new__(r7.Campaign)
        campaign.case, campaign.evidence = 'R11', {}
        campaign.owner = types.SimpleNamespace()
        campaign.joiner = types.SimpleNamespace(state=lambda: {
            'terminal': True, 'outcome': 'confirmed'})
        racer = types.SimpleNamespace(state=lambda: {
            'terminal': True, 'outcome': 'refused'})
        warm, submitted = [], []
        campaign.add_racer = lambda: (warm.append(True), racer)[1]
        def offer():
            self.assertEqual(warm, [True], 'cold actor must not age the code')
            return 'private-synthetic-code'
        campaign.offer = offer
        campaign.submit = lambda code, **kw: submitted.append(
            kw.get('actor', campaign.joiner))
        campaign.wait = lambda predicate, code: self.assertTrue(predicate())
        campaign.members = lambda count: self.assertEqual(count, 2)
        campaign.scenario()
        self.assertEqual(submitted, [campaign.joiner, racer])
        self.assertEqual(campaign.evidence['raceOutcomes'], ['confirmed', 'refused'])

    def test_revocation_uses_receipt_endpoint_in_both_list_orders(self):
        campaign = object.__new__(r7.Campaign)
        campaign.owner = types.SimpleNamespace(command=lambda operation: {
            'endpoint': 'enrolled'} if operation == 'enrolled_endpoint' else {})
        for ids in (['owner', 'enrolled'], ['enrolled', 'owner']):
            campaign.list = lambda: {'devices': [{'id': value} for value in ids]}
            self.assertEqual(campaign.endpoint(), 'enrolled')
        campaign.owner.command = lambda operation: {'endpoint': None}
        with self.assertRaisesRegex(r7.Refused, 'enrolled_endpoint_missing'):
            campaign.endpoint()

    def test_slow_network_accepts_a_verified_safe_refusal(self):
        campaign = object.__new__(r7.Campaign)
        campaign.case, campaign.evidence = 'R14', {}
        campaign.owner = types.SimpleNamespace(state=lambda: {'outcome': 'refused'})
        campaign.joiner = types.SimpleNamespace()
        campaign.world = types.SimpleNamespace(url='https://127.0.0.1')
        campaign.json = lambda url: None
        campaign.offer = lambda: 'private-synthetic-code'
        campaign.submit = lambda code, **kw: None
        checked = []
        campaign.honest = lambda **kw: checked.append('verified_terminal_outcome')
        campaign.mark = lambda phase: None
        campaign.added = lambda **kw: self.fail('refusal must not require addition')
        campaign.chats = lambda: self.fail('refusal grants no chat authority')
        campaign.scenario()
        self.assertEqual(checked, ['verified_terminal_outcome'])
        self.assertEqual(campaign.evidence['slowOutcome'], 'refused')


class CampaignVerdictTests(unittest.TestCase):
    def test_failed_first_attempt_is_kept_without_automatic_retry(self):
        import contextlib
        import io
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            root = Path(tmp).resolve()
            args = types.SimpleNamespace(cases='R01', out=root / 'campaign',
                add_matrix_resume=None, hosted_serial=False, seed=0, add_matrix=True)
            row = {'id': 'R01', 'status': 'failed', 'durationMs': 20,
                   'violations': [{'invariant': 'r7', 'code': 'sample_failure'}]}
            with patch.object(r7, 'run_attempt', return_value={
                'status': 'FAIL', 'cases': [row], 'wallSeconds': .02}) as run, \
                    contextlib.redirect_stdout(io.StringIO()):
                status = matrix.run_matrix(types.SimpleNamespace(REPO=root), args)
            self.assertEqual(status, 1)
            self.assertEqual(run.call_count, 1)
            report = r7.read_json(args.out / 'result.json')
            self.assertEqual(report['cases'], [row])
            self.assertEqual(report['isolatedReruns'], [])


class OfflineExportTests(unittest.TestCase):
    def test_export_uses_verified_local_objects_without_git(self):
        import hashlib
        import zlib
        from origin_connector import export
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            root = Path(tmp).resolve()
            common = root / 'objects-home'
            worktree = common / 'worktrees/fixture'
            worktree.mkdir(parents=True)
            (worktree / 'commondir').write_text('../..')
            (root / '.git').write_text('gitdir: ' + str(worktree))
            def obj(kind, value):
                raw = f'{kind} {len(value)}'.encode() + b'\0' + value
                oid = hashlib.sha1(raw).hexdigest()
                path = common / 'objects' / oid[:2] / oid[2:]
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(zlib.compress(raw))
                return oid
            blob = obj('blob', b'export const fixture = true;\n')
            connector = obj('tree', b'100644 fixture.ts\0' + bytes.fromhex(blob))
            tree = obj('tree', b'40000 connector\0' + bytes.fromhex(connector))
            commit = obj('commit', b'tree ' + tree.encode() + b'\n\nfixture\n')
            ref = common / 'refs/remotes/origin/master'
            ref.parent.mkdir(parents=True)
            ref.write_text(commit)
            result = export(root, root / 'export')
            self.assertEqual(result['revision'], commit)
            self.assertEqual(result['fileCount'], 1)
            self.assertEqual((root / 'export/fixture.ts').read_bytes(), b'export const fixture = true;\n')
            path = common / 'objects' / blob[:2] / blob[2:]
            path.unlink()
            from origin_connector import OfflineExportUnavailable
            with self.assertRaisesRegex(OfflineExportUnavailable, 'required_object_packed'):
                export(root, root / 'unavailable')
            self.assertFalse((root / 'unavailable').exists())


class RelayRestartTests(unittest.TestCase):
    def setUp(self):
        from ports import PortInUse
        self.tmp = tempfile.TemporaryDirectory(dir=Path(__file__).parent)
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name).resolve()
        (root / 'relay-fixture').mkdir()
        (root / 'reached.json').touch()
        self.busy, self.checks, self.starts = False, [], []
        self.retire_after = 3
        campaign = object.__new__(r7.Campaign)
        self.campaign = campaign
        campaign.case = 'X05'
        campaign.evidence = {'switches': {}}
        campaign.base = types.SimpleNamespace(REPO=root)
        campaign.relay_config = {'vars': {'TRUSTED_ADD_AUTO_ENABLED': 'true'}}
        campaign.owner = types.SimpleNamespace()
        campaign.joiner = types.SimpleNamespace(
            root=root, arm=lambda boundary: self.assertEqual(boundary, 'proof'),
            release=lambda: None)
        def stop(name, hard=False):
            self.assertEqual((name, hard), ('relay', True))
            self.busy = True
        def start(name, command):
            if self.busy:
                raise PortInUse(name)
            self.starts.append(command)
        campaign.world = types.SimpleNamespace(
            root=root, url='https://127.0.0.1:20001',
            relay_port=20001, inspector_port=20002, idp_port=20003,
            instance='fixture', stop=stop, start=start)
        campaign.offer = lambda: 'private-synthetic-code'
        campaign.submit = lambda code, **kw: None
        def wait(predicate, code, seconds=60):
            for _ in range(8):
                if predicate():
                    return
            raise r7.Refused(code)
        campaign.wait = wait
        campaign.health = lambda url: True
        campaign.honest = lambda **kw: None
        def unavailable(url):
            raise OSError('local fixture creation disabled')
        campaign.json = unavailable

    def available(self, port):
        self.checks.append(port)
        if self.retire_after is not None and len(self.checks) >= self.retire_after:
            self.busy = False
        return not self.busy

    def test_rollback_waits_for_both_retiring_listeners_before_same_origin_restart(self):
        with patch.object(r7, 'available', side_effect=self.available, create=True):
            self.campaign.scenario()
        self.assertGreater(len(self.checks), 2)
        self.assertIn(20001, self.checks)
        self.assertIn(20002, self.checks)
        self.assertEqual(len(self.starts), 1)
        self.assertEqual(
            self.starts[0][self.starts[0].index('--port') + 1], '20001')
        self.assertFalse(
            self.campaign.evidence['switches']['relayAfterReconnect'])
        self.assertTrue(self.campaign.evidence['newAuthorityDisabled'])

    def test_rollback_listener_retirement_timeout_remains_failed_coverage(self):
        self.retire_after = None
        with patch.object(r7, 'available', side_effect=self.available, create=True):
            with self.assertRaisesRegex(r7.Refused, 'relay_restart_listener_busy'):
                self.campaign.scenario()
        self.assertEqual(self.starts, [])
        self.assertNotIn(
            'relayAfterReconnect', self.campaign.evidence['switches'])

