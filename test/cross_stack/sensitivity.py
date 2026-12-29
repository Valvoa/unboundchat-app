# SPDX-License-Identifier: MIT
"""Controlled, reversible production regressions for the hosted harness only."""
import argparse
import json
import tempfile
from pathlib import Path
import signal
import subprocess
import sys

REPO = Path(__file__).resolve().parents[2]
MUTATIONS = {
    'restart': ('lib/services/hermes/hermes_e2e_runtime.dart', 'H_restart_pending_send',
                "if (retained.isEmpty) return 'no_match';",
                "if (retained.isEmpty || !active) return 'no_match'; /* sensitivity: orphan settlement disabled */"),
    'epoch': ('connector/src/e2e/hosted-registration.ts', 'H_file_then_text',
              'client.pinEpoch?.(list.body.epoch);', '/* sensitivity: omit verified epoch pin */'),
    'receipts': ('connector/src/e2e/transport.ts', 'H_long_stream_then_next',
                 'if (this.mailbox.publishReceipts) await this.publicationReceipt(envelope);',
                 'if (this.mailbox.publishReceipts && !Reflect.get(globalThis, "__unbound_xstack_skip_receipts")) await this.publicationReceipt(envelope); /* sensitivity: unread burst receipts */'),
    'inbound': ('connector/src/e2e/media.ts', 'H_user_media_echo',
               'isInbound(m: MediaManifest): boolean {',
               'isInbound(m: MediaManifest): boolean { return false; /* sensitivity */'),
    # MailboxRejection.read lives in mailbox-receipts.ts, outside the permitted
    # temporary-edit list. Disable its call at the owned mutation seam instead.
    'rejection': ('connector/src/e2e/transport.ts', 'H_relay_rejection_recovers',
                  'const rejection = MailboxRejection.read(frame);',
                  'const rejection = undefined as MailboxRejection | undefined; /* sensitivity */'),
}


def wake_control_qualified(mutation, result, exit_code):
    if exit_code != 1 or result.get('status') != 'FAIL' or len(result.get('cases', [])) != 1:
        return False
    receipt, = result['cases']
    # These controls plant causal contract violations, independent of speed.
    # Latency sensitivity is covered by the warning-only PERF1 product target.
    return (mutation in {'wake', 'wake-budget'} and
            receipt.get('id') == 'H_wake_latency' and receipt.get('status') == 'failed' and
            receipt.get('errorType') == 'TestFailure' and receipt.get('code') == 'hosted_assertion_failed' and
            receipt.get('effectCount') == 0 and receipt.get('reconnectCount') == 0 and
            (receipt.get('phase') == 'wake_profile' and
             receipt.get('wakeNegotiation') == 'negotiated' and receipt.get('workBudgetProfile') == 'default'
             if mutation == 'wake-budget' else
             receipt.get('phase') == 'wake_negotiation' and receipt.get('wakeNegotiation') == 'unsupported') and
            # Startup, child-exit and timeout outcomes never count as sensitivity.
            result.get('failure') == 'hosted_scenarios_red' and result.get('failureType') is None and
            not result.get('cleanupErrors'))


def wake_proof(mutation="wake"):
    import os
    # Controls change only test boundaries: an old relay, or a caller forcing
    # the old budget while wake stays negotiated. Production source is untouched.
    before = subprocess.run(['git', 'diff', '--binary'], cwd=REPO, capture_output=True, check=True).stdout
    scratch = REPO / 'build/cross-stack-hosted'
    scratch.mkdir(parents=True, exist_ok=True)
    parent = Path(tempfile.mkdtemp(prefix='sensitivity-' + mutation + '-', dir=scratch))
    command = ['bash', 'test/cross_stack/run.sh', '--hosted', '--cases', 'H_wake_latency']
    def run(label, disabled):
        environment = {**os.environ}
        environment.pop('CROSS_STACK_WAKE_DISABLED', None)
        environment.pop('CROSS_STACK_WAKE_BUDGET_DEFAULT', None)
        if disabled:
            environment['CROSS_STACK_WAKE_BUDGET_DEFAULT' if mutation == 'wake-budget' else 'CROSS_STACK_WAKE_DISABLED'] = '1'
        child = subprocess.Popen(command + ['--out', str(parent / label)], cwd=REPO, env=environment)
        try:
            return child.wait()
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=20)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
    red = run('red', True)
    result = json.loads((parent / 'red/result.json').read_text())
    if not wake_control_qualified(mutation, result, red):
        raise RuntimeError('wake_sensitivity_wrong_failure_or_unknown')
    after = subprocess.run(['git', 'diff', '--binary'], cwd=REPO, capture_output=True, check=True).stdout
    if before != after:
        raise RuntimeError('wake_sensitivity_source_changed')
    print(f'RESTORE {mutation}: source diff unchanged; temporary production diff empty', flush=True)
    green = run('green', False)
    (parent / 'proof.json').write_text(json.dumps({'mutation': mutation, 'redExit': red,
        'restoredGreenExit': green, 'sourceDiffUnchanged': before == after}))
    print(f'HOSTED SENSITIVITY {mutation}: redExit={red}; restoredGreenExit={green}', flush=True)
    return 0 if green == 0 else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mutation', choices=[*MUTATIONS, 'wake', 'wake-budget'])
    args = parser.parse_args()
    from machine_guard import wait
    wait()
    if args.mutation in {'wake', 'wake-budget'}:
        return wake_proof(args.mutation)
    filename, case, old, new = MUTATIONS[args.mutation]
    path = REPO / filename
    clean = subprocess.run(['git', 'diff', '--exit-code', '--', filename], cwd=REPO, capture_output=True)
    if clean.returncode:
        raise RuntimeError('sensitivity_source_not_clean')
    original = path.read_bytes()
    source = original.decode()
    if source.count(old) != 1:
        raise RuntimeError('sensitivity_seam_not_unique')
    scratch = REPO / 'build/cross-stack-hosted'
    scratch.mkdir(parents=True, exist_ok=True)
    parent = Path(tempfile.mkdtemp(prefix='sensitivity-' + args.mutation + '-', dir=scratch))
    command = ['bash', 'test/cross_stack/run.sh', '--hosted', '--cases', case]
    def run_case(output):
        child = subprocess.Popen(command + ['--out', str(output)], cwd=REPO)
        try:
            return child.wait()
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=20)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()

    red = None
    try:
        path.write_text(source.replace(old, new))
        red = run_case(parent / 'red')
    finally:
        path.write_bytes(original)
        restored = subprocess.run(['git', 'diff', '--exit-code', '--', str(path.relative_to(REPO))], cwd=REPO, capture_output=True)
        # Never copy source diffs into a diagnostic; only an empty exact restore
        # qualifies. The command's empty stdout/stderr is explicit evidence.
        print(f'RESTORE git diff --exit-code -- {path.relative_to(REPO)}: exit={restored.returncode}; stdoutBytes={len(restored.stdout)}; stderrBytes={len(restored.stderr)}', flush=True)
        if restored.returncode:
            raise RuntimeError('sensitivity_restore_not_head')
    if red != 1:
        raise RuntimeError('sensitivity_did_not_turn_red')
    result = json.loads((parent / 'red/result.json').read_text())
    receipt, = result['cases']
    expected = {'restart': None, 'epoch': 'stale_epoch', 'receipts': 'hosted_reconnect_limit_exceeded',
                'inbound': 'mailbox_media_backoff', 'rejection': 'hosted_reconnect_receipt_mismatch'}[args.mutation]
    evidence = receipt.get('productionCodes', []) + receipt.get('observedRegressionCodes', [])
    if receipt['id'] != case or receipt['status'] != 'failed' or (expected is not None and expected not in evidence) or result['cleanupErrors']:
        raise RuntimeError('sensitivity_wrong_failure_or_unknown')
    if args.mutation == 'restart' and not (receipt.get('phase') == 'startup_delivery' and receipt.get('durableOrphanRequest') is True and receipt.get('startupActivated') is True and receipt.get('orphanSettlement') is False):
        raise RuntimeError('sensitivity_orphan_settlement_not_observed')
    if args.mutation == 'receipts' and (receipt.get('storedReceipts', 0) <= 128 or receipt.get('phase') != 'long_stream'):
        raise RuntimeError('sensitivity_burst_not_observed')
    if args.mutation == 'inbound' and receipt.get('connectorBlobReserves', 0) < 1:
        raise RuntimeError('sensitivity_reservation_not_observed')
    (parent / 'restoration.json').write_text(json.dumps({'file': filename, 'exit': restored.returncode, 'stdoutBytes': len(restored.stdout), 'stderrBytes': len(restored.stderr)}))
    green = run_case(parent / 'green')
    (parent / 'proof.json').write_text(json.dumps({'mutation': args.mutation, 'redExit': red, 'restoredGreenExit': green}))
    print(f'HOSTED SENSITIVITY {args.mutation}: redExit={red}; restoredGreenExit={green}', flush=True)
    return 0 if green == 0 else 1


if __name__ == '__main__':
    def interrupted(_signum, _frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupted)
    sys.exit(main())
