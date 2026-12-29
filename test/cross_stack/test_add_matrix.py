# SPDX-License-Identifier: MIT
"""Independent, bounded add-device campaign and its receipt contracts."""
import argparse
import json
import os
from pathlib import Path
import tempfile
import time
import unittest

import hosted
import r7_hosted

PHASES = ('showing', 'comparing', 'receipt')
IDS = [f'M{i:02d}' for i in range(1, 18)]
IDS.insert(5, 'M05b')
EXPANDED = [f'{case}_{phase}' for case in IDS for phase in
            (PHASES if case in {'M06', 'M07', 'M11', 'M12', 'M13'} else
             tuple(f'{side}_{phase}' for side in ('owner', 'joiner') for phase in PHASES)
             if case == 'M14' else ('',))]
EXPANDED = [case.rstrip('_') for case in EXPANDED]
IDS += r7_hosted.IDS
EXPANDED += r7_hosted.EXPANDED
CAMPAIGN_SECONDS = 14400


def select_cases(value):
    requested = value.split(',') if value else IDS
    selected = []
    for case in requested:
        matches = [candidate for candidate in EXPANDED
                   if candidate == case or candidate.startswith(case + '_')]
        if not matches or any(candidate in selected for candidate in matches):
            raise ValueError('invalid_add_matrix_selection')
        selected.extend(matches)
    return selected


def saved_receipts(rounds, selected):
    initial, retries = [], []
    for row in rounds:
        destination = retries if Path(row['report']).parent.name.startswith('retry-') else initial
        destination.extend(row['cases'])
    for rows in (initial, retries):
        ids = [row['id'] for row in rows]
        if len(ids) != len(set(ids)) or not set(ids) <= set(selected):
            raise ValueError('invalid_saved_matrix_receipts')
    return initial, retries


def round_directory(parent, name):
    target = parent / name
    suffix = 0
    while target.exists():
        suffix += 1
        target = parent / f'{name}-resume-{suffix:02d}'
    return target


def run_matrix(base, args):
    selected = select_cases(args.cases)
    started = time.monotonic()
    deadline = started + CAMPAIGN_SECONDS
    os.umask(0o077)
    scratch = base.REPO / 'build/cross-stack-add-matrix'
    scratch.mkdir(parents=True, exist_ok=True)
    resume = getattr(args, 'add_matrix_resume', None)
    parent = (resume or args.out or Path(tempfile.mkdtemp(prefix='campaign-', dir=scratch))).resolve()
    if not parent.is_relative_to(base.REPO):
        raise RuntimeError('hosted_output_must_be_inside_repo')
    parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if parent.stat().st_mode & 0o077:
        raise RuntimeError('hosted_output_not_private')
    rounds = json.loads((parent / 'result.json').read_text())['rounds'] if resume else []
    initial, retries = saved_receipts(rounds, selected)
    previous_seconds = sum(row['wallSeconds'] for row in rounds)
    deadline -= previous_seconds
    remaining_cases = [case for case in selected if case not in {row['id'] for row in initial}]
    cohort_index = max((int(path.name.split('-')[-1]) for path in parent.glob('cohort-*')), default=-1) + 1
    def execute(cases, name):
        target = round_directory(parent, name)
        target.mkdir(mode=0o700)
        runner = r7_hosted.run_attempt if cases[0].startswith(('R', 'X')) else hosted.run_attempt
        result = runner(base, argparse.Namespace(**{**vars(args), 'hosted_serial': False}),
                                    cases, target, scratch, time.monotonic(),
                                    min(deadline, time.monotonic() + 1200), 1)
        (target / 'result.json').write_text(json.dumps(result, indent=2) + '\n')
        rounds.append({'selection': cases, 'report': str(target / 'result.json'), **result})
        (parent / 'result.json').write_text(json.dumps({'rounds': rounds}, indent=2) + '\n')
        return result
    cohorts = []
    for case in remaining_cases:
        # Keep restart cases isolated for comparable historical receipts even
        # though witness invalidation now targets only the restarting peer.
        isolated = case.startswith(('M11_', 'M12_', 'R', 'X'))
        if isolated or not cohorts or len(cohorts[-1]) == 2 or cohorts[-1][0].startswith(('M11_', 'M12_', 'R', 'X')):
            cohorts.append([case])
        else:
            cohorts[-1].append(case)
    for index, cases in enumerate(cohorts):
        result = execute(cases, f'cohort-{index + cohort_index:02d}')
        initial.extend(result['cases'])
    # An isolated rerun is evidence, never a replacement for the initial verdict.
    initial.sort(key=lambda row: selected.index(row['id']))
    # Qualification uses first attempts only. The second full campaign is
    # independent evidence; no isolated retries consume its budget.
    passed = all(row['status'] == 'passed' for row in initial) and all(
        row['status'] == 'PASS' for row in rounds)
    report = {'mode': 'add-matrix', 'status': 'PASS' if passed else 'FAIL',
              'wallSeconds': round(previous_seconds + time.monotonic() - started, 3),
              'budgetSeconds': CAMPAIGN_SECONDS, 'cases': initial,
              'isolatedReruns': retries, 'rounds': rounds}
    report['selection'] = selected
    (parent / 'result.json').write_text(json.dumps(report, indent=2) + '\n')
    write_report(parent / 'result.json')
    print(f'ADD_MATRIX {report["status"]}: cases={len(initial)}; isolatedReruns={len(retries)}; wall={report["wallSeconds"]}s; report={parent / "result.json"}', flush=True)
    return 0 if passed else 1


class MatrixSelectionTests(unittest.TestCase):
    def test_phases_and_both_network_sides_are_independently_selected(self):
        self.assertEqual(len(select_cases('M06')), 3)
        self.assertEqual(len(select_cases('M14')), 6)
        self.assertIn('M05b', select_cases(None))
        self.assertEqual(select_cases('M14_joiner_receipt'), ['M14_joiner_receipt'])
        self.assertFalse(set(select_cases(None)) & set(hosted.IDS))

    def test_invalid_or_overlapping_selection_fails(self):
        for value in ('M99', 'M01,M01', 'M06,M06_receipt'):
            with self.assertRaises(ValueError):
                select_cases(value)


class MatrixReceiptTests(unittest.TestCase):
    def test_only_known_optional_boundary_proofs_are_accepted(self):
        required = [f'I{i}' for i in range(1, 8)]
        good = {'checkedInvariants': required,
                'violations': [], 'chatReplies': 4, 'outcomeBoundMs': 60000,
                'observations': [{'owner': {'phase': 'added'}}],
                'statusReadsByAttempt': {'first': {'owner': 20, 'joiner': 10}}}
        for markers in ([], ['coverage'], ['setup'], ['coverage', 'setup']):
            with self.subTest(markers=markers):
                receipt = {**good, 'checkedInvariants': required + markers}
                self.assertTrue(hosted.add_matrix_qualified(receipt))
                for invariant in required:
                    self.assertFalse(hosted.add_matrix_qualified({
                        **receipt, 'checkedInvariants': [key for key in
                            receipt['checkedInvariants'] if key != invariant]}))
                self.assertFalse(hosted.add_matrix_qualified({
                    **receipt, 'checkedInvariants': required + markers + ['unknown']}))
                self.assertFalse(hosted.add_matrix_qualified({
                    **receipt, 'checkedInvariants': markers}))
                for marker in markers:
                    self.assertFalse(hosted.add_matrix_qualified({
                        **receipt, 'violations': [{'invariant': marker,
                            'code': 'boundary_not_observed'}]}))

    def test_every_invariant_and_real_observation_is_required(self):
        good = {'checkedInvariants': [f'I{i}' for i in range(1, 8)],
                'violations': [], 'chatReplies': 4, 'outcomeBoundMs': 60000,
                'observations': [{'owner': {'phase': 'added'}}],
                'statusReadsByAttempt': {'first': {'owner': 20, 'joiner': 10}}}
        self.assertTrue(hosted.add_matrix_qualified(good))
        for key, value in [('checkedInvariants', ['I1']), ('violations', [{'code': 'stall'}]),
                           ('chatReplies', 0), ('chatReplies', True), ('outcomeBoundMs', 60001),
                           ('observations', []), ('statusReadsByAttempt', {})]:
            self.assertFalse(hosted.add_matrix_qualified({**good, key: value}), key)


def write_report(path, hypotheses=None):
    """Render only the allowlisted receipt fields, never child log text."""
    report_path = Path(path)
    data = json.loads(report_path.read_text())
    hypotheses = hypotheses or {}
    retries = {row['id']: row for row in
               data.get('isolatedReruns', []) + data.get('additionalIsolatedReruns', [])}

    def phases(row):
        result = dict(row.get('phaseMs', {}))
        for progress in row.get('progress', []):
            result.update(progress.get('phaseMs', {}))
        return result

    def duration(row):
        if 'durationMs' in row:
            return f'{row["durationMs"] / 1000:.3f}'
        elapsed = max((p.get('elapsedMs', 0) for p in row.get('progress', [])), default=0)
        return f'unknown (progress ≥ {elapsed / 1000:.3f})'

    lines = ['# Add-device hosted matrix evidence', '',
             f'Campaign: **{data["status"]}**, {data["wallSeconds"]} s. '
             f'Budget: {data["budgetSeconds"]} s. Initial failures remain red.', '',
             '| Case | Initial | Duration (s) | Isolated rerun (s) | Initial phase entries (s) | Violated invariant / evidence code |',
             '| --- | --- | ---: | --- | --- | --- |']
    for row in data['cases']:
        retry = retries.get(row['id'])
        failures = ', '.join(f'{v["invariant"]}: `{v["code"]}`' for v in row.get('violations', []))
        if not failures and row['status'] != 'passed':
            failures = row.get('code', 'incomplete_receipt')
        rerun = '—' if retry is None else f'{retry["status"]} ({duration(retry)})'
        timings = '; '.join(f'{key}={value / 1000:.3f}' for key, value in phases(row).items())
        lines.append(f'| {row["id"]} | {row["status"]} | {duration(row)} | {rerun} | {timings or "unavailable"} | {failures or "—"} |')
    for row in data['cases']:
        bound = row.get('outcomeBoundMs', 10000 if row['id'].startswith('M07_') else 60000)
        bound_note = '' if 'outcomeBoundMs' in row else ' (planned; completed receipt unavailable)'
        lines += ['', f'## {row["id"]}', '',
                  'Phase entry times (seconds since case start; repeated phases are numbered):', '',
                  ', '.join(f'`{key}` {value / 1000:.3f}' for key, value in phases(row).items()) or 'No phase receipt.', '',
                  f'Outcome bound: {bound} ms{bound_note}. '
                  f'Checked invariants: {", ".join(row.get("checkedInvariants", []))}.', '']
        for label, receipt in [('Initial', row), ('Isolated', retries.get(row['id']))]:
            if receipt is None:
                continue
            if label == 'Isolated':
                lines += ['Isolated phase entry times: ' + (', '.join(
                    f'`{key}` {value / 1000:.3f}' for key, value in phases(receipt).items())
                    or 'No phase receipt.'), '']
            fields = ['status', 'phase', 'owner', 'joiner', 'membershipCount', 'chatReplies',
                      'statusReadsByAttempt', 'socketCutObserved', 'boundary',
                      'deadlineInvalidationScope', 'terminalObservations', 'addTimings',
                      'actors', 'switches', 'oldSimulation', 'expectedRed', 'raceOutcomes',
                      'realExpiryWaitMs', 'actorFailure', 'childFailure', 'productionCodes',
                      'connectorCodes', 'relayCodes', 'httpObservations', 'privacyScanPassed',
                      'originMasterConnector', 'injectedLatencyMsPerRequest']
            if receipt['status'] != 'passed':
                fields += ['violations', 'observations',
                    'statusReadsByAttempt', 'refreshEvidence', 'productionCodes', 'relayCodes',
                    'connectorCodes', 'restartScope', 'deadlineInvalidationScope', 'progress',
                    'raceControllerResults']
            safe = {key: receipt[key] for key in fields if key in receipt}
            if receipt['status'] == 'unknown':
                rounds = [rnd for rnd in data.get('rounds', [])
                          if any(c['id'] == row['id'] for c in rnd['cases'])
                          and (Path(rnd['report']).parent.name.startswith('retry-')) == (label == 'Isolated')]
                safe['cohortEvidence'] = [{
                    'wallSeconds': rnd['wallSeconds'], 'failure': rnd.get('failure'),
                    'childCodes': [diag.get('codes', []) for diag in rnd.get('childDiagnostics', [])],
                    'controllerReceipt': 'unavailable_child_monitor_interrupted_cohort',
                } for rnd in rounds]
            lines += [f'{label} evidence:', '', '```json', json.dumps(safe, indent=2), '```', '']
        if row['status'] != 'passed':
            lines += ['Root-cause hypothesis: ' + hypotheses.get(row['id'],
                      'Unclassified; the receipt is evidence of failure, not proof of a product cause.'), '']
    target = report_path.parent / 'REPORT.md'
    target.write_text('\n'.join(lines) + '\n')
    return target


class MatrixReportTests(unittest.TestCase):
    def test_report_preserves_measured_boundary_and_terminal_timestamps(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            path = Path(tmp) / 'result.json'
            row = {'id': 'M12_showing', 'status': 'passed', 'durationMs': 90000,
                   'boundary': 'ticket_pending_before_verified_offer',
                   'deadlineInvalidationScope': 'restarted_peer_only',
                   'terminalObservations': [{'lastActionMs': 1000,
                                             'terminalObservedMs': 61000}],
                   'addTimings': [{'consentToTerminalMs': 4100,
                                   'submitToTerminalMs': 8900,
                                   'toleranceMs': 500}]}
            path.write_text(json.dumps({'status': 'PASS', 'wallSeconds': 90,
                'budgetSeconds': 7200, 'cases': [row]}))
            content = write_report(path).read_text()
            self.assertIn('ticket_pending_before_verified_offer', content)
            self.assertIn('restarted_peer_only', content)
            self.assertIn('"terminalObservedMs": 61000', content)
            self.assertIn('"consentToTerminalMs": 4100', content)
            self.assertIn('"submitToTerminalMs": 8900', content)

    def test_report_keeps_initial_failure_and_omits_unreviewed_log_fields(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            path = Path(tmp) / 'result.json'
            row = {'id': 'M01', 'status': 'failed', 'durationMs': 1200,
                   'violations': [{'invariant': 'I1', 'code': 'silent_wait'}],
                   'phaseMs': {'offer': 5}, 'rawLog': 'private-report-sentinel'}
            path.write_text(json.dumps({'status': 'FAIL', 'wallSeconds': 2,
                'budgetSeconds': 7200, 'cases': [row],
                'isolatedReruns': [{**row, 'status': 'passed', 'violations': []}]}))
            content = write_report(path, {'M01': 'Hypothesis at source.dart:12.'}).read_text()
            self.assertIn('| M01 | failed | 1.200 | passed (1.200)', content)
            self.assertIn('source.dart:12', content)
            self.assertNotIn('private-report-sentinel', content)

    def test_incomplete_case_reports_progress_as_lower_bound_not_zero_duration(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            path = Path(tmp) / 'result.json'
            row = {'id': 'M13_showing', 'status': 'unknown',
                   'code': 'case_not_completed', 'progress': [{
                       'phase': 'fault_showing', 'elapsedMs': 2500,
                       'phaseMs': {'offer': 800, 'fault_showing': 2500}}]}
            path.write_text(json.dumps({'status': 'FAIL', 'wallSeconds': 4,
                'budgetSeconds': 7200, 'cases': [row], 'rounds': [{
                    'report': '/campaign/cohort-00/result.json', 'cases': [row],
                    'wallSeconds': 4, 'failure': 'child_exited',
                    'childDiagnostics': [{'codes': ['manual_cli_failed']}]}]}))
            content = write_report(path).read_text()
            self.assertIn('unknown (progress ≥ 2.500)', content)
            self.assertIn('`fault_showing` 2.500', content)
            self.assertIn('manual_cli_failed', content)
            self.assertIn('unavailable_child_monitor_interrupted_cohort', content)

    def test_quiet_recheck_supplies_isolated_evidence_without_replacing_initial(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            path = Path(tmp) / 'result.json'
            row = {'id': 'M04', 'status': 'failed', 'durationMs': 1200}
            path.write_text(json.dumps({'status': 'FAIL', 'wallSeconds': 9,
                'budgetSeconds': 7200, 'cases': [row],
                'isolatedReruns': [{**row, 'durationMs': 2500}],
                'additionalIsolatedReruns': [{**row, 'durationMs': 3500}]}))
            content = write_report(path).read_text()
            self.assertIn('| M04 | failed | 1.200 | failed (3.500)', content)
            self.assertNotIn('failed (2.500)', content)


class MatrixResumeTests(unittest.TestCase):
    def test_interrupted_retry_keeps_its_files_and_uses_a_new_directory(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            parent = Path(tmp)
            interrupted = parent / 'retry-M04'
            interrupted.mkdir()
            progress = interrupted / 'progress.json'
            progress.write_text('{"phase":"receipt"}')
            target = round_directory(parent, 'retry-M04')
            self.assertNotEqual(target, interrupted)
            self.assertFalse(target.exists())
            self.assertEqual(progress.read_text(), '{"phase":"receipt"}')
            target.mkdir()
            self.assertNotEqual(round_directory(parent, 'retry-M04'), target)

    def test_resume_preserves_initial_failure_and_isolated_success(self):
        rounds = [{'report': '/campaign/cohort-00/result.json',
                   'cases': [{'id': 'M01', 'status': 'failed'}]},
                  {'report': '/campaign/retry-M01/result.json',
                   'cases': [{'id': 'M01', 'status': 'passed'}]}]
        initial, retries = saved_receipts(rounds, ['M01'])
        self.assertEqual(initial[0]['status'], 'failed')
        self.assertEqual(retries[0]['status'], 'passed')
        with self.assertRaises(ValueError):
            saved_receipts(rounds + [rounds[0]], ['M01'])
        with self.assertRaises(ValueError):
            saved_receipts(rounds, ['M02'])

    def test_restart_bootstrap_never_overwrites_config_or_reenrolls(self):
        source = hosted.connector_restart_source(Path(__file__).resolve().parents[2])
        self.assertNotIn('writeFileSync(configPath', source)
        self.assertNotIn('runCli([', source)
        self.assertNotIn('manual_cli_failed', source)
        self.assertIn('running = await core.startConnector(config)', source)
        self.assertIn('new E2EStore', source)
        self.assertIn('case "/diagnostics"', source)
