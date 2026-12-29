# SPDX-License-Identifier: MIT
"""Warning-only, offline benchmark trends. CI wraps this in exclusive admission."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import sys
import uuid
import time

import host_admission


def percentile(samples, fraction):
    """Nearest-rank percentile (no interpolation of observed timings)."""
    return sorted(samples)[max(0, math.ceil(len(samples) * fraction) - 1)]


def parse_samples(parser, output, elapsed_ms):
    if parser['kind'] == 'wall_ms':
        return [elapsed_ms]
    values = [float(v) * parser.get('scale', 1)
              for v in re.findall(parser['pattern'], output)]
    if not values or any(not math.isfinite(v) or v < 0 for v in values):
        raise ValueError('missing or invalid numeric samples')
    return values


def compare(current, previous):
    """Replace each UTC date; count consecutive valid nights across calendar gaps.

    Each metric carries its last two valid dates with the state after each.
    Keeping the penultimate checkpoint lets a rerun recompute from the state
    before that date, including a baseline older than the retained dates.
    """
    comparable = (previous
                  and current['cpu_model'] == previous['cpu_model']
                  and current['host'] == previous['host']
                  and current['manifest_hash'] == previous['manifest_hash'])
    old = {m['id']: m for m in previous['measurements']} if comparable else {}
    histories = previous.get('trend_history', {}) if comparable else {}
    current['trend_history'] = {}
    warnings = []
    for row in current['measurements']:
        prior_row = old.get(row['id'])
        history = [dict(night) for night in histories.get(row['id'], [])]
        if not history and comparable and previous['valid'] and prior_row and prior_row['valid']:
            # Adopt the latest checkpoint from pre-history artifacts. Earlier
            # dates absent from those artifacts cannot be reconstructed.
            history = [dict(date=previous['date'], **{
                key: prior_row[key] for key in ('p95', 'growth_streak', 'baseline_p95')
                if key in prior_row})]
        row['growth_streak'] = history[-1].get('growth_streak', 0) if history else 0
        row.pop('baseline_p95', None)
        if row['growth_streak']:
            row['baseline_p95'] = history[-1]['baseline_p95']
        current['trend_history'][row['id']] = history
        if not current['valid']:
            continue
        if any(run.get('exit_code', 0) != 0 or 'error' in run for run in row.get('runs', [])):
            warnings.append(f"{row['id']}: benchmark command failed (see raw runs)")
        if row.get('target') is not None and row.get('max', 0) > row['target']:
            warnings.append(f"{row['id']}: product target {row['target']} {row['unit']} exceeded")
        if not row['valid']:
            continue
        # Invalid runs leave the checkpoints intact, even on the same date.
        # A valid rerun replaces that date instead of extending its streak.
        history = [night for night in history if night['date'] < current['date']]
        row['growth_streak'] = 0
        row.pop('baseline_p95', None)
        if history:
            prior = history[-1]
            baseline = (prior['baseline_p95'] if prior.get('growth_streak', 0)
                        else prior['p95'])
            if row['p95'] > baseline * 1.2:
                row['growth_streak'] = prior.get('growth_streak', 0) + 1
                row['baseline_p95'] = baseline
                if row['growth_streak'] >= 2:
                    warnings.append(f"{row['id']}: p95 grew >20% on two valid nights")
        history.append(dict(date=current['date'], **{
            key: row[key] for key in ('p95', 'growth_streak', 'baseline_p95')
            if key in row}))
        current['trend_history'][row['id']] = history[-2:]
    return warnings


def host_validity(load, threshold, cpu, previous):
    reasons = []
    if load > threshold:
        reasons.append(f'start load {load:.2f} exceeds {threshold:.2f}')
    if previous and previous['cpu_model'] != cpu:
        reasons.append('CPU model changed')
    return reasons


# Reserve cleanup as part of every subprocess ceiling, not artifact time.
TERM_GRACE_SECONDS = 2
SURVIVOR_CLEANUP_SECONDS = 1
TIMEOUT_CLEANUP_SECONDS = TERM_GRACE_SECONDS + SURVIVOR_CLEANUP_SECONDS
RUN_MARKER = 'PERF_TREND_RUN'


def kill_survivors(marker, deadline):
    """Kill only this invocation's current-user processes, across sessions.

    pidfds prevent a disappearing process's PID being reused before signalling.
    Repeat the scan to catch children forked while the first pass was running.
    """
    killed = set()
    if sys.platform != 'linux':
        return 0
    token = f'{RUN_MARKER}={marker}'.encode()
    while True:
        found = False
        for process in Path('/proc').iterdir():
            if not process.name.isdigit():
                continue
            descriptor = None
            try:
                if process.stat().st_uid != os.getuid():
                    continue
                descriptor = os.pidfd_open(int(process.name))
                if token not in (process / 'environ').read_bytes().split(b'\0'):
                    continue
                found = True
                signal.pidfd_send_signal(descriptor, signal.SIGKILL)
                killed.add(int(process.name))
            except (FileNotFoundError, ProcessLookupError):
                pass  # Process exited during the scan; no survivor remains.
            except PermissionError:
                pass  # procfs hides non-dumpable processes, even for the same UID.
            finally:
                if descriptor is not None:
                    os.close(descriptor)
        if not found:
            return len(killed)
        if time.monotonic() >= deadline:
            raise TimeoutError(f'cleanup incomplete after killing {len(killed)} survivors')
        time.sleep(.01)


def run_command(command, timeout):
    marker = uuid.uuid4().hex
    env = dict(os.environ, **{RUN_MARKER: marker})
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, start_new_session=True, env=env) as child:
        try:
            stdout, stderr = child.communicate(timeout=timeout)
        except subprocess.TimeoutExpired as error:
            # Let the harness close its separately sessioned services first.
            try:
                os.killpg(child.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass  # The command exited at the timeout boundary.
            try:
                child.communicate(timeout=TERM_GRACE_SECONDS)
            except subprocess.TimeoutExpired:
                pass  # Escalate after the bounded cooperative cleanup window.
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass  # Cooperative cleanup already retired the group.
            deadline = time.monotonic() + SURVIVOR_CLEANUP_SECONDS
            survivors = kill_survivors(marker, deadline)
            error.cleanup = f'{survivors} survivors killed'
            # Sweep before draining pipes: a detached child may hold them open.
            child.communicate(timeout=max(.001, deadline - time.monotonic()))
            raise error
        return subprocess.CompletedProcess(command, child.returncode, stdout, stderr)


def measure(spec):
    row = dict(spec, samples=[], runs=[], valid=True)
    # One untimed warm-up, then exactly N timed subprocesses. Failed benchmark
    # assertions are measurements, never tool failures; preserve exit evidence.
    for index in range(spec['repetitions'] + 1):
        started = time.monotonic()
        try:
            result = run_command(spec['command'], spec.get('timeout_seconds', 60))
            elapsed = (time.monotonic() - started) * 1000
            row['runs'].append({'warmup': index == 0, 'exit_code': result.returncode,
                                'elapsed_ms': elapsed, 'output': result.stdout + result.stderr})
            if result.returncode:
                row['valid'] = False
            if index:
                row['samples'].extend(parse_samples(spec['parser'], result.stdout + result.stderr, elapsed))
        except (subprocess.TimeoutExpired, OSError, ValueError) as error:
            row['valid'] = False
            failure = {'warmup': index == 0, 'error': str(error)}
            if hasattr(error, 'cleanup'):
                failure['cleanup'] = error.cleanup
            row['runs'].append(failure)
    if row['samples']:
        for name, fraction in [('p50', .5), ('p95', .95), ('max', 1)]:
            row[name] = percentile(row['samples'], fraction)
    return row


def measure_with_budget(specs, deadline):
    """Reserve every warm-up and sample ceiling before starting a measurement.

    Once a measurement cannot fit, skip it and all later measurements. Budget
    notices are invalid samples, so they preserve the last valid trend state.
    """
    rows = []
    exhausted = False
    for spec in specs:
        ceiling = (spec['repetitions'] + 1) * (spec.get('timeout_seconds', 60) + TIMEOUT_CLEANUP_SECONDS)
        if exhausted or time.monotonic() + ceiling > deadline:
            exhausted = True
            rows.append(dict(spec, samples=[], runs=[], valid=False,
                             invalid_reason='budget'))
        else:
            rows.append(measure(spec))
    return rows


def acquire_admission(seconds):
    """Bound the shared admission helper's wait; no benchmark runs on failure."""
    def expired(signum, frame):
        raise TimeoutError('admission budget')

    previous = signal.signal(signal.SIGALRM, expired)
    signal.setitimer(signal.ITIMER_REAL, max(.001, seconds))
    try:
        host_admission.acquire('exclusive')
        return True
    except TimeoutError:
        return False
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--manifest', default='tool/ci/perf_trend_manifest.json')
    parser.add_argument('--previous', help='previous artifact JSON or directory')
    parser.add_argument('--out', default='build/performance-trends')
    parser.add_argument('--deadline-epoch', type=float,
                        help='job deadline minus artifact/report reserve (Unix seconds)')
    parser.add_argument('--exclusive-admission', action='store_true')
    args = parser.parse_args(argv)
    started = time.monotonic()
    content = Path(args.manifest).read_bytes()
    manifest = json.loads(content)
    deadline = started + manifest.get('measurement_budget_seconds', 780)
    if args.deadline_epoch is not None:
        deadline = min(deadline, started + max(0, args.deadline_epoch - time.time()))
    if args.exclusive_admission and not acquire_admission(min(30, deadline - started)):
        deadline = started  # Still write an invalid artifact without running commands.
    previous = None
    if args.previous:
        path = Path(args.previous)
        candidates = sorted(path.glob('*.json')) if path.is_dir() else ([path] if path.exists() else [])
        if candidates:
            previous = json.loads(candidates[-1].read_text())
    cpu = next(line.split(':', 1)[1].strip() for line in
               Path('/proc/cpuinfo').read_text().splitlines() if line.startswith('model name'))
    load = os.getloadavg()
    reasons = host_validity(load[0], manifest['max_start_load'], cpu, previous)
    now = datetime.now(timezone.utc)
    report = {'schema': 1, 'date': now.date().isoformat(), 'timestamp': now.isoformat(),
              'commit': subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True, timeout=5).strip(),
              'sdk': {name: subprocess.check_output(command, text=True, stderr=subprocess.STDOUT, timeout=10).strip()
                      for name, command in [('flutter', ['flutter', '--version']), ('dart', ['dart', '--version'])]},
              'host': socket.gethostname(), 'cpu_model': cpu, 'load_before': load,
              'manifest_hash': hashlib.sha256(content).hexdigest(),
              'valid': not reasons, 'invalid_reasons': reasons,
              'measurements': measure_with_budget(manifest['measurements'], deadline)}
    report['load_after'] = os.getloadavg()
    warnings = compare(report, previous)
    lines = ['# Nightly speed trend', '', f"Commit: `{report['commit']}`", '',
             f"Host: {report['host']} / {cpu}",
             f"Load before/after: {load[0]:.2f} / {report['load_after'][0]:.2f}", '']
    for reason in reasons:
        print(f'::notice::measurement invalid: {reason}')
        lines.append(f'Measurement invalid: {reason}')
    for row in report['measurements']:
        if not row['valid']:
            message = (f"{row['id']}: measurement invalid: budget"
                       if row.get('invalid_reason') == 'budget' else
                       f"{row['id']}: measurement invalid (command failure, timeout or missing samples)")
            print(f'::notice::{message}')
            lines.append(message)
        else:
            lines.append(f"{row['id']}: p50={row['p50']:.2f}, p95={row['p95']:.2f}, max={row['max']:.2f} {row['unit']}")
    for message in warnings:
        print(f'::warning::{message}')
        lines.append(f'Warning: {message}')
    report['warnings'] = warnings
    summary = '\n'.join(lines) + '\n'
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    (out / f"{report['date']}.json").write_text(json.dumps(report, indent=2) + '\n')
    (out / f"{report['date']}.md").write_text(summary)
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as stream:
            stream.write(summary)
    print(summary)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
