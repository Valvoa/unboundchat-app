# SPDX-License-Identifier: MIT
import unittest
from unittest.mock import patch
from pathlib import Path
import machine_guard
import hosted
import sensitivity


def wake_receipt():
    return dict(id='H_wake_latency', status='passed', operationCount=13, effectCount=13,
                reconnectCount=0, durationMs=10, eventualDelivery=True, wakeNegotiation='negotiated', workBudgetProfile='connected_connector',
                wakeLatencies=[dict(phaseDelayMs=phase, completedFetchMs=0,
                                    publishMs=1000, fetchStartMs=1025, engineEntryMs=1100,
                                    publishToFetchMs=25, publishToEngineMs=100, effects=1)
                               for phase in [0, 300, 900]],
                wakeBurst=[dict(index=index, completedFetchMs=0, publishMs=1000 + index * 200,
                                fetchStartMs=1025 + index * 200, engineEntryMs=1100 + index * 200,
                                publishToFetchMs=25, publishToEngineMs=100, effects=1)
                           for index in range(10)])


class FailureSummary(unittest.TestCase):
    def test_summary_projects_blob_counts_and_filters_codes(self):
        counts = dict(blobReserveBefore=2, blobReserveAfter=3,
                      blobReservedBefore=4, blobReservedAfter=5,
                      connectorBlobReserves=1, connectorBlobPuts=1)
        case = dict(id='H_agent_file_to_app', status='failed', **counts,
                    unknownCount=9,
                    productionCodes=['receipt_timeout', 'invalid_envelope', 'PRIVATE wss://relay', 1],
                    relayErrorCodes=['reserve_failed', 'blob_missing', 'x' * 65, 'blob_missing'])
        summary = hosted.case_summary(case)
        self.assertEqual(summary['delivery'], counts)
        self.assertNotIn('unknownCount', summary)
        self.assertEqual(summary['productionCodes'], ['invalid_envelope', 'receipt_timeout'])
        self.assertEqual(summary['relayErrorCodes'], ['blob_missing', 'reserve_failed'])

        invalid = dict(case, blobReserveAfter='3', connectorBlobPuts=True,
                       productionCodes='receipt_timeout')
        summary = hosted.case_summary(invalid)
        self.assertEqual(summary['delivery'],
                         {key: value for key, value in counts.items()
                          if key not in ('blobReserveAfter', 'connectorBlobPuts')})
        self.assertNotIn('productionCodes', summary)

        codes = [f'relay_error_{index:02d}' for index in range(40)]
        summary = hosted.case_summary(dict(case, relayErrorCodes=list(reversed(codes))))
        self.assertEqual(summary['relayErrorCodes'], codes[:16])

    def test_failure_publishes_reports_and_prints_summary_last(self):
        import contextlib
        import io
        import json
        import tempfile
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            repo = Path(tmp).resolve()
            parent = repo / 'run'
            retained = repo / 'retained'
            retained.mkdir()
            result = dict(status='FAIL', cases=[dict(id='H_pair_text', status='failed',
                          phase='reply', phaseMs={'reply': 60000})], wallSeconds=60,
                          phaseSeconds={'cases': 60}, worldSetup=[], childDiagnostics=[],
                          dartEarlyExit=None, startupCollision=None, cleanupErrors=[])
            args = SimpleNamespace(cases='H_pair_text', out=parent)
            output = io.StringIO()
            with patch.object(hosted, 'run_attempt', return_value=result), \
                 patch.object(hosted, 'private_failure_directory', return_value=retained), \
                 patch.dict(hosted.os.environ, {'CROSS_STACK_HOSTED_REPORT_DIR': 'evidence'}), \
                 contextlib.redirect_stdout(output):
                # run_hosted deliberately sets private umask; restore the test process.
                old_umask = hosted.os.umask(0o077)
                try:
                    code = hosted.run_hosted(SimpleNamespace(REPO=repo, machine_guard=lambda: None), args)
                finally:
                    hosted.os.umask(old_umask)
            self.assertEqual(code, 1)
            self.assertEqual(output.getvalue().splitlines()[-1],
                             'HOSTED CASE ' + json.dumps(
                                 hosted.case_summary(result['cases'][0]), separators=(',', ':')))
            self.assertEqual(json.loads((repo / 'evidence/result.json').read_text()), result)
            timings = json.loads((repo / 'evidence/timings.json').read_text())
            self.assertEqual(timings['cases'][0]['phaseMs'], {'reply': 60000})

    def test_published_summary_keeps_why_a_connect_failed_and_drops_secrets(self):
        import contextlib
        import io
        import json
        import tempfile
        from types import SimpleNamespace
        case = dict(id='H_readd_local_remove_qr', status='failed', phase='reenrolled_chat_b',
                    phaseMs={'reenrolled_chat_b': 9000}, connectFailure='socket_reset',
                    errorType='SocketException',
                    # A full path is the secret. Not under /home: the portable-
                    # inputs architecture guard bans that text in this folder.
                    failureLocations=['hosted_test.dart:1550', 'hosted_readd.dart:472',
                                      '/srv/someone/x.dart:12', 'wss://relay?endpoint=x.dart:1'])
        leaky = dict(id='H_readd_qa205', status='failed', phase='reenrolled_chat_b',
                     connectFailure='PRIVATE wss://relay?endpoint=x',
                     errorType='PRIVATE wss://relay?endpoint=x',
                     failureLocations=['PRIVATE wss://relay?endpoint=x', '/srv/someone/x.dart:12'])
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            repo = Path(tmp).resolve()
            retained = repo / 'retained'
            retained.mkdir()
            result = dict(status='FAIL', cases=[leaky, case], wallSeconds=60,
                          phaseSeconds={'cases': 60}, worldSetup=[], childDiagnostics=[],
                          dartEarlyExit=None, startupCollision=None, cleanupErrors=[])
            output = io.StringIO()
            with patch.object(hosted, 'run_attempt', return_value=result), \
                 patch.object(hosted, 'private_failure_directory', return_value=retained), \
                 patch.dict(hosted.os.environ, {'CROSS_STACK_HOSTED_REPORT_DIR': 'evidence'}), \
                 contextlib.redirect_stdout(output):
                old_umask = hosted.os.umask(0o077)
                try:
                    hosted.run_hosted(SimpleNamespace(REPO=repo, machine_guard=lambda: None),
                                      SimpleNamespace(cases='H_readd_qa205,H_readd_local_remove_qr',
                                                      out=repo / 'run'))
                finally:
                    hosted.os.umask(old_umask)
            timings = (repo / 'evidence/timings.json').read_text()
        lines = [line for line in output.getvalue().splitlines() if line.startswith('HOSTED CASE ')]
        rows = [json.loads(line.removeprefix('HOSTED CASE ')) for line in lines]
        self.assertEqual(json.loads(timings)['cases'], rows)
        published = rows[1]
        self.assertEqual(published['connectFailure'], 'socket_reset')
        self.assertEqual(published['errorType'], 'SocketException')
        self.assertEqual(published['failureLocations'], ['hosted_test.dart:1550', 'hosted_readd.dart:472'])
        self.assertEqual(rows[0]['failureLocations'], [])
        self.assertNotIn('connectFailure', rows[0])
        self.assertNotIn('errorType', rows[0])
        for text in (timings, '\n'.join(lines)):
            self.assertNotIn('PRIVATE', text)
            self.assertNotIn('wss://', text)
            self.assertNotIn('someone', text)

    def test_every_case_is_compact_and_content_free_with_last_wait_per_side(self):
        import json
        failed = dict(id='H_readd_qa205', status='failed', phase='initial_chat_b',
                      phaseMs={'initial_chat_b': 60018}, operationCount=1, effectCount=1,
                      receiptDiagnostics={'initial': [
                          {'side': 'owner', 'waitingFor': 'joiner'},
                          {'side': 'joiner', 'waitingFor': 'owner'},
                          {'side': 'owner', 'waitingFor': 'receipt'}]},
                      replyObservation=dict(waitingFor='app_received', relayAccepted=1,
                                            connectorDelivered=1, appReceived=0,
                                            content='PRIVATE_CONTENT_SENTINEL'),
                      error='PRIVATE_ERROR_SENTINEL', logs=['PRIVATE_LOG_SENTINEL'])
        passed = dict(id='H_pair_text', status='passed', phaseMs={'send': 20})
        missing = dict(id='H_reconnect', status='unknown', progress=[
            dict(phase='pairing', elapsedMs=200, phaseMs={})])
        split = dict(id='H_file_then_text', status='failed', parts=[
            dict(id='H_file_then_text', status='failed', phase='file_send',
                 phaseMs={'file_send': 10}, variant='png')])
        output = hosted.failure_summary([passed, failed, missing, split])
        self.assertNotIn('PRIVATE_', output)
        lines = output.splitlines()
        self.assertEqual(len(lines), 4)
        rows = [json.loads(line.removeprefix('HOSTED CASE ')) for line in lines]
        self.assertEqual(rows[1], dict(id='H_readd_qa205', status='failed',
            phase='initial_chat_b', phaseMs={'initial_chat_b': 60018},
            waitingFor={'owner': 'receipt', 'joiner': 'owner'},
            delivery={'operationCount': 1, 'effectCount': 1},
            reply=dict(waitingFor='app_received', relayAccepted=1,
                       connectorDelivered=1, appReceived=0)))
        self.assertEqual(rows[0]['phase'], 'complete')
        self.assertEqual(rows[2]['phase'], 'pairing')
        self.assertEqual(rows[2]['progress'], missing['progress'])
        self.assertEqual(rows[3]['parts'][0]['phase'], 'file_send')
        # Even a full 13-case run must survive the gate's 12,000-char tail.
        self.assertLess(len(hosted.failure_summary([failed] * len(hosted.IDS))), 12000)


class ReaddRelayAuth(unittest.TestCase):
    LOG = '\n'.join([
        '[wrangler:info] GET /e2e/v1?binding=PRIVATE_BINDING&endpoint=PRIVATE_ENDPOINT 401',
        '{"code":"mailbox.auth.rejected","reason":"device_not_member","stage":"challenge","errorType":"MailboxError","errorCode":"PRIVATE_TOKEN_SENTINEL"}',
        '{"code":"mailbox.auth.rejected","reason":"device_not_member","stage":"challenge","errorType":"MailboxError","errorCode":"unauthenticated"}',
        '{"code":"mailbox.auth.rejected","reason":"PRIVATE_CONTENT_SENTINEL","stage":"challenge"}',
        '{"code":"mailbox.auth.rejected","reason":"stale_epoch","stage":"proof","body":"PRIVATE_CONTENT_SENTINEL"}',
        'PRIVATE_LOG_SENTINEL "code":"mailbox.auth.rejected"',
    ])

    def world(self, root, cases):
        from types import SimpleNamespace
        return SimpleNamespace(root=root, cases=cases)

    def test_log_content_never_reaches_evidence_or_summary(self):
        import json
        import tempfile
        rejected = hosted.relay_auth_rejections(self.LOG)
        self.assertEqual(rejected, {'device_not_member/challenge': 2, 'stale_epoch/proof': 1})
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            root = Path(tmp)
            (root / 'relay.log').write_text(self.LOG)
            case = dict(id='H_readd_qa205', status='passed', connectRefusal='http_401',
                        reachable={'initial': dict(ms=900, waitMs=10, refusals=0),
                                   'reenrollment': dict(ms=13500, waitMs=11000, refusals=2)})
            hosted.annotate_relay_auth([case], [self.world(root, ['H_readd_qa205'])], False)
        self.assertEqual(case['status'], 'passed')
        self.assertEqual(case['relayAuthRejected'], rejected)
        summary = hosted.case_summary(case)
        self.assertEqual(summary['connectRefusal'], 'http_401')
        self.assertEqual(summary['reachable'], {'initial': dict(ms=900, refusals=0),
                                                'reenrollment': dict(ms=13500, refusals=2)})
        self.assertEqual(summary['relayAuthRejected'], rejected)
        for text in [json.dumps(case), json.dumps(summary)]:
            self.assertNotIn('PRIVATE_', text)

    def test_only_device_not_member_explains_a_refusal(self):
        refused = dict(id='H_readd_qa205', status='passed', reachable={'reenrollment': dict(ms=1, refusals=2)})
        self.assertIsNone(hosted.relay_auth_verdict(refused, {'device_not_member/challenge': 2}))
        # Rejections of the revoked endpoint are also device_not_member.
        self.assertIsNone(hosted.relay_auth_verdict(refused, {'device_not_member/challenge': 5,
                                                              'stale_epoch/proof': 1}))
        for rejected in [{}, {'device_not_member/challenge': 1},
                         {'device_not_member/challenge': 2, 'registry_unavailable/challenge': 1},
                         {'provisioning_expired/challenge': 2}]:
            self.assertEqual(hosted.relay_auth_verdict(refused, rejected),
                             'hosted_auth_rejected_unexpected', rejected)
        # No refusal: nothing to explain, whatever the shared log holds.
        clean = dict(id='H_readd_qa205', status='passed', reachable={'reenrollment': dict(ms=1, refusals=0)})
        self.assertIsNone(hosted.relay_auth_verdict(clean, {'registry_unavailable/challenge': 1}))
        # An exception-only refusal (no wait ran) still needs the relay reason.
        self.assertEqual(hosted.relay_auth_verdict(dict(connectRefusal='http_401'), {}),
                         'hosted_auth_rejected_unexpected')

    def test_unexpected_reason_fails_the_case_and_serial_skips(self):
        import tempfile
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            root = Path(tmp)
            (root / 'relay.log').write_text(
                '{"code":"mailbox.auth.rejected","reason":"registry_unavailable","stage":"challenge"}\n')
            case = dict(id='H_readd_qa205', status='passed', reachable={'reenrollment': dict(ms=1, refusals=1)})
            other = dict(id='H_pair_text', status='passed')
            hosted.annotate_relay_auth([case, other], [self.world(root, ['H_readd_qa205']),
                                                       self.world(root, ['H_pair_text'])], False)
            self.assertEqual((case['status'], case['code']), ('failed', 'hosted_auth_rejected_unexpected'))
            self.assertEqual(hosted.case_summary(case)['code'], 'hosted_auth_rejected_unexpected')
            self.assertNotIn('relayAuthRejected', other)
            shared = dict(id='H_readd_qa205', status='passed', reachable={'reenrollment': dict(ms=1, refusals=1)})
            hosted.annotate_relay_auth([shared], [self.world(root, ['H_pair_text', 'H_readd_qa205'])], True)
            self.assertEqual(shared['status'], 'passed')
            self.assertEqual(shared['relayAuthCheck'], 'skipped_shared_world')
            self.assertNotIn('relayAuthRejected', shared)

    def test_refusal_classes_and_cross_check_keep_counts_only(self):
        import tempfile
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            root = Path(tmp)
            (root / 'relay.log').write_text('\n'.join(
                ['{"code":"mailbox.auth.rejected","reason":"device_not_member","stage":"challenge"}'] * 4))
            case = dict(id='H_readd_qa205', status='passed', worker401Total=4,
                        reachable={'reenrollment': dict(ms=1, refusals=1)},
                        refusalClasses={'newB': {'401': 1}, 'oldB': {'401': 3, 'PRIVATE': 1},
                                        'a': {}, 'connector': {}, 'PRIVATE_ENDPOINT': {'401': 1}},
                        heldProbe={'added': True, 'conversationRoot': True, 'PRIVATE': True},
                        registerHold={'heldFrames': 1, 'heldMs': 900, 'expired': False,
                                      'heldAtRefusal': True, 'epochMatches': True, 'epochs': [7]},
                        registerHoldVerdict='PRIVATE sentinel')
            mismatch = dict(case, worker401Total=3)
            hosted.annotate_relay_auth([case], [self.world(root, ['H_readd_qa205'])], False)
            hosted.annotate_relay_auth([mismatch], [self.world(root, ['H_readd_qa205'])], False)
        self.assertEqual(case['relayAuthCrossCheck'], 'match')
        # A mismatch is recorded, never a verdict.
        self.assertEqual((mismatch['relayAuthCrossCheck'], mismatch['status']), ('mismatch', 'passed'))
        summary = hosted.case_summary(case)
        self.assertEqual(summary['refusalClasses'], {'newB': {'401': 1}, 'oldB': {'401': 3}, 'a': {}, 'connector': {}})
        self.assertEqual(summary['worker401Total'], 4)
        self.assertEqual(summary['heldProbe'], {'added': True, 'conversationRoot': True})
        self.assertEqual(summary['registerHold'], {'heldFrames': 1, 'heldMs': 900, 'expired': False,
                                                   'heldAtRefusal': True, 'epochMatches': True})
        self.assertNotIn('registerHoldVerdict', summary)
        self.assertNotIn('PRIVATE', str(summary))

    def test_summary_drops_unknown_reachability_shapes(self):
        case = dict(id='H_readd_qa205', status='failed', code='qa205_mailbox_refusal_persisted',
                    connectRefusal='PRIVATE wss://relay?endpoint=x',
                    reachable={'reenrollment': dict(ms='PRIVATE', refusals=4), 'PRIVATE': dict(ms=1)},
                    relayAuthRejected={'PRIVATE/challenge': 1, 'device_not_member/challenge': 'x'})
        summary = hosted.case_summary(case)
        self.assertEqual(summary['code'], 'qa205_mailbox_refusal_persisted')
        self.assertNotIn('connectRefusal', summary)
        self.assertEqual(summary['reachable'], {'reenrollment': {'refusals': 4}})
        self.assertEqual(summary['relayAuthRejected'], {})
        self.assertNotIn('PRIVATE', str(summary))


class BootMailboxDiagnostics(unittest.TestCase):
    def setUp(self):
        import tempfile
        from types import SimpleNamespace
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.log = root / 'relay.log'
        self.relay = SimpleNamespace(poll=lambda: None)
        self.world = SimpleNamespace(root=root, cases=['H_file_then_text'], variant='png',
                                     children={'relay': self.relay},
                                     timings={'loadAvg1mAtWorldStart': 1.5})
        self.receipt = dict(id='H_file_then_text', variant='png', status='passed',
                            operationCount=1, effectCount=1, reconnectCount=0, durationMs=12)

    def project(self, receipts, snapshot):
        return hosted.world_setup_diagnostics(self.world, receipts, None, snapshot)

    def test_failed_world_keeps_live_relay_milestones_and_projects_private_fields(self):
        import json
        reload_started = '\x1b[2m⎔ Reloading local server...\x1b[22m\n'.encode()
        second_reload = b'Reloading local server...\n'
        self.log.write_bytes(reload_started + b''.join([
            b'{"code":"boot_pairing_mailbox_started","operation":"select","body":"fixture-body"}\n',
            b'{"code":"boot_pairing_mailbox_ok","operation":"select","elapsedMs":15,"file":"/fixture/sample.txt"}\n',
            b'{"code":"boot_pairing_mailbox_failed","operation":"cancel","url":"https://example.invalid/fixture"}\n',
            b'{"code":"boot_pairing_mailbox_started","operation":"https://example.invalid/fixture"}\n',
            b'{"code":"boot_pairing_mailbox_ok","operation":"result","elapsedMs":1e999}\n',
            b'{"code":"boot_pairing_mailbox_ok","operation":"cancel","elapsedMs":true}\n',
            '⎔ Local server updated and ready\n'.encode(),
            second_reload,
        ]))
        cutoff = self.log.stat().st_size - 1  # The final marker has no newline in the sample.
        sample = dict(exceptionClass='http_exception', errno=None, stage='headers',
                      stageSource='http_parser', priorSameRouteOkAgeMs=342,
                      loadAvg1mAtFailure=5.44, relayLogCutoffBytes=cutoff,
                      body='fixture-body', extra='fixture-extra')
        invalid = dict(exceptionClass='https://example.invalid/fixture', stage=['/fixture/sample.txt'],
                       stageSource='fixture-extra', errno=True, loadAvg1mAtFailure=float('inf'),
                       priorSameRouteOkAgeMs='fixture-body', relayLogCutoffBytes=cutoff + 100)
        result = self.project([{**self.receipt, 'status': 'failed'}], {
            'state': 'paired',
            'operations': {
                'select': {'errorCode': 'provider_network_error', 'reason': 'transport_error',
                           'lastFailure': sample},
                'cancel': {'lastFailure': invalid},
            },
        })
        self.assertIsNone(self.relay.poll())
        self.assertEqual(result['loadAvg1mAtWorldStart'], 1.5)
        self.assertFalse(result['relayEventsTruncated'])
        self.assertEqual(result['relayEvents'], [
            {'code': 'relay_reload_started'},
            {'code': 'boot_pairing_mailbox_started', 'operation': 'select'},
            {'code': 'boot_pairing_mailbox_ok', 'operation': 'select', 'elapsedMs': 15},
            {'code': 'boot_pairing_mailbox_failed'},
            {'code': 'boot_pairing_mailbox_ok', 'operation': 'result'},
            {'code': 'boot_pairing_mailbox_ok', 'operation': 'cancel'},
            {'code': 'relay_reload_ready'},
            {'code': 'relay_reload_started'},
        ])
        operations = result['pairing']['operations']
        self.assertEqual(operations['select'], {
            'errorCode': 'provider_network_error', 'reason': 'transport_error',
            'lastFailure': dict(exceptionClass='http_exception', errno=None, stage='headers',
                                stageSource='http_parser', priorSameRouteOkAgeMs=342,
                                loadAvg1mAtFailure=5.44, relayReloadStartsBeforeFailureSample=1),
        })
        self.assertEqual(operations['cancel']['lastFailure'], dict(
            exceptionClass='other', errno=None, stage=None, stageSource='unobserved',
            priorSameRouteOkAgeMs=None, loadAvg1mAtFailure=None,
            relayReloadStartsBeforeFailureSample=None))
        serialized = json.dumps(result, allow_nan=False)
        for sentinel in ('fixture-body', '/fixture/sample.txt', 'https://example.invalid/fixture',
                         'fixture-extra', 'relayLogCutoffBytes'):
            self.assertNotIn(sentinel, serialized)

    def test_export_preserves_dart_pairing_codes_and_fields(self):
        code = 'secure_storage_failure_unclassified'
        select = {'errorCode': code, 'reason': code, 'failed': 1}
        snapshot = {
            'state': 'failed', 'errorCode': code, 'elapsedMs': 10,
            'operations': {'select': {**select, 'lastFailure': {
                'exceptionClass': 'other', 'relayLogCutoffBytes': 0,
            }}},
            'phases': {'boot_select.failed': {'count': 1, 'elapsedMs': 10}},
            'codes': {'boot_select.transport_error': 1},
        }
        self.log.touch()
        pairing = self.project([], snapshot)['pairing']
        failure = pairing['operations']['select'].pop('lastFailure')
        self.assertEqual(pairing, {**snapshot, 'operations': {'select': select}})
        self.assertEqual(failure['relayReloadStartsBeforeFailureSample'], 0)
        self.assertNotIn('relayLogCutoffBytes', failure)
        self.assertEqual(snapshot['operations']['select']['lastFailure']['relayLogCutoffBytes'], 0)

    def test_missing_split_receipt_retains_newest_events_and_sets_truncation(self):
        line = b'{"code":"boot_pairing_mailbox_started","operation":"poll"}\n'
        final_event = b'{"code":"boot_pairing_mailbox_started","operation":"select"}\n'
        self.log.write_bytes(line * hosted.RELAY_MAILBOX_EVENT_CAP + final_event)
        result = self.project([], {'state': 'paired'})
        self.assertTrue(result['relayEventsTruncated'])
        self.assertEqual(len(result['relayEvents']), hosted.RELAY_MAILBOX_EVENT_CAP)
        self.assertEqual(result['relayEvents'][-1]['operation'], 'select')
        self.assertNotIn('relayEvents', self.project([self.receipt], {'state': 'paired'}))

    def test_unreadable_log_leaves_evidence_unknown_and_verdict_unchanged(self):
        self.log.mkdir()  # Reliably unreadable as a file even under a privileged test runner.
        snapshot = {'state': 'waiting', 'operations': {
            'poll': {'lastFailure': {'exceptionClass': 'timeout', 'relayLogCutoffBytes': 10}},
        }}
        receipts = [self.receipt]
        self.assertTrue(hosted.qualified(self.world.cases, receipts))
        result = self.project(receipts, snapshot)
        self.assertTrue(hosted.qualified(self.world.cases, receipts))
        self.assertIsNone(result['relayEvents'])
        self.assertIsNone(result['relayEventsTruncated'])
        failure = result['pairing']['operations']['poll']['lastFailure']
        self.assertIsNone(failure['relayReloadStartsBeforeFailureSample'])
        self.log.rmdir()
        self.log.touch()
        result = self.project(receipts, snapshot)
        self.assertEqual(result['relayEvents'], [])
        self.assertFalse(result['relayEventsTruncated'])

    def test_world_start_load_uses_only_first_finite_field(self):
        for raw, expected in [('2.4 99.0 0.0 1/20 123\n', 2.4), ('inf 2.0', None),
                              ('nan 2.0', None), ('invalid 2.0', None), ('', None)]:
            with patch.object(Path, 'read_text', return_value=raw):
                self.assertEqual(hosted.load_average_1m(), expected)
        with patch.object(Path, 'read_text', side_effect=OSError):
            self.assertIsNone(hosted.load_average_1m())


class BootMailboxDiagnosticCleanup(unittest.TestCase):
    def run_fixture(self, receipt=None, pairing_json='{"state":"paired"}', *,
                    startup_error=None, privacy_error=None, write_report=False):
        import json
        import sys
        import tempfile
        import time
        from types import SimpleNamespace
        from unittest.mock import Mock

        if receipt is None:
            receipt = dict(id='H_pair_text', status='passed', operationCount=1,
                           effectCount=1, reconnectCount=0, durationMs=1)
        repo = Path(self.enterContext(tempfile.TemporaryDirectory()))
        source = repo / 'stock'
        parent = repo / 'reports'
        parent.mkdir(mode=0o700)
        for filename in ('stock/hermes_cli/main.py', 'relay/node_modules/.bin/wrangler',
                         'relay/test/cross-stack/hosted-worker.ts',
                         'relay/test/cross-stack/hosted-wrangler.jsonc'):
            path = repo / filename
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        root = parent / 'world'
        root.mkdir()
        for filename, content in {
            'tls.key': '', 'tls.crt': '', 'idp-ready': '{"port": 12345}',
            'witness.json': '{"url": "http://127.0.0.1:12345/"}',
            'hosted-cases.json': json.dumps([receipt]),
            'pairing-diagnostics.json': pairing_json,
            'relay.log': '{"code":"boot_pairing_mailbox_started","operation":"select"}\n',
        }.items():
            (root / filename).write_text(content)
        world = SimpleNamespace(root=root, children={}, env={'PATH': ''}, instance='fixture',
                                inspector_port=12345, relay_port=12345, control_port=12345,
                                connector_port=12345, url='https://127.0.0.1:12345',
                                wait=Mock(side_effect=startup_error), close=Mock(),
                                inspect_privacy=Mock(side_effect=privacy_error),
                                diagnostic=lambda name: {'child': name, 'codes': []})

        def start(name, *_args, **_kwargs):
            code = 0 if name == 'dart' else None
            world.children[name] = SimpleNamespace(
                pid=5_000_000 + len(world.children), poll=lambda: code, returncode=code)

        world.start = start
        base = SimpleNamespace(REPO=repo, World=lambda parent: world, machine_guard=lambda: None)
        args = SimpleNamespace(seed=6021, cases=receipt['id'], out=parent)
        started = time.monotonic()
        with patch.object(hosted, 'stock_paths', return_value=(source, Path(sys.executable))), \
             patch.object(hosted.shutil, 'which', side_effect=lambda name: name), \
             patch('workspace.prepare', return_value=repo), \
             patch.multiple(hosted.os, kill=Mock(side_effect=AssertionError('real signal reached with a fake pid')), killpg=Mock(side_effect=AssertionError('real signal reached with a fake pid'))), \
             patch.object(hosted, 'owned_survivors', return_value=[]), \
             patch.dict(hosted.os.environ, {'CROSS_STACK_KEEP_PRIVATE': '0',
                                            'CROSS_STACK_HOSTED_REPORT_DIR': '',
                                            'HERMES_STOCK_FAILURE_ROOT': str(repo / 'retained')}):
            if write_report:
                old_umask = hosted.os.umask(0o077)
                try:
                    self.assertEqual(hosted.run_hosted(base, args), 1)
                finally:
                    hosted.os.umask(old_umask)
                result = json.loads((parent / 'result.json').read_text())
            else:
                result = hosted.run_attempt(
                    base, args, [receipt['id']], parent, repo, started, started + 60, 1)
        world.close.assert_called_once_with()
        return result

    def test_post_scenario_failure_records_type_and_preserves_classification(self):
        private_path = '/private/relay-state/fixture'
        result = self.run_fixture(privacy_error=FileNotFoundError(2, 'private detail', private_path))
        self.assertEqual(result['status'], 'FAIL')
        self.assertEqual(result['failure'], 'hosted_setup_failed')
        self.assertEqual(result['failureType'], 'unclassified_error')
        self.assertEqual(result['cases'][0]['status'], 'passed')
        self.assertEqual(result['cleanupErrors'], [])
        self.assertEqual(result['failureErrorType'], 'FileNotFoundError')
        self.assertEqual(result['failurePhase'], 'post_scenarios')
        self.assertNotIn(private_path, str(result))
        self.assertNotIn('private detail', str(result))

    def test_non_builtin_string_exception_names_still_write_a_failure_report(self):
        from unittest.mock import Mock

        class StringSubclass(str):
            pass

        for name in (Mock(spec=str), StringSubclass('SubclassError')):
            with self.subTest(name_type=type(name)):
                class ExceptionMeta(type):
                    @property
                    def __name__(cls):
                        return name

                class PrivacyError(Exception, metaclass=ExceptionMeta):
                    pass

                result = self.run_fixture(privacy_error=PrivacyError(), write_report=True)
                self.assertEqual(result['status'], 'FAIL')
                self.assertEqual(result['failure'], 'hosted_setup_failed')
                self.assertEqual(result['failureType'], 'unclassified_error')
                self.assertEqual(result['failurePhase'], 'post_scenarios')
                self.assertEqual(result['failureErrorType'], 'OtherError')

    def test_failure_error_type_requires_a_bounded_ascii_identifier(self):
        for name, expected in [('Private/path', 'OtherError'), ('Échec', 'OtherError'),
                               ('A' * 81, 'OtherError'), ('A' * 80, 'A' * 80)]:
            with self.subTest(name=name):
                error = type(name, (Exception,), {})()
                result = self.run_fixture(privacy_error=error)
                self.assertEqual(result['failureErrorType'], expected)

    def test_classified_startup_failure_keeps_its_existing_fields(self):
        result = self.run_fixture(startup_error=TimeoutError('private detail'))
        self.assertEqual(result['status'], 'FAIL')
        self.assertEqual(result['failure'], 'hosted_timeout_unknown')
        self.assertEqual(result['failureType'], 'TimeoutError')
        self.assertEqual(result['failureErrorType'], 'TimeoutError')
        self.assertEqual(result['failurePhase'], 'setup')

    def test_success_omits_exception_fields(self):
        result = self.run_fixture()
        self.assertEqual(result['status'], 'PASS')
        self.assertNotIn('failureErrorType', result)
        self.assertNotIn('failurePhase', result)

    def test_malformed_pairing_file_fails_otherwise_passing_attempt(self):
        receipt = dict(id='H_pair_text', status='passed', operationCount=1,
                       effectCount=1, reconnectCount=0, durationMs=1)
        self.assertTrue(hosted.qualified([receipt['id']], [receipt]))
        result = self.run_fixture(receipt, '{')
        self.assertEqual(result['status'], 'FAIL')
        self.assertIsNone(result['failure'])
        self.assertEqual(result['cleanupErrors'], ['pairing_diagnostic_read_JSONDecodeError'])
        self.assertIsNone(result['worldSetup'][0]['pairing'])

    def test_malformed_nested_wake_sample_is_incomplete_and_world_closes(self):
        receipt = wake_receipt()
        receipt['wakeLatencies'][0] = None
        result = self.run_fixture(receipt, '{"state":"paired"}')
        self.assertEqual(result['status'], 'FAIL')
        self.assertEqual(result['cleanupErrors'], [])
        self.assertEqual(result['worldSetup'][0]['relayEvents'], [
            {'code': 'boot_pairing_mailbox_started', 'operation': 'select'},
        ])
        self.assertEqual(len(hosted.wake_metric_lines(result['cases'][0])), 12)

    def test_retry_exports_discarded_milestones_with_attempt(self):
        import contextlib
        import io
        import json
        import tempfile
        from types import SimpleNamespace

        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            cases = ['H_pair_text']
            world = dict(cases=cases, variant=None)
            milestones = dict(relayEvents=[{'code': 'boot_pairing_mailbox_failed'}],
                              relayEventsTruncated=True)
            common = dict(cases=[], childDiagnostics=[], dartEarlyExit=None, cleanupErrors=[],
                          wallSeconds=1, phaseSeconds={})
            collision = dict(child='connector', **world, stage='child_startup')
            first = dict(common, status='FAIL', startupCollision=collision,
                         worldSetup=[dict(world, **milestones, pairing={'state': 'failed'})])
            second = dict(common, status='PASS', startupCollision=None, worldSetup=[world])
            base = SimpleNamespace(REPO=repo, machine_guard=lambda: None)
            args = SimpleNamespace(cases=cases[0], out=repo / 'reports')
            with patch.object(hosted, 'run_attempt', side_effect=[first, second]) as run, \
                 patch.dict(hosted.os.environ, {'CROSS_STACK_HOSTED_REPORT_DIR': 'evidence'}), \
                 contextlib.redirect_stdout(io.StringIO()):
                old_umask = hosted.os.umask(0o077)
                try:
                    self.assertEqual(hosted.run_hosted(base, args), 0)
                finally:
                    hosted.os.umask(old_umask)
            self.assertEqual([call.args[-1] for call in run.call_args_list], [1, 2])
            for name in ('result', 'timings'):
                exported = json.loads((repo / f'evidence/{name}.json').read_text())
                self.assertEqual(exported['worldSetup'], [world])
                self.assertEqual(exported['discardedStartupRelayMilestones'], [
                    dict(world, **milestones, attempt=1),
                ])


class WakeVerdicts(unittest.TestCase):
    def test_wake_requires_phases_and_ten_individual_burst_entry_receipts(self):
        import copy
        good = wake_receipt()
        self.assertTrue(hosted.qualified(['H_wake_latency'], [good]))
        for key, value in [('wakeLatencies', []), ('effectCount', 2), ('reconnectCount', 1), ('eventualDelivery', False), ('wakeNegotiation', 'unsupported'), ('workBudgetProfile', 'default')]:
            self.assertFalse(hosted.qualified(['H_wake_latency'], [{**good, key: value}]))
        for key, value in [('publishToEngineMs', 101), ('effects', 2), ('engineEntryMs', 999),
                           ('fetchStartMs', None), ('phaseDelayMs', 300), ('completedFetchMs', 1100),
                           ('publishToFetchMs', True)]:
            bad = copy.deepcopy(good)
            bad['wakeLatencies'][0][key] = value
            self.assertFalse(hosted.qualified(['H_wake_latency'], [bad]), key)
        bad = copy.deepcopy(good)
        bad['wakeLatencies'][0].update(engineEntryMs=3698, publishToEngineMs=2698)
        self.assertTrue(hosted.qualified(['H_wake_latency'], [bad]))

    def test_burst_rejects_missing_duplicate_and_noninteger_receipts(self):
        import copy
        good = wake_receipt()
        for key, value in [('wakeBurst', []), ('effectCount', 3)]:
            self.assertFalse(hosted.qualified(['H_wake_latency'], [{**good, key: value}]))
        for key, value in [('index', 1), ('index', False), ('publishToEngineMs', 101),
                           ('effects', 2), ('completedFetchMs', 1001), ('fetchStartMs', None)]:
            bad = copy.deepcopy(good)
            bad['wakeBurst'][0][key] = value
            self.assertFalse(hosted.qualified(['H_wake_latency'], [bad]), key)
        bad = copy.deepcopy(good)
        for index, row in enumerate(bad['wakeBurst']):
            published = 1000 + index * 3000
            row.update(publishMs=published, fetchStartMs=published + 25,
                       engineEntryMs=published + 2698, publishToEngineMs=2698)
        self.assertTrue(hosted.qualified(['H_wake_latency'], [bad]))
        bad = copy.deepcopy(good)
        bad['wakeBurst'][1].update(publishMs=999, fetchStartMs=1024, engineEntryMs=1099)
        self.assertFalse(hosted.qualified(['H_wake_latency'], [bad]))


class WakeSensitivityVerdicts(unittest.TestCase):
    def test_causal_controls_require_the_exact_contract_failure(self):
        import copy
        for mutation, phase, negotiation, profile in [
                ('wake', 'wake_negotiation', 'unsupported', None),
                ('wake-budget', 'wake_profile', 'negotiated', 'default')]:
            row = dict(id='H_wake_latency', status='failed', effectCount=0,
                       reconnectCount=0, errorType='TestFailure',
                       code='hosted_assertion_failed', phase=phase,
                       wakeNegotiation=negotiation, workBudgetProfile=profile)
            result = dict(status='FAIL', cases=[row], failure='hosted_scenarios_red',
                          failureType=None, cleanupErrors=[])
            self.assertTrue(sensitivity.wake_control_qualified(mutation, result, 1))
            for key, value in [('failure', 'hosted_timeout_unknown'),
                               ('failure', 'hosted_setup_failed'),
                               ('failure', 'connector_exited'), ('failure', None),
                               ('cleanupErrors', ['leftover_child']),
                               ('failureType', 'TimeoutError'), ('status', 'PASS'), ('cases', [])]:
                self.assertFalse(sensitivity.wake_control_qualified(mutation, {**result, key: value}, 1))
            for key, value in [('status', 'unknown'), ('errorType', 'TimeoutException'),
                               ('code', 'unrelated'), ('phase', 'burst_request_0'),
                               ('effectCount', 1), ('reconnectCount', 1),
                               ('wakeNegotiation', 'missing')]:
                bad = copy.deepcopy(result)
                bad['cases'][0][key] = value
                self.assertFalse(sensitivity.wake_control_qualified(mutation, bad, 1), key)
            self.assertFalse(sensitivity.wake_control_qualified(mutation, result, 0))
            row.update(wakeNegotiation='negotiated', workBudgetProfile='connected_connector')
            self.assertFalse(sensitivity.wake_control_qualified(mutation, result, 1))


class WakeTrend(unittest.TestCase):
    def test_slow_causal_samples_warn_in_perf_trend(self):
        import json
        import perf_trend as trend
        case = wake_receipt()
        case['wakeLatencies'][0].update(engineEntryMs=3698, publishToEngineMs=2698)
        self.assertTrue(hosted.wake_qualified(case))
        manifest = json.loads((Path(__file__).resolve().parents[2] /
                               'tool/ci/perf_trend_manifest.json').read_text())
        spec, = [row for row in manifest['measurements'] if row['id'] == 'hosted-wake-entry']
        output = '\n'.join(hosted.wake_metric_lines(case))
        samples = trend.parse_samples(spec['parser'], output, 0)
        self.assertEqual(samples, [2698] + [100] * 12)
        self.assertEqual(spec['target'], 2000)
        row = dict(spec, valid=True, samples=samples, p95=trend.percentile(samples, .95),
                   max=max(samples), runs=[{'exit_code': 0}])
        report = dict(valid=True, cpu_model='fixture', host='fixture',
                      manifest_hash='fixture', date='2026-11-15', measurements=[row])
        self.assertEqual(trend.compare(report, None),
                         ['hosted-wake-entry: product target 2000 ms exceeded'])
        self.assertTrue(row['valid'])

    def test_hosted_report_emits_each_phased_and_burst_metric(self):
        import contextlib
        import io
        import tempfile
        from types import SimpleNamespace
        case = wake_receipt()
        result = dict(status='PASS', cases=[case], wallSeconds=1, phaseSeconds={},
                      worldSetup=[], childDiagnostics=[], dartEarlyExit=None,
                      startupCollision=None, cleanupErrors=[])
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            repo = Path(tmp).resolve()
            output = io.StringIO()
            with patch.object(hosted, 'run_attempt', return_value=result), \
                 patch.dict(hosted.os.environ, {'CROSS_STACK_HOSTED_REPORT_DIR': ''}), \
                 contextlib.redirect_stdout(output):
                old_umask = hosted.os.umask(0o077)
                try:
                    code = hosted.run_hosted(
                        SimpleNamespace(REPO=repo, machine_guard=lambda: None),
                        SimpleNamespace(cases='H_wake_latency', out=repo / 'run'))
                finally:
                    hosted.os.umask(old_umask)
            self.assertEqual(code, 0)
            lines = [line for line in output.getvalue().splitlines()
                     if line.startswith('HOSTED WAKE METRIC ')]
            self.assertEqual(lines, hosted.wake_metric_lines(case))
            self.assertEqual(len(lines), 13)

    def test_slow_sample_still_requires_ordering_and_derived_deltas(self):
        sample = dict(completedFetchMs=0, publishMs=1000, fetchStartMs=1025,
                      engineEntryMs=3698, publishToFetchMs=25, publishToEngineMs=2698, effects=1)
        self.assertTrue(hosted.wake_sample_qualified(sample))
        for changes in [dict(completedFetchMs=1001), dict(fetchStartMs=999, publishToFetchMs=-1),
                        dict(fetchStartMs=3699, publishToFetchMs=2699),
                        dict(publishToFetchMs=26), dict(publishToEngineMs=2697), dict(effects=2)]:
            self.assertFalse(hosted.wake_sample_qualified({**sample, **changes}), changes)


class HostedContracts(unittest.TestCase):
    def test_survivor_diagnostic_uses_only_process_group_ownership(self):
        owner = {'child': 'relay', 'cases': ['H_pair_text'], 'variant': None}
        for group, session in [(123, 456), (456, 123)]:
            with patch.object(Path, 'read_text', return_value=f'789 (private command) S 1 {group} {session} 0'):
                self.assertEqual(hosted.survivor_diagnostic(789, {123: owner}),
                                 {'pid': 789, **owner})
        with patch.object(Path, 'read_text', side_effect=FileNotFoundError):
            self.assertEqual(hosted.survivor_diagnostic(789, {}),
                             {'pid': 789, 'child': 'unknown'})

    def test_guest_requires_proof_only_admission_and_one_effect(self):
        good = dict(id='H_guest_pair_text', status='passed', operationCount=1,
                    effectCount=1, reconnectCount=0, durationMs=10,
                    accountVerifications=0, guestAdmissionProofs=2)
        self.assertTrue(hosted.qualified(['H_guest_pair_text'], [good]))
        for key, value in [('accountVerifications', 1), ('accountVerifications', None),
                           ('accountVerifications', False),
                           ('guestAdmissionProofs', 0), ('guestAdmissionProofs', None),
                           ('effectCount', 0), ('effectCount', 2)]:
            self.assertFalse(hosted.qualified(['H_guest_pair_text'], [{**good, key: value}]))

    def test_strict_verdict_requires_every_case_and_receipt(self):
        good = [wake_receipt() if case == 'H_wake_latency' else
                dict(id=case, status='passed', operationCount=1, effectCount=1,
                     reconnectCount=0, durationMs=10,
                     **({'accountVerifications': 0, 'guestAdmissionProofs': 2}
                        if case == 'H_guest_pair_text' else {}))
                for case in hosted.IDS]
        self.assertTrue(hosted.qualified(hosted.IDS, good))
        self.assertFalse(hosted.qualified(hosted.IDS, good[:-1]))
        self.assertFalse(hosted.qualified(hosted.IDS, good[:-1] + [good[0]]))
        for status in ['failed', 'skip', 'known_failure', 'unknown', 'timedOut']:
            self.assertFalse(hosted.qualified(hosted.IDS, good[:-1] + [{**good[-1], 'status': status}]))
        self.assertFalse(hosted.qualified(hosted.IDS, good, cleanup=['leftover_child']))
        self.assertFalse(hosted.qualified(hosted.IDS, good, failure='timeout'))
        self.assertFalse(hosted.qualified(hosted.IDS, good[:-1] + [dict(id=good[-1]['id'], status='passed')]))

    def test_gate_cache_paths_are_used_without_installing(self):
        with patch.dict('os.environ', {'UNBOUND_HERMES_STOCK': '/cache/hermes'}, clear=True), patch.object(Path, 'exists', return_value=True):
            self.assertEqual(hosted.stock_paths(), (Path('/cache/hermes/source'), Path('/cache/hermes/venv/bin/python')))
        with patch.dict('os.environ', {'UNBOUND_TEST_HERMES_UPSTREAM': '/source', 'UNBOUND_TEST_HERMES_PYTHON': '/python'}, clear=True), patch.object(Path, 'exists', return_value=True):
            self.assertEqual(hosted.stock_paths(), (Path('/source'), Path('/python')))

    def test_explicit_missing_cache_does_not_fall_back_to_local_artifacts(self):
        with patch.dict('os.environ', {'UNBOUND_HERMES_STOCK': '/missing/hermes'}, clear=True), patch.object(Path, 'exists', return_value=False):
            self.assertEqual(hosted.stock_paths(), (Path('/missing/hermes/source'), Path('/missing/hermes/connector-venv/bin/python')))

    def test_missing_default_cache_does_not_select_developer_artifacts(self):
        with patch.dict('os.environ', {}, clear=True), patch.object(Path, 'exists', return_value=False):
            self.assertEqual(hosted.stock_paths(), (
                Path('/opt/hostedtoolcache/unboundchat/hermes-stock/source'),
                Path('/opt/hostedtoolcache/unboundchat/hermes-stock/connector-venv/bin/python')))

    def test_empty_optional_overrides_still_use_the_prepared_cache(self):
        with patch.dict('os.environ', {'HERMES_STOCK_CACHE_ROOT': '/prepared', 'UNBOUND_TEST_HERMES_PYTHON': '', 'UNBOUND_TEST_HERMES_UPSTREAM': ''}, clear=True), patch.object(Path, 'exists', return_value=True):
            self.assertEqual(hosted.stock_paths(), (Path('/prepared/source'), Path('/prepared/venv/bin/python')))

    def test_boolean_operation_counts_are_not_integer_receipts(self):
        row = dict(id='H_pair_text', status='passed', operationCount=True,
                   effectCount=1, reconnectCount=0, durationMs=10)
        self.assertFalse(hosted.qualified(['H_pair_text'], [row]))


class SplitReceipts(unittest.TestCase):
    def part(self, variant, status='passed'):
        return dict(id='H_file_then_text', variant=variant, status=status,
                    operationCount=3, effectCount=3, reconnectCount=0,
                    durationMs=10, verifiedFiles=1)

    def test_both_independent_file_transactions_are_required(self):
        selected = ['H_file_then_text']
        for rows in [[self.part('document')],
                     [self.part('document'), self.part('document')]]:
            self.assertEqual(hosted.combine_receipts(selected, rows), [])
        combined = hosted.combine_receipts(selected, [self.part('document'), self.part('png')])
        self.assertTrue(hosted.qualified(selected, combined))
        self.assertEqual(combined[0]['verifiedFiles'], 2)
        self.assertEqual(combined[0]['effectCount'], 6)
        for status in ['failed', 'unknown', 'skip']:
            combined = hosted.combine_receipts(selected, [self.part('document'), self.part('png', status)])
            self.assertFalse(hosted.qualified(selected, combined))
            if status == 'unknown':
                self.assertEqual(combined[0]['status'], 'unknown')
            else:
                self.assertEqual(combined[0]['status'], 'failed')


class WorkspaceIsolation(unittest.TestCase):
    def test_snapshot_owns_generated_bytes_and_preserves_its_own_warm_cache(self):
        import json
        import tempfile
        import workspace
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            root = Path(tmp).resolve()
            repo, target = root / 'repo', root / 'snapshot'
            files = {
                'lib/model.g.dart': 'original', 'assets/a': 'asset',
                'packages/plugin/lib/p.dart': 'plugin',
                'test/unit/services/e2e/cross_stack/hosted_test.dart': 'test',
                'test/unit/services/e2e/cross_stack/hosted_readd.dart': 'readd',
                'test/unit/services/e2e/cross_stack/live_app.dart': 'adapter',
                'test/flutter_test_config.dart': 'config',
                'test/helpers/deployment_fixtures.dart': 'fixtures',
                'test/helpers/public_copy.dart': 'copy',
                'pubspec.yaml': 'name: unboundchat', 'pubspec.lock': 'lock',
                '.dart_tool/package_config.json': json.dumps({'packages': [
                    {'name': 'unboundchat', 'rootUri': '../'},
                    {'name': 'plugin', 'rootUri': '../packages/plugin'},
                    {'name': 'dependency', 'rootUri': 'file:///prepared/dependency'},
                ]}),
            }
            for name, data in files.items():
                path = repo / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(data)
            workspace.prepare(repo, target)
            (target / 'lib/model.g.dart').write_text('generated elsewhere')
            self.assertEqual((repo / 'lib/model.g.dart').read_text(), 'original')
            (target / 'build').mkdir()
            (target / 'build/cache').write_text('warm')
            workspace.prepare(repo, target)
            self.assertEqual((target / 'build/cache').read_text(), 'warm')
            packages = json.loads((target / '.dart_tool/package_config.json').read_text())['packages']
            self.assertEqual(packages[0]['rootUri'], target.as_uri() + '/')
            self.assertEqual(packages[1]['rootUri'], (target / 'packages/plugin').as_uri())
            self.assertEqual(packages[2]['rootUri'], 'file:///prepared/dependency')

    def test_snapshot_holds_every_file_its_tests_import(self):
        import json
        import re
        import tempfile
        import workspace
        directive = re.compile(r"""^(?:import|export|part)\s+['"]([^'"]+)['"]""", re.M)
        source = Path(__file__).resolve().parents[2]
        # Outside the checkout: the link below would send other walkers in circles.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            repo, target = root / 'repo', root / 'snapshot'
            # The real tests, so a new import in any copied file is seen here.
            repo.mkdir()
            (repo / 'test').symlink_to(source / 'test')
            (repo / '.dart_tool').mkdir()
            (repo / '.dart_tool/package_config.json').write_text(json.dumps({'packages': []}))
            workspace.prepare(repo, target)
            copied = sorted((target / 'test').rglob('*.dart'))
            relative = [(path, uri) for path in copied
                        for uri in directive.findall(path.read_text())
                        if not uri.startswith(('dart:', 'package:'))]
            self.assertIn((target / 'test/flutter_test_config.dart', 'helpers/public_copy.dart'), relative)
            missing = [f'{path.relative_to(target)} -> {uri}' for path, uri in relative
                       if not (path.parent / uri).is_file()]
            self.assertEqual(missing, [])


if __name__ == '__main__':
    unittest.main()
