# SPDX-License-Identifier: MIT
"""Bounded numeric projection for gate tails. Never serialize input mappings."""
import math
import re
import statistics


_PHASE = re.compile(r'(?:started|pairing|select|not_started|complete|burst_window|observe_fetch_(?:0|300|900)|latency_request_(?:0|300|900)|burst_request_[0-9])\Z')


def numbers(source, keys):
    if not isinstance(source, dict):
        return {}
    return {key: value for key in keys
            if type(value := source.get(key)) in (int, float)
            and abs(value) <= 10**15 and math.isfinite(value)}


def fields(source, keys):
    return ' '.join(f'{key}={value}' for key, value in numbers(source, keys).items())


def format_wake(case):
    """At most 19 lines / 8 KiB, even for malformed or untrusted receipts.

    Unknown keys, string values (including numeric strings), nested data and
    nonfinite numbers are discarded. Phase strings use a closed grammar.
    """
    burst = case.get('wakeBurst', [])
    burst = burst[:10] if isinstance(burst, list) else []
    values = [row['publishToEngineMs'] for row in burst
              if 'publishToEngineMs' in numbers(row, ['publishToEngineMs'])]
    if case.get('status') == 'passed':
        return ('HOSTED WAKE ' + fields({'maxMs': max(values), 'medianMs': statistics.median(values)},
                                      ['maxMs', 'medianMs'])) if values else 'HOSTED WAKE'
    progress = case.get('progress')
    current = progress[0] if isinstance(progress, list) and len(progress) == 1 and isinstance(progress[0], dict) else {}
    phase = case.get('phase', current.get('phase'))
    phase = phase if isinstance(phase, str) and _PHASE.fullmatch(phase) else 'unknown'
    lines = [f'HOSTED WAKE BEGIN phase={phase}']
    for name in ('start', 'failure'):
        host = case.get('wakeHost', {}).get(name, {}) if isinstance(case.get('wakeHost'), dict) else {}
        lines.append('HOSTED WAKE host=' + name + ' ' + fields(host, [
            'load1', 'load5', 'load15', 'children', 'observedAfterMs',
            'dartMinusHarnessMinMs', 'dartMinusHarnessMaxMs']))
    samples = case.get('wakeLatencies', [])
    samples = samples[:3] if isinstance(samples, list) else []
    for kind, rows in [('probe', samples), ('burst', burst)]:
        for index, row in enumerate(rows):
            lines.append(f'HOSTED WAKE {kind} index={index} ' + fields(row, [
                'phaseDelayMs', 'publishToEngineMs', 'publishToRelayAcceptMs',
                'relayAcceptToFetchStartMs', 'publishToFetchMs',
                'fetchStartToCompletedMs', 'fetchCompletedToEngineMs',
                'fetchStartToEngineMs']) + ' pre ' + fields(
                    row.get('budgetBefore') if isinstance(row, dict) else {},
                    ['budgetDelayMs', 'windowRemainingMs', 'fetchesUsed']))
    lines.append('HOSTED WAKE after ' + fields(case.get('wakeBudgetAfter'), [
        'budgetDelayMs', 'windowRemainingMs', 'fetchesUsed', 'observationFailed']))
    lines.append('HOSTED WAKE END')
    return '\n'.join(lines)


def observe_wake_host(root, observations, child_count):
    """Sample each marker once, from the existing 100 ms receipt poll.

    Marker mtime is the host kernel wall clock. Dart brackets that write with
    its own clock; the resulting offset estimate avoids treating poll delay as
    clock drift. Filesystem mtime may use a coarse kernel clock. observedAfterMs exposes the host sample's observation lag.
    No argv, environment, child output or arbitrary strings are inspected.
    """
    import os
    import time
    for point in ('start', 'failure'):
        if point in observations:
            continue
        marker = root / f'wake-{point}.clock'
        try:
            stat = marker.stat()
        except FileNotFoundError:
            continue
        load = os.getloadavg()
        now_ms = time.time_ns() / 1_000_000
        marker_ms = stat.st_mtime_ns / 1_000_000
        observations[point] = dict(load1=load[0], load5=load[1], load15=load[2],
                                   children=child_count(), markerMs=marker_ms,
                                   observedAfterMs=round(now_ms - marker_ms, 3))


def finish_wake_host(case, observations):
    result = {}
    for point, host in observations.items():
        result[point] = numbers(host, ['load1', 'load5', 'load15', 'children', 'observedAfterMs'])
        clock = numbers(case.get('wakeClock_' + point), ['beforeMs', 'afterMs'])
        if len(clock) == 2:
            result[point].update(
                dartMinusHarnessMinMs=round(clock['beforeMs'] - host['markerMs'], 3),
                dartMinusHarnessMaxMs=round(clock['afterMs'] + 1 - host['markerMs'], 3))
    return result
