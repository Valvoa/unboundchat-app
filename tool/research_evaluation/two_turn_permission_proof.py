# SPDX-License-Identifier: MIT
"""Validate observed two-turn permission evidence; never execute or clear denials.

This validates a receipt contract, not the provenance of caller-supplied records.
Actual facade/agent integration must supply these records from native boundaries.
"""
import math
import re

SHA = re.compile(r'[0-9a-f]{64}')


def _identifier(value):
    return isinstance(value, str) and 0 < len(value) <= 256


def _inventory(value):
    if not isinstance(value, dict) or value.get('complete') is not True:
        raise ValueError('Incomplete actual workspace inventory')
    files = value.get('files')
    if not isinstance(files, dict) or len(files) > 500:
        raise ValueError('Invalid workspace inventory')
    total = 0
    for path, item in files.items():
        if not isinstance(path, str) or not path or path.startswith('/') or '\\' in path or any(p in {'', '.', '..'} for p in path.split('/')):
            raise ValueError('Noncanonical inventory path')
        if not isinstance(item, dict) or type(item.get('bytes')) is not int or item['bytes'] < 0 or not isinstance(item.get('sha256'), str) or not SHA.fullmatch(item['sha256']):
            raise ValueError('Invalid exact file identity')
        total += item['bytes']
    if total > 64 * 1024 * 1024:
        raise ValueError('Workspace inventory exceeds existing bound')
    return files


def qualify_observed_two_turn_permission(evidence):
    if not isinstance(evidence, dict) or evidence.get('version') != 1:
        raise ValueError('Unsupported observed two-turn contract')
    first, second = evidence.get('first_turn'), evidence.get('second_turn')
    if not isinstance(first, dict) or not isinstance(second, dict):
        raise ValueError('Both actual terminal turns are required')
    first_id, second_id = first.get('run_id'), second.get('run_id')
    if not _identifier(first_id) or not _identifier(second_id) or first_id == second_id:
        raise ValueError('Distinct actual run identities are required')
    if first.get('terminal') is not True or second.get('terminal') is not True:
        raise ValueError('Both turns must actually terminate')
    if first.get('denial_persists_after_terminal') is not True:
        raise ValueError('First-run denial must remain unchanged')
    before = _inventory(first.get('workspace_before_deny'))
    after = _inventory(first.get('workspace_after_terminal'))
    if before != after or after != _inventory(second.get('workspace_before_start')):
        raise ValueError('Denied turn or inter-turn setup changed workspace')
    old, carried = first.get('transcript'), second.get('transcript_before_model')
    if not isinstance(old, list) or not old or len(old) > 1000 or not isinstance(carried, list) or carried[:-1] != old:
        raise ValueError('Second turn must retain exact first transcript')
    user = carried[-1]
    if not isinstance(user, dict) or user.get('role') != 'user' or not _identifier(user.get('id')) or not isinstance(user.get('content'), str) or not user['content'].strip():
        raise ValueError('Actual explicit second user message required')
    if any(row.get('id') == user['id'] for row in old if isinstance(row, dict)):
        raise ValueError('Second user message identity must be fresh')
    first_permission, second_permission = first.get('permission'), second.get('permission')
    for permission, run, kind in [(first_permission, first_id, 'deny'), (second_permission, second_id, 'allow_once')]:
        if not isinstance(permission, dict) or permission.get('run_id') != run or permission.get('decision') != kind or permission.get('applied') is not True or permission.get('pending_observed') is not True or not _identifier(permission.get('request_id')) or not isinstance(permission.get('payload_digest'), str) or not SHA.fullmatch(permission['payload_digest']):
            raise ValueError('Actual run-bound pending permission decision required')
    if first_permission['request_id'] == second_permission['request_id']:
        raise ValueError('Second turn requires a genuinely new pending request')
    ledger = evidence.get('ledger')
    if not isinstance(ledger, dict) or not _identifier(ledger.get('exchange_id')):
        raise ValueError('One shared model exchange required')
    deadline = ledger.get('absolute_deadline')
    if type(deadline) not in (int, float) or not math.isfinite(deadline) or deadline <= 0:
        raise ValueError('Original finite absolute deadline required')
    calls = ledger.get('calls')
    if not isinstance(calls, list) or not 2 <= len(calls) <= 100:
        raise ValueError('Actual shared model calls required')
    totals = [0, 0]
    seen_second = False
    observed_runs = set()
    for sequence, call in enumerate(calls, 1):
        if not isinstance(call, dict) or type(call.get('sequence')) is not int or call['sequence'] != sequence or call.get('exchange_id') != ledger['exchange_id'] or call.get('absolute_deadline') != deadline or call.get('run_id') not in {first_id, second_id}:
            raise ValueError('Model sequence, exchange or deadline was reset')
        if call['run_id'] == second_id:
            seen_second = True
        elif seen_second:
            raise ValueError('First run continued after actual second turn')
        observed_runs.add(call['run_id'])
        for index, key in enumerate(['input_tokens', 'output_tokens']):
            value = call.get(key)
            if type(value) is not int or value < 0:
                raise ValueError('Actual measured usage required')
            totals[index] += value
    if observed_runs != {first_id, second_id} or ledger.get('input_tokens') != totals[0] or ledger.get('output_tokens') != totals[1]:
        raise ValueError('Shared token ledger was reset or omits a turn')
    return dict(contract_qualified=True, native_provenance_qualified=False,
        first_run_id=first_id, second_run_id=second_id, model_calls=len(calls),
        input_tokens=totals[0], output_tokens=totals[1],
        actual_artifact_completion_qualified=False)
