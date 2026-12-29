# SPDX-License-Identifier: MIT
"""Strict hosted qualification with private state under the checkout's build tree."""
from collections import deque
import json
import fcntl
import math
import os
import re
from pathlib import Path
import shutil
import signal
import tempfile
import time
import threading
import ssl
import sys
import subprocess
from urllib.request import build_opener, HTTPSHandler, ProxyHandler
from urllib.parse import urlparse
from diagnostics import ChildExited, ERROR_TYPES, dart_early_exit
from ports import PortInUse
from wake_diagnostics import format_wake, observe_wake_host, finish_wake_host

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'tool/ci'))
from failure_artifacts import private_failure_directory

IDS = ['H_pair_text', 'H_guest_pair_text', 'H_file_then_text', 'H_user_media_echo',
       'H_long_stream_then_next', 'H_relay_rejection_recovers', 'H_title_then_text',
       'H_agent_file_to_app', 'H_reconnect', 'H_restart_pending_send', 'H_wake_latency']
IDS += ['H_readd_qa205', 'H_readd_local_remove_qr']


def connector_restart_source(repo):
    """Reuse fixture observers but start production core from saved enrollment."""
    source = (repo / 'connector/test/cross-stack/hosted-service.ts').read_text()
    source = source.replace('../../src/', str(repo / 'connector/src') + '/')
    start = source.index('writeFileSync(configPath, JSON.stringify(')
    end = source.index('const codes: string[]', start)
    source = source[:start] + source[end:]
    start = source.index('const installed = await runCli(')
    end = source.index('\nHostedE2ERuntime.start = startHosted;', start)
    startup = '''const saved = JSON.parse(readFileSync(configPath, "utf8"));
const witness = JSON.parse(readFileSync(join(root, "witness.json"), "utf8"));
config = { ...saved, bootPairFile: join(root, "connector/boot-pair.json"), e2e: { ...saved.e2e, witness } };
running = await core.startConnector(config);
'''
    return source[:start] + startup + source[end:]


def wake_sample_qualified(row):
    return (all(type(row.get(key)) is int for key in
                ['publishMs', 'fetchStartMs', 'engineEntryMs', 'completedFetchMs',
                 'publishToFetchMs', 'publishToEngineMs', 'effects']) and
            row['completedFetchMs'] <= row['publishMs'] <= row['fetchStartMs'] <= row['engineEntryMs'] and
            row['publishToFetchMs'] == row['fetchStartMs'] - row['publishMs'] and
            row['publishToEngineMs'] == row['engineEntryMs'] - row['publishMs'] and
            row['effects'] == 1)


def wake_metric_lines(case):
    """Content-free per-entry measurements; targets belong to the trend job."""
    return ['HOSTED WAKE METRIC ' + json.dumps(
        {'phase': phase, 'index': index, 'publishToEngineMs': row['publishToEngineMs']},
        separators=(',', ':'))
        for phase, key in [('phased', 'wakeLatencies'), ('burst', 'wakeBurst')]
        for index, row in enumerate(case[key] if isinstance(case.get(key), list) else [])
        if isinstance(row, dict) and type(row.get('publishToEngineMs')) is int]


def wake_qualified(case):
    samples = case.get('wakeLatencies', [])
    burst = case.get('wakeBurst', [])
    return (case.get('effectCount') == 13 and case.get('reconnectCount') == 0 and
            case.get('eventualDelivery') is True and case.get('wakeNegotiation') == 'negotiated' and case.get('workBudgetProfile') == 'connected_connector' and
            isinstance(samples, list) and len(samples) == 3 and
            all(isinstance(row, dict) and wake_sample_qualified(row) for row in samples) and
            all(any(row.get('phaseDelayMs') == delay for row in samples) for delay in (0, 300, 900)) and
            isinstance(burst, list) and len(burst) == 10 and
            all(isinstance(row, dict) and type(row.get('index')) is int and
                row['index'] == index and wake_sample_qualified(row)
                for index, row in enumerate(burst)) and
            all(burst[index]['publishMs'] >= burst[index - 1]['engineEntryMs'] for index in range(1, 10)))


def qualified(selected, receipts, failure=None, cleanup=None):
    return (failure is None and not cleanup and
            len(receipts) == len(selected) and
            {case['id'] for case in receipts} == set(selected) and
            all(case['status'] == 'passed' and
                all(type(case.get(key)) is int and case[key] >= 0 for key in
                    ['operationCount', 'effectCount', 'reconnectCount', 'durationMs'])
                and (case['id'] != 'H_wake_latency' or wake_qualified(case))
                and (case['id'] != 'H_guest_pair_text' or
                     type(case.get('accountVerifications')) is int and
                     case['accountVerifications'] == 0 and
                     type(case.get('guestAdmissionProofs')) is int and
                     case['guestAdmissionProofs'] >= 2 and case['effectCount'] == 1)
                and (not case['id'].startswith('M') or
                     add_matrix_qualified(case))
                for case in receipts))


def add_matrix_qualified(case):
    required = {f'I{i}' for i in range(1, 8)}
    checked = set(case.get('checkedInvariants', []))
    return (required <= checked <= (required | {'coverage', 'setup'})
            and case.get('violations') == []
            and type(case.get('chatReplies')) is int and case['chatReplies'] >= 2
            and type(case.get('outcomeBoundMs')) is int and 0 < case['outcomeBoundMs'] <= 60000
            and bool(case.get('observations')) and bool(case.get('statusReadsByAttempt')))


def owned_survivors(groups):
    alive = []
    for path in Path('/proc').glob('[0-9]*/stat'):
        try:
            fields = path.read_text().rsplit(')', 1)[1].split()
        except (FileNotFoundError, ProcessLookupError):
            continue
        if fields[0] != 'Z' and (int(fields[2]) in groups or int(fields[3]) in groups):
            alive.append(int(path.parent.name))
    return alive


def survivor_diagnostic(pid, owners):
    """Identify ownership without reading argv, paths or environment values."""
    try:
        fields = (Path('/proc') / str(pid) / 'stat').read_text().rsplit(')', 1)[1].split()
        owner = owners.get(int(fields[2])) or owners.get(int(fields[3]))
    except (FileNotFoundError, ProcessLookupError):
        owner = None
    return {'pid': pid, **(owner or {'child': 'unknown'})}


def stock_paths():
    cache = Path(os.environ.get('UNBOUND_HERMES_STOCK', os.environ.get('HERMES_STOCK_CACHE_ROOT',
        str(Path(os.environ.get('RUNNER_TOOL_CACHE', '/opt/hostedtoolcache')) / 'unboundchat/hermes-stock'))))
    source = Path(os.environ.get('UNBOUND_TEST_HERMES_UPSTREAM') or str(cache / 'source'))
    python = Path(os.environ.get('UNBOUND_TEST_HERMES_PYTHON') or str(cache / 'venv/bin/python'))
    if not os.environ.get('UNBOUND_TEST_HERMES_PYTHON') and not python.exists():
        python = cache / 'connector-venv/bin/python'
    return source, python


def combine_receipts(selected, found):
    files = [row for row in found if row['id'] == 'H_file_then_text']
    if not any('variant' in row for row in files):
        return found
    others = [row for row in found if row['id'] != 'H_file_then_text']
    if len(files) != 2 or {row.get('variant') for row in files} != {'document', 'png'}:
        return others  # A missing part is unknown, never partial qualification.
    good = qualified(['document', 'png'], [{**row, 'id': row['variant']} for row in files])
    merged = {'id': 'H_file_then_text', 'status': 'passed' if good else 'unknown' if any(row['status'] == 'unknown' for row in files) else 'failed',
              'parts': files, 'durationMs': max(row['durationMs'] for row in files),
              **{key: sum(row[key] for row in files) for key in ['operationCount', 'effectCount', 'reconnectCount']},
              'verifiedFiles': sum(row.get('verifiedFiles', 0) for row in files)}
    for key in ['productionCodes', 'observedRegressionCodes']:
        merged[key] = sorted({code for row in files for code in row.get(key, [])})
    return others + [merged]


def unfinished_receipts(selected, receipts, worlds):
    """Retain only phase codes/counts, including split worlds still in flight."""
    completed = {row['id'] for row in receipts}
    missing = []
    for case in selected:
        if case in completed:
            continue
        parts = []
        for world in worlds:
            if case not in world.cases:
                continue
            path = world.root / 'hosted-progress.json'
            row = json.loads(path.read_text()).get(case) if path.exists() else None
            progress = {'phase': 'not_started', 'elapsedMs': 0, 'phaseMs': {}}
            if row is not None:
                progress = {key: row[key] for key in ['phase', 'elapsedMs', 'phaseMs']}
                progress['sinceProgressMs'] = max(0, round((time.time() - path.stat().st_mtime) * 1000))
            if world.variant:
                progress['variant'] = world.variant
            parts.append(progress)
        missing.append({'id': case, 'status': 'unknown', 'code': 'case_not_completed',
                        'progress': parts or [{'phase': 'not_started', 'elapsedMs': 0, 'phaseMs': {}}]})
    return missing


RELAY_MAILBOX_OPERATIONS = {
    'grant', 'reserve', 'server', 'announce', 'reject', 'poll', 'challenge',
    'select', 'result', 'cancel', 'unsupported',
}
RELAY_MAILBOX_EVENT_CAP = 128
RELAY_LOG_ANSI = re.compile(rb'\x1b\[[0-9;]*m')
RELAY_RELOAD_EVENTS = {
    b'Reloading local server...': 'relay_reload_started',
    b'Local server updated and ready': 'relay_reload_ready',
}


def finite_nonnegative(value):
    return (type(value) is int and value >= 0 or
            type(value) is float and math.isfinite(value) and value >= 0)


def load_average_1m():
    try:
        fields = Path('/proc/loadavg').read_text().split()
        value = float(fields[0]) if fields else None
        return value if finite_nonnegative(value) else None
    except (OSError, ValueError):
        return None


def fixed_token(value, allowed):
    return value if type(value) is str and value in allowed else None


def mailbox_relay_event(line):
    line = RELAY_LOG_ANSI.sub(b'', line).strip()
    marker = RELAY_RELOAD_EVENTS.get(line.removeprefix('⎔ '.encode()))
    if marker is not None:
        return {'code': marker}
    if not line.startswith(b'{') or b'boot_pairing_mailbox_' not in line:
        return None
    try:
        row = json.loads(line)
    except (ValueError, RecursionError):
        return None
    if type(row) is not dict:
        return None
    code = row.get('code')
    if code == 'boot_pairing_mailbox_failed':
        return {'code': code}
    if code not in ('boot_pairing_mailbox_started', 'boot_pairing_mailbox_ok'):
        return None
    operation = fixed_token(row.get('operation'), RELAY_MAILBOX_OPERATIONS)
    if operation is None:
        return None
    event = {'code': code, 'operation': operation}
    if code == 'boot_pairing_mailbox_ok' and finite_nonnegative(row.get('elapsedMs')):
        event['elapsedMs'] = row['elapsedMs']
    return event


def scan_mailbox_relay_log(path, cutoffs, keep_events):
    """One byte-ordered pass for milestones and all private failure cutoffs."""
    events = deque(maxlen=RELAY_MAILBOX_EVENT_CAP)
    truncated = False
    reloads = 0
    position = 0
    pending = sorted(cutoffs, reverse=True)
    counts = dict.fromkeys(cutoffs)
    try:
        with path.open('rb') as log:
            for line in log:
                position += len(line)
                while pending and pending[-1] < position:
                    counts[pending.pop()] = reloads
                if not keep_events and not pending:
                    break
                if not line.endswith(b'\n'):
                    break
                event = mailbox_relay_event(line)
                if event is None:
                    continue
                if event['code'] == 'relay_reload_started':
                    reloads += 1
                if keep_events:
                    truncated |= len(events) == RELAY_MAILBOX_EVENT_CAP
                    events.append(event)
            for cutoff in pending:
                if cutoff == position:
                    counts[cutoff] = reloads
    except OSError:
        return None, None, dict.fromkeys(cutoffs)
    return list(events), truncated, counts


def project_mailbox_last_failure(row):
    exception = fixed_token(row.get('exceptionClass'), {
        'socket_exception', 'http_exception', 'handshake_exception',
        'dio_connection_error', 'dio_unknown', 'timeout', 'other',
    })
    stage = fixed_token(row.get('stage'), {'connect', 'headers', 'body'})
    source = fixed_token(row.get('stageSource'), {
        'tls_handshake', 'adapter_connect', 'adapter_receive_timeout',
        'http_parser', 'response_stream', 'unobserved',
    })
    return {
        'exceptionClass': exception or 'other',
        'errno': row['errno'] if type(row.get('errno')) is int else None,
        'stage': stage,
        'stageSource': source or 'unobserved',
        'priorSameRouteOkAgeMs': row['priorSameRouteOkAgeMs']
        if type(row.get('priorSameRouteOkAgeMs')) is int and row['priorSameRouteOkAgeMs'] >= 0 else None,
        'loadAvg1mAtFailure': row['loadAvg1mAtFailure']
        if finite_nonnegative(row.get('loadAvg1mAtFailure')) else None,
        'relayReloadStartsBeforeFailureSample': None,
    }


def project_pairing_snapshot(snapshot):
    """Keep Dart's snapshot and project only the new failure sample for export."""
    cutoffs = {}
    if not isinstance(snapshot, dict) or not isinstance(snapshot.get('operations'), dict):
        return snapshot, cutoffs
    operations = dict(snapshot['operations'])
    for operation, row in operations.items():
        if not isinstance(row, dict) or 'lastFailure' not in row:
            continue
        failure = row['lastFailure']
        projected = dict(row)
        if isinstance(failure, dict):
            projected['lastFailure'] = project_mailbox_last_failure(failure)
            cutoff = failure.get('relayLogCutoffBytes')
            if type(cutoff) is int and cutoff >= 0:
                cutoffs[operation] = cutoff
        else:
            projected.pop('lastFailure')
        operations[operation] = projected
    return {**snapshot, 'operations': operations}, cutoffs


def world_setup_diagnostics(world, receipts, dart_timings, pairing_snapshot, *, startup_incomplete=False):
    pairing, cutoffs = project_pairing_snapshot(pairing_snapshot)
    result = {'cases': world.cases, 'variant': world.variant, **world.timings,
              'dartMs': dart_timings, 'pairing': pairing}
    try:
        complete = (not startup_incomplete and isinstance(pairing, dict) and pairing.get('state') == 'paired'
                    and qualified(world.cases, receipts))
    except (AttributeError, KeyError, TypeError, ValueError):
        complete = False
    if not complete or cutoffs:
        events, truncated, reloads = scan_mailbox_relay_log(
            world.root / 'relay.log', set(cutoffs.values()), not complete)
        if not complete:
            result.update(relayEvents=events, relayEventsTruncated=truncated)
        for operation, cutoff in cutoffs.items():
            pairing['operations'][operation]['lastFailure'][
                'relayReloadStartsBeforeFailureSample'] = reloads[cutoff]
    return result


READD_IDS = ('H_readd_qa205', 'H_readd_local_remove_qr')
# Fixed classes of the hosted worker's per-endpoint upgrade refusals.
READD_REFUSAL_CLASSES = ('newB', 'oldB', 'a', 'connector')
# The relay's own rejection line (relay/src/mailbox/transport.ts rejectAuth),
# in its key order. Only the fixed reason token and the stage are kept.
RELAY_AUTH_REJECTED = re.compile(
    r'"code":"mailbox\.auth\.rejected","reason":"([a-z_]{1,48})","stage":"(challenge|proof)"')
RELAY_AUTH_KEY = re.compile(r'[a-z_]{1,48}/(challenge|proof)')


def relay_auth_rejections(text):
    """Count relay auth rejections as {"<reason>/<stage>": n}; nothing else."""
    counts = {}
    for reason, stage in RELAY_AUTH_REJECTED.findall(text):
        key = f'{reason}/{stage}'
        counts[key] = counts.get(key, 0) + 1
    return counts


def relay_auth_verdict(case, rejected):
    """A re-add 401 is expected only as the relay's device_not_member."""
    refusals = sum(row.get('refusals', 0) for row in case.get('reachable', {}).values()
                   if type(row.get('refusals')) is int)
    if case.get('connectRefusal') == 'http_401':
        # A 401 seen only by the exception (no wait counted it) needs one too.
        refusals = max(refusals, 1)
    if not refusals:
        return None
    other = [key for key in rejected if key.endswith('/challenge') and key != 'device_not_member/challenge']
    if other or rejected.get('device_not_member/challenge', 0) < refusals:
        return 'hosted_auth_rejected_unexpected'
    return None


def annotate_relay_auth(receipts, worlds, serial):
    """Read each re-add world's relay.log once, after the run.

    A parallel run gives every re-add case its own world, so its log belongs
    to that case. --hosted-serial shares one world (and log) between cases;
    there the check is skipped and the receipt says so.
    """
    for world in worlds:
        cases = [case for case in getattr(world, 'cases', []) if case in READD_IDS]
        if not cases:
            continue
        rows = [row for row in receipts if row['id'] in cases]
        if serial or len(world.cases) != 1:
            for row in rows:
                row['relayAuthCheck'] = 'skipped_shared_world'
            continue
        path = world.root / 'relay.log'
        rejected = relay_auth_rejections(path.read_text(errors='replace')) if path.exists() else {}
        for row in rows:
            row['relayAuthRejected'] = rejected
            if type(row.get('worker401Total')) is int:
                # Cross-check only: never a verdict. Proof-stage rejections
                # come after the 101, so the worker cannot see them.
                same = rejected.get('device_not_member/challenge', 0) == row['worker401Total']
                row['relayAuthCrossCheck'] = 'match' if same else 'mismatch'
            code = relay_auth_verdict(row, rejected)
            if code:
                row['relayAuthCode'] = code
                # Never replace the harness's own failure code.
                if row['status'] == 'passed':
                    row.update(status='failed', code=code)


def case_summary(case):
    """Small projection: never include bodies, log lines, IDs from wire or errors."""
    waiting = {'owner': None, 'joiner': None}
    for rows in case.get('receiptDiagnostics', {}).values():
        for row in rows:
            if row.get('side') in ('owner', 'joiner') and 'waitingFor' in row:
                waiting[row['side']] = row['waitingFor']
    summary = {key: case[key] for key in ('id', 'status', 'variant') if key in case}
    if type(case.get('code')) is str and re.fullmatch(r'[a-z0-9_]{1,64}', case['code']):
        summary['code'] = case['code']
    progress = case.get('progress', [])
    current = progress[0] if len(progress) == 1 else {}
    summary.update(phase=case.get('phase', current.get('phase', 'complete' if case['status'] == 'passed' else 'unknown')),
                   phaseMs=case.get('phaseMs', current.get('phaseMs', {})), waitingFor=waiting,
                   delivery={key: case[key] for key in
                             ('operationCount', 'effectCount', 'reconnectCount', 'storedReceipts',
                              'blobReserveBefore', 'blobReserveAfter',
                              'blobReservedBefore', 'blobReservedAfter',
                              'connectorBlobReserves', 'connectorBlobPuts')
                             if type(case.get(key)) is int})
    for key in ('productionCodes', 'relayErrorCodes'):
        if isinstance(case.get(key), list):
            summary[key] = sorted({
                code for code in case[key]
                if type(code) is str and re.fullmatch(r'[a-z0-9_]{1,64}', code)
            })[:16]
    if 'replyObservation' in case:
        observation = case['replyObservation']
        summary['reply'] = {key: observation[key] for key in
                            ('waitingFor', 'relayAccepted', 'connectorDelivered', 'appReceived')
                            if key in observation}
    # Re-add reachability: fixed buckets and counts only.
    if type(case.get('connectRefusal')) is str and re.fullmatch(r'[a-z0-9_]{1,16}', case['connectRefusal']):
        summary['connectRefusal'] = case['connectRefusal']
    # Why a connect failed: fixed words, a type name and bare file:line only.
    if type(case.get('connectFailure')) is str and re.fullmatch(r'[a-z_]{1,24}', case['connectFailure']):
        summary['connectFailure'] = case['connectFailure']
    if type(case.get('errorType')) is str and re.fullmatch(r'[A-Za-z_]{1,48}', case['errorType']):
        summary['errorType'] = case['errorType']
    if isinstance(case.get('failureLocations'), list):
        summary['failureLocations'] = [
            location for location in case['failureLocations']
            if type(location) is str and re.fullmatch(r'[a-z0-9_]{1,64}\.dart:[0-9]{1,6}', location)][:6]
    if isinstance(case.get('reachable'), dict):
        summary['reachable'] = {operation: {key: row[key] for key in ('ms', 'refusals') if type(row.get(key)) is int}
                                for operation, row in case['reachable'].items()
                                if operation in ('initial', 'reenrollment') and isinstance(row, dict)}
    if isinstance(case.get('relayAuthRejected'), dict):
        summary['relayAuthRejected'] = {key: value for key, value in case['relayAuthRejected'].items()
                                        if RELAY_AUTH_KEY.fullmatch(key) and type(value) is int}
    if isinstance(case.get('refusalClasses'), dict):
        summary['refusalClasses'] = {
            name: {status: count for status, count in row.items()
                   if re.fullmatch(r'[1-5][0-9]{2}', str(status)) and type(count) is int}
            for name, row in case['refusalClasses'].items()
            if name in READD_REFUSAL_CLASSES and isinstance(row, dict)}
    if type(case.get('worker401Total')) is int:
        summary['worker401Total'] = case['worker401Total']
    if case.get('relayAuthCrossCheck') in ('match', 'mismatch'):
        summary['relayAuthCrossCheck'] = case['relayAuthCrossCheck']
    if isinstance(case.get('heldProbe'), dict):
        summary['heldProbe'] = {key: value for key, value in case['heldProbe'].items()
                                if key in ('added', 'conversationRoot', 'gateway') and type(value) is bool}
    if isinstance(case.get('registerHold'), dict):
        summary['registerHold'] = {key: value for key, value in case['registerHold'].items()
                                   if (key in ('heldFrames', 'heldMs') and type(value) is int)
                                   or (key in ('expired', 'heldAtRefusal', 'epochMatches') and type(value) is bool)}
    if type(case.get('registerHoldVerdict')) is str and re.fullmatch(r'qa205_[a-z_]{1,48}', case['registerHoldVerdict']):
        summary['registerHoldVerdict'] = case['registerHoldVerdict']
    if 'progress' in case:
        summary['progress'] = case['progress']
    if 'parts' in case:
        summary['parts'] = [case_summary(part) for part in case['parts']]
    return summary


def failure_summary(cases):
    return '\n'.join('HOSTED CASE ' + json.dumps(case_summary(case), separators=(',', ':'))
                     for case in cases)


def run_hosted(base, args):
    selected = args.cases.split(',') if args.cases else IDS
    if len(set(selected)) != len(selected) or not set(selected) <= set(IDS):
        raise RuntimeError('invalid_hosted_case_selection')
    base.machine_guard()
    started = time.monotonic()
    deadline = started + 465
    os.umask(0o077)
    scratch = base.REPO / 'build/cross-stack-hosted'
    scratch.mkdir(parents=True, exist_ok=True)
    parent = (args.out or Path(tempfile.mkdtemp(prefix='unbound-xstack-', dir=scratch))).resolve()
    if not parent.is_relative_to(base.REPO):
        raise RuntimeError('hosted_output_must_be_inside_repo')
    parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if parent.stat().st_mode & 0o077 or parent.stat().st_uid != os.getuid():
        raise RuntimeError('hosted_output_not_private')
    diagnostics = []
    early_exits = []
    retries = []
    discarded_milestones = []
    attempt = 1
    while True:
        result = run_attempt(base, args, selected, parent, scratch, started, deadline, attempt)
        diagnostics.extend(result['childDiagnostics'])
        if result['dartEarlyExit'] is not None:
            early_exits.append({'attempt': attempt, **result['dartEarlyExit']})
        collision = result.pop('startupCollision')
        # A single Flutter owner holds URLs and pairing authority for all
        # worlds. Restart its cohort, with fresh worlds/ports, rather than
        # replaying a consumed invitation or leaving it pointing at old ports.
        if collision and not retries and not result['cleanupErrors'] and time.monotonic() < deadline:
            retry = {'code': 'startup_address_in_use_retry', 'attempt': attempt, **collision,
                     'scope': 'shared_flutter_cohort'}
            retries.append(retry)
            discarded_milestones.extend(
                {'attempt': attempt, **{key: world[key] for key in
                 ('cases', 'variant', 'relayEvents', 'relayEventsTruncated')}}
                for world in result['worldSetup'] if 'relayEvents' in world)
            print('HOSTED RETRY ' + json.dumps(retry), flush=True)
            attempt += 1
            continue
        break
    retry_evidence = {'discardedStartupRelayMilestones': discarded_milestones} if discarded_milestones else {}
    result.update(retry_evidence)
    result['childDiagnostics'] = diagnostics
    result['dartEarlyExits'] = early_exits
    result['startupRetries'] = retries
    result['attempts'] = attempt
    (parent / 'result.json').write_text(json.dumps(result, indent=2) + '\n')
    # Only these two content-free files are eligible for workflow upload.
    evidence_dir = os.environ.get('CROSS_STACK_HOSTED_REPORT_DIR')
    if evidence_dir:
        destination = (base.REPO / evidence_dir).resolve()
        if not destination.is_relative_to(base.REPO):
            raise RuntimeError('hosted_output_must_be_inside_repo')
        destination.mkdir(parents=True, exist_ok=True)
        (destination / 'result.json').write_text(json.dumps(result, indent=2) + '\n')
        (destination / 'timings.json').write_text(json.dumps({
            'wallSeconds': result['wallSeconds'], 'phaseSeconds': result['phaseSeconds'],
            'worldSetup': result['worldSetup'],
            **retry_evidence,
            'cases': [case_summary(case) for case in result['cases']],
        }, indent=2) + '\n')
    if result['status'] != 'PASS':
        # Reuse stock's protected persistent destination. The report embeds
        # sanitized case/child evidence; keys, QR codes and raw logs stay private.
        try:
            artifact = private_failure_directory(parent, parent, 'unboundchat-hosted-failure.')
            target = artifact / 'result.json'
            with target.open('x') as stream:
                os.chmod(target, 0o600)
                stream.write(json.dumps(result, indent=2) + '\n')
                stream.flush()
                os.fsync(stream.fileno())
            print(json.dumps({'qualification': 'hosted_failure_retention', 'retained': True,
                              'artifactBasename': artifact.name}), flush=True)
        except (OSError, ValueError) as error:
            print(json.dumps({'qualification': 'hosted_failure_retention', 'retained': False,
                              'failureCategory': type(error).__name__}), flush=True)
    for diagnostic in diagnostics:
        print('HOSTED CHILD ' + json.dumps(diagnostic), flush=True)
    for summary in early_exits:
        print('HOSTED DART EARLY EXIT ' + json.dumps(summary), flush=True)
    print(f'CROSS_STACK HOSTED {result["status"]}: cases={len(result["cases"])}; wall={result["wallSeconds"]}s; report={parent / "result.json"}', flush=True)
    for receipt in result['cases']:
        if receipt['id'] != 'H_wake_latency':
            print(json.dumps(receipt), flush=True)
    if result['status'] != 'PASS':
        # Keep compact evidence last so the gate's bounded tail retains every case.
        print(failure_summary(result['cases']), flush=True)
    for receipt in result['cases']:
        if receipt['id'] == 'H_wake_latency':
            for line in wake_metric_lines(receipt):
                print(line, flush=True)
            print(format_wake(receipt), flush=True)
    return 0 if result['status'] == 'PASS' else 1


def run_attempt(base, args, selected, parent, scratch, started, deadline, attempt):
    from concurrent.futures import ThreadPoolExecutor
    from workspace import prepare

    worlds = []
    receipts = []
    failure = None
    failure_type = None
    failure_details = {}
    failure_phase = 'setup'
    cleanup = []
    phases = {}
    child_exits = {}
    diagnostics = []
    startup_collision = None
    setting_up = True
    setup = []
    passed = False
    coordinator = None
    dart_started = None
    early_exit = None
    workspace_lock = None
    tls_lock = threading.Lock()
    tls_material = []

    def remaining():
        if time.monotonic() >= deadline:
            raise TimeoutError('hosted_hard_limit_unknown')
        return max(.1, deadline - time.monotonic())

    def initialize(group):
        load_at_start = load_average_1m()
        cases, variant = group
        watch = time.monotonic()
        world = base.World(parent)
        with tls_lock:
            if not tls_material:
                tls_material.extend((world.root / name).read_bytes() for name in ['tls.key', 'tls.crt'])
            else:
                for name, data in zip(['tls.key', 'tls.crt'], tls_material):
                    (world.root / name).write_bytes(data)
                world.http = build_opener(ProxyHandler({}), HTTPSHandler(context=ssl.create_default_context(cafile=str(world.root / 'tls.crt'))))
        worlds.append(world)
        world.shutdown_seconds = 1
        world.cases = cases
        world.variant = variant
        world.timings = {'tlsSetup': round(time.monotonic() - watch, 3),
                         'loadAvg1mAtWorldStart': load_at_start}
        world.env.update({'NODE_EXTRA_CA_CERTS': str(world.root / 'tls.crt'),
                          'PYTHONPATH': str(source), 'PYTHONUNBUFFERED': '1',
                          'CROSS_STACK_ROOT': str(world.root)})
        binary = world.root / 'bin'
        binary.mkdir()
        shim = binary / 'hermes'
        shim.write_text(f'#!{python}\nimport os, runpy, sys\nlog = open({str(world.root / "enroll.log")!r}, "a")\nos.dup2(log.fileno(), 1)\nos.dup2(log.fileno(), 2)\nsys.path.insert(0, {str(base.REPO / "test/cross_stack")!r})\nrunpy.run_module("hosted_enroll", run_name="__main__")\n')
        shim.chmod(0o700)
        world.env['PATH'] = str(binary) + os.pathsep + world.env['PATH']
        if os.environ.get('CROSS_STACK_WAKE_BUDGET_DEFAULT') == '1':
            world.env['CROSS_STACK_WAKE_BUDGET_DEFAULT'] = '1'
        watch = time.monotonic()
        world.idp_port = 0
        world.start('idp', [shutil.which('bun'), '--no-env-file', 'test/cross_stack/hosted_idp.ts', str(world.root), '0'])
        world.wait('idp', lambda: (world.root / 'idp-ready').exists(), seconds=min(45, remaining()))
        world.idp_port = idp_port = json.loads((world.root / 'idp-ready').read_text())['port']
        world.timings['idpStart'] = round(time.monotonic() - watch, 3)
        watch = time.monotonic()
        fixture = world.root / 'relay-fixture'
        fixture.mkdir()
        worker = (base.REPO / 'relay/test/cross-stack/hosted-worker.ts').read_text()
        worker = worker.replace('../../src/', str(base.REPO / 'relay/src') + '/')
        # Timestamp the existing real Stored-receipt hook in the private
        # snapshot. Synchronous clock read only; no protocol or source changes.
        worker = worker.replace(
            'row.storedPublications.push(pendingPublications.get(frame.id)!);',
            'row.storedPublications.push({ ...pendingPublications.get(frame.id)!, acceptedMs: Date.now() });')
        worker = worker.replace('storedPublications: { epoch: number; seq: number }[]',
                                'storedPublications: { epoch: number; seq: number; acceptedMs?: number }[]')
        if os.environ.get('CROSS_STACK_WAKE_DISABLED') == '1':
            worker = worker.replace('const wakeDisabled = false;', 'const wakeDisabled = true;')
        (fixture / 'hosted-worker.ts').write_text(worker)
        shutil.copyfile(base.REPO / 'relay/test/cross-stack/hosted-wrangler.jsonc', fixture / 'wrangler.jsonc')
        if any(case in cases for case in ['H_readd_qa205', 'H_readd_local_remove_qr']) or getattr(args, 'add_matrix', False):
            config_path = fixture / 'wrangler.jsonc'
            config = json.loads(config_path.read_text())
            config['vars']['TRUSTED_ADD_CODE_ENABLED'] = 'true'
            config['vars']['TRUSTED_ADD_AUTO_ENABLED'] = 'false'
            config_path.write_text(json.dumps(config))
        world.start('relay', [str(base.REPO / 'relay/node_modules/.bin/wrangler'), 'dev', '--config',
            str(fixture / 'wrangler.jsonc'), '--local', '--var',
            f'HARNESS_INSTANCE:{world.instance}', '--var', f'SUPABASE_URL:http://127.0.0.1:{idp_port}', '--inspector-port', str(world.inspector_port), '--persist-to', str(world.root / 'relay-state'),
            '--ip', '127.0.0.1', '--port', str(world.relay_port), '--local-protocol', 'https',
            '--https-key-path', str(world.root / 'tls.key'), '--https-cert-path', str(world.root / 'tls.crt'), '--env-file', '/dev/null'])
        world.wait('relay', lambda: world.health(world.url + '/__harness/health'), seconds=min(45, remaining()))
        world.timings['wranglerStart'] = round(time.monotonic() - watch, 3)
        watch = time.monotonic()
        world.witness_port = 0
        world.start('witness', [shutil.which('bun'), '--no-env-file', 'test/cross_stack/witness.ts', str(world.root), str(world.witness_port)])
        world.wait('witness', lambda: (world.root / 'witness.json').exists(), seconds=min(45, remaining()))
        world.witness_port = urlparse(json.loads((world.root / 'witness.json').read_text())['url']).port
        world.timings['witnessStart'] = round(time.monotonic() - watch, 3)
        return {'root': str(world.root), 'relay': world.url, 'control': f'http://127.0.0.1:{world.control_port}', 'cases': cases, 'variant': variant}

    def connect(world):
        world.wait('dart-owner', lambda: (world.root / 'pair-code').exists(), seconds=min(180, remaining()))
        watch = time.monotonic()
        world.start('connector', [shutil.which('bun'), '--no-env-file', 'connector/test/cross-stack/hosted-service.ts',
            str(world.root), str(world.connector_port), str(world.control_port)])
        world.wait('connector', lambda: world.health(f'http://127.0.0.1:{world.control_port}/health'), seconds=min(45, remaining()))
        world.timings['connectorStart'] = round(time.monotonic() - watch, 3)
        world.start('stock', [str(python), '-B', str(base.REPO / 'test/cross_stack/hosted_stock.py'), str(world.root)], world.env)
        world.wait('stock', lambda: (world.root / 'stock-ready').exists(), seconds=min(45, remaining()))

    wake_hosts = {}

    def collect(by_world=None):
        found = []
        groups = {child.pid for world in worlds for child in world.children.values()}
        for world in worlds:
            if 'H_wake_latency' in world.cases:
                observe_wake_host(world.root, wake_hosts, lambda: len(owned_survivors(groups)))
            path = world.root / 'hosted-cases.json'
            if path.exists():
                rows = json.loads(path.read_text())
                for row in rows:
                    if row['id'] == 'H_wake_latency':
                        row['wakeHost'] = finish_wake_host(row, wake_hosts)
                if by_world is not None:
                    by_world[world.root] = rows
                found.extend(rows)
        return combine_receipts(selected, found)

    try:
        source, python = stock_paths()
        if not python.is_file() or not (source / 'hermes_cli/main.py').is_file():
            raise RuntimeError('stock_prerequisite_missing')
        for executable in ['flutter', 'bun', 'openssl']:
            if not shutil.which(executable):
                raise RuntimeError('installed_tool_missing_' + executable)
        if not (base.REPO / 'relay/node_modules/.bin/wrangler').is_file():
            raise RuntimeError('installed_wrangler_missing')
        workspace_root = scratch if getattr(args, 'add_matrix', False) else parent
        workspace_lock = (workspace_root / 'flutter.lock').open('a')
        try:
            fcntl.flock(workspace_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError('hosted_workspace_busy')
        watch = time.monotonic()
        workspace = prepare(base.REPO, workspace_root / 'flutter')
        if getattr(args, 'add_matrix', False):
            actor_target = workspace / 'test/cross_stack'
            actor_target.mkdir(exist_ok=True)
            shutil.copyfile(base.REPO / 'test/cross_stack/r7_actor.dart', actor_target / 'r7_actor.dart')
            for source_file in (base.REPO / 'test/unit/services/e2e/cross_stack').glob('add_matrix*.dart'):
                shutil.copyfile(source_file, workspace / 'test/unit/services/e2e/cross_stack' / source_file.name)
        phases['workspaceSnapshot'] = round(time.monotonic() - watch, 3)
        watch = time.monotonic()
        # Independent bindings retain every real poll and protocol work budget.
        # One Flutter process drives them concurrently; it owns isolated app
        # partitions, while each connector/stock adapter has its own process.
        if getattr(args, 'hosted_serial', False):
            # Guest uses its own admission authority and partition even when
            # the account-backed cases share a serial world's binding.
            account_cases = [case for case in selected if case != 'H_guest_pair_text']
            groups = [(account_cases, None)] if account_cases else []
            if 'H_guest_pair_text' in selected:
                groups.append((['H_guest_pair_text'], None))
        else:
            groups = [([case], variant) for case in selected
                      for variant in (['document', 'png'] if case == 'H_file_then_text' else [None])]
        with ThreadPoolExecutor(max_workers=len(groups)) as pool:
            inputs = list(pool.map(initialize, groups))
        phases['worldSetup'] = round(time.monotonic() - watch, 3)
        coordinator = worlds[0]
        (coordinator.root / 'inputs.json').write_text(json.dumps({'root': str(coordinator.root), 'worlds': inputs}))
        env = {**coordinator.env, **{key: os.environ[key] for key in ['HOME', 'LANG', 'LC_ALL', 'FLUTTER_ROOT', 'PUB_CACHE'] if key in os.environ},
               'CROSS_STACK_INPUTS': str(coordinator.root / 'inputs.json'),
               'CROSS_STACK_READD_SEED': str(args.seed)}
        if os.environ.get('CROSS_STACK_READD_HOLD_REGISTER') == '1':
            # Red-test mode: the re-add harness holds the connector's epoch
            # registration until B's first refused upgrade (hosted-worker.ts).
            env['CROSS_STACK_READD_HOLD_REGISTER'] = '1'
        base.machine_guard()
        if getattr(args, 'add_matrix', False):
            subprocess.run(['bash', '-c', 'while pgrep -f "quality_gate[.]dart (nightly|premerge|release)|tool/release[.]dart|tool/affected_checks[.]dart" >/dev/null; do sleep 60; done'], check=True)
        remaining()
        dart_started = time.monotonic()
        coordinator.start('dart', [shutil.which('flutter'), 'test', '--no-pub', '--concurrency=2', '--reporter=expanded',
            '--dart-define=UNBOUND_TRUSTED_ADD_AUTO_ENABLED=false',
            'test/unit/services/e2e/cross_stack/' + ('add_matrix_test.dart' if getattr(args, 'add_matrix', False) else 'hosted_test.dart')], env, cwd=workspace, capture_stderr=True)
        # Readiness watches the real Flutter owner; this alias is never stopped
        # separately and cannot claim an unrelated process.
        for world in worlds:
            world.children['dart-owner'] = coordinator.children['dart']
            world.log_paths = {'dart-owner': coordinator.root / 'dart.log'}
        watch = time.monotonic()
        with ThreadPoolExecutor(max_workers=len(worlds)) as pool:
            futures = [pool.submit(connect, world) for world in worlds]
            for future in futures:
                future.result(timeout=remaining())
        phases['flutterAndConnectorStartup'] = round(time.monotonic() - watch, 3)
        setting_up = False
        reported = set()
        watch = time.monotonic()
        while coordinator.children['dart'].poll() is None:
            remaining()
            for world in worlds:
                restart = world.root / 'matrix-restart-connector'
                if getattr(args, 'add_matrix', False) and restart.exists():
                    restart.unlink()
                    world.stop('connector', hard=True)
                    entrypoint = world.root / 'matrix-connector-restart.ts'
                    entrypoint.write_text(connector_restart_source(base.REPO))
                    world.start('connector', [shutil.which('bun'), '--no-env-file', str(entrypoint),
                        str(world.root), str(world.connector_port), str(world.control_port)])
                    world.wait('connector', lambda: world.health(f'http://127.0.0.1:{world.control_port}/health'), seconds=min(45, remaining()))
                    (world.root / 'matrix-restarted-connector').write_text('ready')
                for name in ['idp', 'relay', 'witness', 'connector', 'stock']:
                    if world.children[name].poll() is not None:
                        raise ChildExited(world.diagnostic(name), world)
            for receipt in collect():
                if receipt['id'] not in reported:
                    if receipt['id'] != 'H_wake_latency':
                        print('HOSTED CASE ' + json.dumps(receipt), flush=True)
                    reported.add(receipt['id'])
            time.sleep(.1)
        failure_phase = 'post_scenarios'
        phases['scenarios'] = round(time.monotonic() - watch, 3)
        receipts = collect()
        for world in worlds:
            # Services must still be alive when Flutter exits; a simultaneous
            # dependency exit must not be mistaken for a clean scenario run.
            for name in ['idp', 'relay', 'witness', 'connector', 'stock']:
                if world.children[name].poll() is not None:
                    raise ChildExited(world.diagnostic(name), world)
        if coordinator.children['dart'].returncode:
            failure = 'hosted_scenarios_red'
        for world in worlds:
            world.inspect_privacy()
    except (Exception, KeyboardInterrupt) as error:
        error_name = type(error).__name__
        known_error = error_name in ERROR_TYPES
        error_name = error_name if type(error_name) is str else None
        # Preserve the second name lookup used to classify recognized errors.
        failure_type = (type(error).__name__ if known_error else
                        'ChildExited' if isinstance(error, ChildExited) else
                        'PortInUse' if isinstance(error, PortInUse) else 'unclassified_error')
        if isinstance(error, ChildExited):
            failure = error.child.replace('-', '_') + '_exited'
        elif isinstance(error, PortInUse):
            failure = 'startup_address_in_use'
        elif isinstance(error, RuntimeError) and str(error) in {
                'stock_prerequisite_missing', 'installed_tool_missing_flutter', 'installed_tool_missing_bun',
                'installed_tool_missing_openssl', 'installed_wrangler_missing', 'hosted_workspace_busy',
                'tls_setup_failed', 'hosted_plaintext_canary_leaked', 'dedicated_port_range_exhausted'}:
            failure = str(error)
        else:
            failure = 'hosted_timeout_unknown' if isinstance(error, TimeoutError) else 'hosted_interrupted' if isinstance(error, KeyboardInterrupt) else 'hosted_setup_failed'
        if setting_up and (isinstance(error, PortInUse) or isinstance(error, ChildExited) and error.address_in_use):
            affected = error.world
            startup_collision = {'child': error.child, 'cases': affected.cases if affected else selected,
                                 'variant': affected.variant if affected else None,
                                 'stage': 'port_preflight' if isinstance(error, PortInUse) else 'child_startup'}
            if isinstance(error, PortInUse):
                startup_collision.update(endpoint=error.endpoint, port=error.port)
        valid_error_name = (error_name is not None and
                            re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]{0,79}', error_name))
        failure_details = {
            'failureErrorType': error_name if valid_error_name else 'OtherError',
            'failurePhase': failure_phase,
        }
    finally:
        owners = {}
        for world in worlds:
            world.children.pop('dart-owner', None)
            owners.update({child.pid: {'child': name, 'cases': world.cases, 'variant': world.variant}
                           for name, child in world.children.items()})
        try:
            world_receipts = {}
            try:
                receipts = collect(world_receipts)
            except (OSError, ValueError) as error:
                cleanup.append('receipt_read_' + type(error).__name__)
            try:
                # Once per run, never in the 100 ms collect() loop.
                annotate_relay_auth(receipts, worlds, getattr(args, 'hosted_serial', False))
            except (OSError, ValueError) as error:
                cleanup.append('relay_log_read_' + type(error).__name__)
            dart = coordinator.children.get('dart') if coordinator else None
            if dart is not None and dart.poll() is not None and not receipts:
                early_exit = dart_early_exit(
                    coordinator.root / 'dart.log', coordinator.root / 'dart.stderr.log',
                    dart.returncode, round((time.monotonic() - dart_started) * 1000),
                    test_started=any((world.root / 'pair-code').exists() for world in worlds),
                    runtime_ready=any((world.root / 'setup-timings.json').exists() for world in worlds))
            watch = time.monotonic()
            for world in worlds:
                identity = ','.join(world.cases) + (':' + world.variant if world.variant else '')
                child_exits[identity] = {name: child.poll() for name, child in world.children.items()}
                diagnostics.extend({'cases': world.cases, 'variant': world.variant, 'attempt': attempt,
                                    **world.diagnostic(name)}
                                   for name, child in world.children.items() if child.poll() is not None)
                timing_file = world.root / 'setup-timings.json'
                try:
                    dart_timings = json.loads(timing_file.read_text()) if timing_file.exists() else None
                except (OSError, ValueError) as error:
                    # Auxiliary evidence must never prevent child cleanup or erase
                    # the exit diagnostics already collected from private logs.
                    cleanup.append('setup_timing_read_' + type(error).__name__)
                    dart_timings = None
                pairing_file = world.root / 'pairing-diagnostics.json'
                try:
                    pairing = json.loads(pairing_file.read_text()) if pairing_file.exists() else None
                except (OSError, ValueError, RecursionError) as error:
                    cleanup.append('pairing_diagnostic_read_' + type(error).__name__)
                    pairing = None
                setup.append(world_setup_diagnostics(
                    world, world_receipts.get(world.root, []), dart_timings, pairing,
                    startup_incomplete=setting_up))
            if setting_up and startup_collision is None:
                # Parallel futures may surface Flutter's exit before the child
                # whose failed bind caused it. Retain the original bind evidence.
                collision = next((row for row in diagnostics if row['child'] != 'dart' and
                                  'address_in_use' in row['codes']), None)
                if collision:
                    startup_collision = {key: collision[key] for key in ['child', 'cases', 'variant']}
                    startup_collision['stage'] = 'child_startup'
        finally:
            def close(world):
                try:
                    world.close()
                except Exception as error:
                    cleanup.append(type(error).__name__)
            with ThreadPoolExecutor(max_workers=max(1, len(worlds))) as pool:
                list(pool.map(close, reversed(worlds)))
            survivors = owned_survivors(set(owners))
            if survivors:
                cleanup.append('owned_children_left_after_shutdown')
                for pid in survivors:
                    diagnostic = survivor_diagnostic(pid, owners)
                    diagnostics.append({'code': 'owned_child_survived_shutdown', **diagnostic})
                    print('HOSTED SURVIVOR ' + json.dumps(diagnostic), flush=True)
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        continue
        phases['cleanup'] = round(time.monotonic() - watch, 3)
        try:
            receipts += unfinished_receipts(selected, receipts, worlds)
        except (OSError, ValueError, KeyError, TypeError) as error:
            cleanup.append('progress_read_' + type(error).__name__)
            receipts += unfinished_receipts(selected, receipts, [])
        receipts.sort(key=lambda case: selected.index(case['id']))
        passed = qualified(selected, receipts, failure, cleanup)
        if os.environ.get('CROSS_STACK_KEEP_PRIVATE') != '1':
            for world in worlds:
                try:
                    shutil.rmtree(world.root)
                except OSError as error:
                    cleanup.append('private_cleanup_' + type(error).__name__)
                    passed = False
        result = {'mode': 'hosted', 'status': 'PASS' if passed else 'FAIL', 'wallSeconds': round(time.monotonic() - started, 3),
                  'phaseSeconds': phases, 'worldSetup': setup, 'cases': receipts, 'cleanupErrors': cleanup,
                  'failure': failure, 'failureType': failure_type, **failure_details,
                  'childExitCodes': child_exits, 'childDiagnostics': diagnostics,
                  'dartEarlyExit': early_exit,
                  'startupCollision': startup_collision, 'fullyQualified': passed and selected == IDS}
        if workspace_lock is not None:
            workspace_lock.close()
    return result
