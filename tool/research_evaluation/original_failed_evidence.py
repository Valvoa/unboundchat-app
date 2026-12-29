# SPDX-License-Identifier: MIT
"""Opt-in failed native evidence; private staging never proves retirement."""
import copy
import json
from pathlib import Path

from owned_original_model_exchange import TRANSPORT, _read_snapshot
from protocol import atomic_json

MAX_PARTIAL_BYTES = 8 * 1024 * 1024


def capture(agent, client, dispatcher):
    messages = getattr(agent, '_session_messages', None)
    if not isinstance(messages, list):
        raise ValueError('Original native partial history unavailable')
    result = copy.deepcopy(dict(
        result=dict(messages=messages, completed=False, failed=True),
        main_model_image_receipts=client.main_model_image_receipts,
        model_phase_receipts=client.model_phase_receipts,
        dispatcher_fault_delivery_receipts=getattr(dispatcher, 'dispatcher_delivery_receipts', []),
        search_fault_delivery_receipts=getattr(dispatcher, 'search_delivery_receipts', []),
        evaluation_scope='original_AIAgent_failed_native_partial_history'))
    # Preserve actual collector observations through a bounded stop. Empty or
    # absent collectors retain the legacy partial-result shape; the scorers
    # still verify native provenance, MAIN publication and settled ownership.
    for attribute, key in (
            ('pdf_delivery_receipts', 'fixed_terminal_pdf_delivery_receipts'),
            ('persisted_delivery_receipts', 'persisted_result_delivery_receipts')):
        receipts = getattr(dispatcher, attribute, [])
        if receipts:
            result[key] = copy.deepcopy(receipts)
    if len(json.dumps(result, allow_nan=False).encode('utf-8')) > MAX_PARTIAL_BYTES - 4096:
        raise ValueError('Original native partial history oversized')
    return result


def capture_on_failure(exchange, agent, client, dispatcher, primary):
    try:
        exchange.failed_native_snapshot = capture(agent, client, dispatcher)
    except Exception as error:
        exchange.failed_native_capture_error = type(error).__name__
        primary.add_note('Original partial evidence capture failed: ' + type(error).__name__)


def stage(directory, run_id, exchange):
    snapshot = getattr(exchange, 'failed_native_snapshot', None)
    if snapshot is not None:
        atomic_json(Path(directory) / 'protected-partial-ready.json', dict(
            version=1, run_id=run_id, operation='failed_native_partial_staging',
            transport=TRANSPORT, payload=snapshot))


def promote(directory, run_id, terminal):
    directory = Path(directory)
    path = directory / 'protected-partial-ready.json'
    if not path.exists():
        return None
    payload = terminal.get('payload', {})
    if (terminal.get('run_id') != run_id or terminal.get('operation') != 'terminal' or
            payload.get('status') != 'failed' or any(payload.get(key) is not True for key in (
                'owned_reasoner_retired', 'tool_worker_reaped', 'tool_broker_thread_retired'))):
        raise ValueError('Original partial evidence retirement unproven')
    envelope, digest = _read_snapshot(path, MAX_PARTIAL_BYTES)
    if (set(envelope) != {'version', 'run_id', 'operation', 'transport', 'payload'} or
            type(envelope['version']) is not int or envelope['version'] != 1 or
            envelope['run_id'] != run_id or envelope['operation'] != 'failed_native_partial_staging' or
            envelope['transport'] != TRANSPORT):
        raise ValueError('Original partial evidence identity')
    result = envelope['payload']
    if (not isinstance(result, dict) or not isinstance(result.get('result'), dict) or
            result['result'].get('completed') is not False or result['result'].get('failed') is not True or
            not isinstance(result['result'].get('messages'), list)):
        raise ValueError('Original partial evidence native failed state')
    result['partial_evidence_qualification'] = dict(
        failed_native_history=True, whole_agent_completed=False,
        model_worker_broker_retired=True, staging_sha256=digest, run_id=run_id, transport=TRANSPORT)
    atomic_json(directory / 'protected-partial-result.json', result)
    return digest


def load(directory, terminal, *, owned):
    directory = Path(directory)
    ordinary = directory / 'protected-result.json'
    if ordinary.exists():
        return json.loads(ordinary.read_text())
    partial = directory / 'protected-partial-result.json'
    if not owned or not partial.exists():
        return {}
    state = terminal.get('payload', {})
    if state.get('status') != 'failed' or any(state.get(key) is not True for key in (
            'owned_reasoner_retired', 'tool_worker_reaped', 'tool_broker_thread_retired')):
        raise ValueError('Original partial result retirement unproven')
    result, _ = _read_snapshot(partial, MAX_PARTIAL_BYTES)
    qualification = result.get('partial_evidence_qualification', {})
    if (qualification.get('model_worker_broker_retired') is not True or
            qualification.get('run_id') != terminal.get('run_id') or
            qualification.get('transport') != TRANSPORT or
            qualification.get('staging_sha256') != state.get('failed_native_partial_staging_sha256')):
        raise ValueError('Original partial result promotion unproven')
    return result
