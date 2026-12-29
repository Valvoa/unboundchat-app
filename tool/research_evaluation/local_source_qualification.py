# SPDX-License-Identifier: MIT
"""Capability mapping from native source reads to observed original file reads."""
from local_source_observer import (
    PDF_WITNESS_CONTRACT, _full_snapshot, arguments_sha256, snapshot,
    pdf_witness_observation_id, validate_pdf_witness_contract,
)
import hashlib
import json
from pathlib import Path

PROCESSING_CONTRACT = 'stable_native_source_processing_v1'
UNION_CONTRACT = 'stable_native_source_union_v1'


def qualify(requirements, seed_paths, calls, successful_read_call_ids, *, contract=None,
            successful_dispatches=None, pdf_contract=None, pdf_deliveries=None):
    if contract is not None:
        if contract == PDF_WITNESS_CONTRACT:
            return _qualify_pdf(requirements, seed_paths, calls,
                successful_dispatches or {}, pdf_contract, pdf_deliveries or [])
        if contract not in (PROCESSING_CONTRACT, UNION_CONTRACT):
            raise ValueError('Unsupported local source qualification contract')
        return _qualify_processing(requirements, seed_paths, calls, successful_dispatches or {}, contract=contract)
    checks = []
    for requirement in requirements:
        path = requirement['path']
        final = snapshot(seed_paths[path])
        expected_slice_sha256 = None
        if requirement['required_tool'] == 'read_file' or requirement.get('encoding') == 'text':
            lines = Path(seed_paths[path]).read_bytes().decode('utf-8').splitlines()
            offset, limit = requirement['offset'], requirement['limit']
            selected = lines[offset - 1:offset - 1 + limit]
            numbered = '\n'.join(f'{offset + index}|{line}' for index, line in enumerate(selected))
            expected_slice_sha256 = hashlib.sha256(numbered.encode('utf-8')).hexdigest()
        matched = []
        for call in calls:
            if call.get('name') != 'read_file' or call.get('tool_call_id') not in successful_read_call_ids:
                continue
            if expected_slice_sha256 is not None and (not isinstance(successful_read_call_ids, dict) or
                    successful_read_call_ids[call['tool_call_id']] != expected_slice_sha256):
                continue
            for read in call.get('local_source_read_receipts', []):
                before = read.get('before')
                if read.get('successful') is True and read.get('stable') is True and \
                        before == read.get('after') and before == final and before is not None and \
                        before['sha256'] == requirement['sha256'] and \
                        (expected_slice_sha256 is None or (
                            read.get('offset') == requirement['offset'] and
                            read.get('limit') == requirement['limit'] and
                            read.get('returned_content_sha256') == expected_slice_sha256)):
                    matched.append(call['tool_call_id'])
        checks.append(dict(path=path, passed=bool(matched), call_ids=matched,
            requested_app_capability=requirement['required_tool'], original_tool='read_file',
            selected_text_sha256=expected_slice_sha256,
            whole_file_content_delivered=False))
    return dict(status='passed' if all(row['passed'] for row in checks) else 'failed', checks=checks,
                mapping='actual original file-operation read and successful read_file dispatch')


def qualify_artifact_readbacks(artifact_paths, calls, successful_dispatches):
    """Credit whole final text artifacts via trusted actual operation receipts.

    Nested tools are bound to a successful outer original dispatcher invocation;
    model/code stdout is never parsed as readback evidence.
    """
    checks = []
    for virtual, path in artifact_paths.items():
        final = snapshot(path)
        matched = []
        lines, expected = [], None
        if final is not None:
            try:
                with Path(path).open('rb') as source:
                    data = source.read(8 * 1024 * 1024 + 1)
                if (len(data) <= 8 * 1024 * 1024
                        and hashlib.sha256(data).hexdigest() == final['sha256']
                        and snapshot(path) == final):
                    lines = data.decode('utf-8').splitlines()
                    numbered = '\n'.join(f'{index + 1}|{line}' for index, line in enumerate(lines))
                    expected = hashlib.sha256(numbered.encode('utf-8')).hexdigest()
            except (OSError, UnicodeError):
                lines, expected = [], None
        for call in calls:
            call_id = call.get('tool_call_id')
            name = call.get('name')
            if name not in {'execute_code', 'read_file'} or successful_dispatches.get(call_id) != name:
                continue
            for read in call.get('local_source_read_receipts', []):
                before = read.get('before')
                limit = read.get('limit')
                if (read.get('observer_contract') == 'observed_file_operations_v2'
                        and read.get('boundary') == 'original_file_operations.read_file'
                        and read.get('successful') is True and read.get('stable') is True
                        and final is not None and before == read.get('after') == final
                        and type(read.get('offset')) is int and read.get('offset') == 1
                        and type(limit) is int and len(lines) <= limit <= 2000
                        and lines and expected is not None
                        and read.get('returned_content_sha256') == expected):
                    matched.append(call_id)
        checks.append(dict(path=virtual, passed=bool(matched), call_ids=matched,
            final_sha256=final['sha256'] if final else None,
            proof='actual stable whole final file-operation read bound to successful original dispatcher'))
    return dict(status='passed' if all(row['passed'] for row in checks) else 'failed', checks=checks,
                contract='observed_file_operations_v2')


def validate_readback_contract(task):
    qualification = task.get('qualification', {})
    if ('original_readback_contract' in qualification
            and qualification['original_readback_contract'] != 'observed_file_operations_v2'):
        raise ValueError('Unsupported original readback qualification contract')
    if ('local_source_contract' in qualification
            and qualification['local_source_contract'] not in (
                PROCESSING_CONTRACT, UNION_CONTRACT, PDF_WITNESS_CONTRACT)):
        raise ValueError('Unsupported local source qualification contract')
    if qualification.get('local_source_contract') == PDF_WITNESS_CONTRACT:
        validate_pdf_task_contract(task)
    elif 'fixed_terminal_pdf_witness' in qualification:
        raise ValueError('Unselected fixed terminal PDF witness contract')


def successful_native_dispatches(messages):
    """Join actual assistant arguments and successful native TOOL history."""
    from local_source_observer import arguments_sha256
    descriptors, duplicated, results = {}, set(), {}
    seen_tool_ids, seen_assistant_ids = set(), set()
    for message in messages:
        if message.get('role') != 'assistant':
            continue
        for call in message.get('tool_calls') or []:
            try:
                identity, function = call['id'], call['function']
                if identity in seen_assistant_ids:
                    duplicated.add(identity)
                seen_assistant_ids.add(identity)
                name, args = function['name'], json.loads(function['arguments'])
                if identity in descriptors:
                    duplicated.add(identity)
                if name not in {'read_file', 'execute_code', 'terminal'} or not isinstance(args, dict):
                    continue
                descriptors[identity] = dict(name=name, arguments_sha256=arguments_sha256(args),
                    code_sha256=hashlib.sha256(args['code'].encode()).hexdigest()
                        if name == 'execute_code' and isinstance(args.get('code'), str) else None)
            except (KeyError, TypeError, ValueError):
                continue
    for message in messages:
        identity = message.get('tool_call_id')
        if message.get('role') != 'tool' or identity not in descriptors or identity in duplicated:
            continue
        if identity in seen_tool_ids:
            duplicated.add(identity)
            continue
        seen_tool_ids.add(identity)
        from local_source_observer import native_dispatch_receipt
        descriptor = descriptors[identity]
        try:
            body = json.loads(message.get('content', ''))
        except (TypeError, ValueError):
            continue
        status = native_dispatch_receipt(descriptor['name'], {}, identity, body, True)
        successful = status['successful']
        if descriptor['name'] == 'terminal':
            successful = (isinstance(body, dict) and body.get('error') in {None, ''}
                and type(body.get('exit_code')) is int and body['exit_code'] == 0
                and isinstance(body.get('output'), str) and bool(body['output']))
        if successful:
            from network_delivery_ack import content_digest
            from local_source_observer import bounded_output_string_descriptors
            results[identity] = dict(descriptor, stdout_truncated=status['stdout_truncated'],
                actual_tool_result_sha256=content_digest(message.get('content')),
                content_sha256=hashlib.sha256(body['content'].encode()).hexdigest()
                    if descriptor['name'] == 'read_file' else None,
                content_line_count=len(body['content'].split('\n'))
                    if descriptor['name'] == 'read_file' and body['content'] else 0,
                output_sha256=hashlib.sha256(body['output'].encode('utf-8')).hexdigest()
                    if descriptor['name'] in {'execute_code', 'terminal'}
                    and isinstance(body.get('output'), str) else None,
                output_delivery_descriptors=bounded_output_string_descriptors(body.get('output'))
                    if descriptor['name'] in {'execute_code', 'terminal'} else [])
    return {identity: row for identity, row in results.items() if identity not in duplicated}


def _qualify_processing(requirements, seed_paths, calls, successful_dispatches, *, contract=PROCESSING_CONTRACT):
    union = contract == UNION_CONTRACT
    checks = []
    for requirement in requirements:
        path = requirement['path']
        final = snapshot(seed_paths[path])
        lines = None
        if final is not None:
            try:
                with Path(seed_paths[path]).open('rb') as stream:
                    data = stream.read(8 * 1024 * 1024 + 1)
                if (len(data) <= 8 * 1024 * 1024
                        and hashlib.sha256(data).hexdigest() == final['sha256']
                        and snapshot(seed_paths[path]) == final):
                    lines = data.decode('utf-8').splitlines()
            except (OSError, UnicodeError):
                lines = None
        if lines is None:
            checks.append(dict(path=path, passed=False, observations=[],
                whole_file_content_delivered=False, nested_source_body_delivered_to_main=False,
                proof='refused missing, oversized, unstable or non-UTF8 source seed'))
            continue
        start, length = requirement.get('offset'), requirement.get('limit')
        valid_range = (type(start) is int and type(length) is int and 1 <= length <= 2000
                       and start >= 1 and start - 1 + length <= len(lines)
                       and (requirement['required_tool'] == 'read_file'
                            or requirement.get('encoding') == 'text'))
        matched = []
        for call in calls:
            identity = call.get('tool_call_id')
            history, dispatch = successful_dispatches.get(identity), call.get('native_source_dispatch_receipt')
            if (not valid_range or not isinstance(history, dict) or not isinstance(dispatch, dict)
                    or call.get('name') not in {'read_file', 'execute_code'}
                    or dispatch.get('contract') != 'native_source_dispatch_v1'
                    or dispatch.get('tool_call_id') != identity
                    or dispatch.get('name') != call.get('name') or call.get('name') != history.get('name')
                    or dispatch.get('original_dispatcher_called') is not True
                    or dispatch.get('successful') is not True or dispatch.get('arguments_match_input') is not True
                    or dispatch.get('arguments_sha256') != history.get('arguments_sha256')
                    or dispatch.get('code_sha256') != history.get('code_sha256')
                    or type(dispatch.get('stdout_truncated')) is not bool
                    or dispatch['stdout_truncated'] != history.get('stdout_truncated')):
                continue
            for read in call.get('local_source_read_receipts', []):
                offset, limit = read.get('offset'), read.get('limit')
                if (read.get('observer_contract') != 'observed_file_operations_v2'
                        or read.get('boundary') != 'original_file_operations.read_file'
                        or read.get('parent_tool_call_id') != identity
                        or read.get('parent_tool') != call.get('name')
                        or read.get('parent_arguments_sha256') != history['arguments_sha256']
                        or read.get('parent_code_sha256') != history.get('code_sha256')
                        or read.get('successful') is not True or read.get('stable') is not True
                        or final is None or read.get('before') != final or read.get('after') != final
                        or final['sha256'] != requirement['sha256']
                        or type(offset) is not int or type(limit) is not int
                        or offset < 1 or not 1 <= limit <= 2000 or (not union and offset > start)):
                    continue
                selected = lines[offset - 1:offset - 1 + limit]
                numbered = '\n'.join(f'{offset + index}|{line}' for index, line in enumerate(selected))
                returned_sha = hashlib.sha256(numbered.encode()).hexdigest()
                if ((not union and offset - 1 + len(selected) < start - 1 + length)
                        or read.get('returned_content_sha256') != returned_sha):
                    continue
                credited_length = len(selected)
                if call.get('name') == 'read_file':
                    if union:
                        credited_length = history.get('content_line_count')
                        if type(credited_length) is not int or not 1 <= credited_length <= len(selected):
                            continue
                        returned_sha = hashlib.sha256('\n'.join(
                            f'{offset + index}|{line}' for index, line in enumerate(selected[:credited_length])).encode()).hexdigest()
                    if history.get('content_sha256') != returned_sha:
                        continue
                matched.append(dict(call_id=identity, native_tool=call['name'], offset=offset, limit=limit,
                    returned_slice_sha256=returned_sha, stdout_truncated=dispatch['stdout_truncated'],
                    source_slice_delivered_to_main=(not union and call['name'] == 'read_file'),
                    **({'actual_end_exclusive':offset + credited_length,
                        'source_slice_available_in_native_tool_body':call['name'] == 'read_file',
                        'native_tool_body_observed':call['name'] == 'read_file',
                        'main_model_request_delivery_qualified':False} if union else {})))
        coverage = _merged_intervals(matched, start, length) if union and valid_range else []
        passed = coverage == [[start, start + length]] if union else bool(matched)
        checks.append(dict(path=requirement['path'], passed=passed, observations=matched,
            **({'covered_intervals': coverage, 'uncovered_intervals': _missing_intervals(coverage, start, length) if valid_range else []} if union else {}),
            whole_file_content_delivered=False, nested_source_body_delivered_to_main=False,
            proof='stable complete required range available to successful native source processing'))
    return dict(status='passed' if all(row['passed'] for row in checks) else 'failed', checks=checks,
                contract=contract)


def _merged_intervals(observations, start, length):
    merged = []
    for left, right in sorted((max(start, row["offset"]), min(start + length, row["actual_end_exclusive"])) for row in observations):
        if left >= right:
            continue
        if merged and left <= merged[-1][1]:
            merged[-1][1] = max(merged[-1][1], right)
        else:
            merged.append([left, right])
    return merged


def _missing_intervals(covered, start, length):
    cursor, gaps = start, []
    for left, right in covered:
        if cursor < left:
            gaps.append([cursor, left])
        cursor = right
    if cursor < start + length:
        gaps.append([cursor, start + length])
    return gaps


def validate_pdf_task_contract(task):
    """The opt-in must cover only declared pdf_read oracles and matching seeds."""
    qualification = task.get('qualification', {})
    if qualification.get('local_source_contract') != PDF_WITNESS_CONTRACT:
        raise ValueError('Fixed terminal PDF witness is not selected')
    contract = validate_pdf_witness_contract(
        qualification.get('fixed_terminal_pdf_witness'))
    requirements = task.get('oracles', {}).get('required_local_sources')
    if not isinstance(requirements, list) or not requirements:
        raise ValueError('Fixed terminal PDF witness requires local source oracles')
    expected = {}
    for row in requirements:
        if (not isinstance(row, dict)
                or set(row) - {'path', 'sha256', 'required_tool', 'source_url'}
                or row.get('required_tool') != 'pdf_read'
                or not isinstance(row.get('path'), str)
                or not isinstance(row.get('sha256'), str)):
            raise ValueError('Fixed terminal PDF witness requires exact pdf_read oracles')
        if row['path'] in expected:
            raise ValueError('Duplicate fixed terminal PDF source oracle')
        expected[row['path']] = row['sha256']
    pages = contract['pages']
    if ({row['path'] for row in pages} != set(expected)
            or any(expected.get(row['path']) != row['source_sha256'] for row in pages)):
        raise ValueError('Fixed terminal PDF pages do not match pdf_read oracles')
    for path, digest in expected.items():
        matching_seeds = [row for row in task.get('seed_files', [])
                          if isinstance(row, dict) and row.get('path') == path]
        seed = matching_seeds[0] if len(matching_seeds) == 1 else None
        if (not isinstance(seed, dict) or seed.get('sha256') != digest
                or str(seed.get('mime_type', '')).split(';')[0].strip().lower()
                    != 'application/pdf'):
            raise ValueError('Fixed terminal PDF oracle does not match a PDF seed')
    return contract


def _qualify_pdf(requirements, seed_paths, calls, successful_dispatches,
                 pdf_contract, deliveries):
    validate_pdf_witness_contract(pdf_contract)
    required = {row['path']: row for row in requirements
                if isinstance(row, dict) and row.get('required_tool') == 'pdf_read'}
    pages = pdf_contract['pages']
    if (len(required) != len(requirements)
            or {row['path'] for row in pages} != set(required)
            or any(required[row['path']].get('sha256') != row['source_sha256']
                   for row in pages)):
        raise ValueError('Fixed terminal PDF qualifier contract mismatch')
    utility = _full_snapshot(pdf_contract['executable_path'], limit=1024 * 1024)
    delivery_by_id, duplicate_deliveries = {}, set()
    for delivery in deliveries:
        identity = delivery.get('tool_call_id') if isinstance(delivery, dict) else None
        if identity in delivery_by_id:
            duplicate_deliveries.add(identity)
        delivery_by_id[identity] = delivery
    seen_calls, duplicate_calls = set(), set()
    for call in calls:
        identity = call.get('tool_call_id') if isinstance(call, dict) else None
        if identity in seen_calls:
            duplicate_calls.add(identity)
        seen_calls.add(identity)
    observations = {path: [] for path in required}
    expected_pages = {(row['path'], row['first_page'], row['last_page']): row
                      for row in pages}
    for call in calls:
        identity = call.get('tool_call_id')
        history = successful_dispatches.get(identity)
        dispatch = call.get('native_source_dispatch_receipt')
        delivery = delivery_by_id.get(identity)
        if (identity in duplicate_calls or identity in duplicate_deliveries
                or not isinstance(history, dict)
                or history.get('name') not in {'execute_code', 'terminal'}
                or not isinstance(dispatch, dict)
                or dispatch.get('contract') != 'native_source_dispatch_v1'
                or dispatch.get('tool_call_id') != identity
                or dispatch.get('name') != history['name']
                or dispatch.get('original_dispatcher_called') is not True
                or dispatch.get('arguments_match_input') is not True
                or dispatch.get('arguments_sha256') != history['arguments_sha256']
                or dispatch.get('code_sha256') != history.get('code_sha256')
                or not isinstance(delivery, dict)
                or delivery.get('tool_call_id') != identity
                or delivery.get('request_kind') != 'main'
                or type(delivery.get('model_request_sequence')) is not int
                or delivery['model_request_sequence'] < 1
                or delivery.get('actual_main_request_published') is not True
                or delivery.get('actual_tool_result_delivered_to_main') is not True):
            continue
        call_witnesses = call.get('fixed_terminal_pdf_witness_receipts', [])
        if not isinstance(call_witnesses, list) or not 1 <= len(call_witnesses) <= 128:
            continue
        complete_witnesses = [witness for witness in call_witnesses
            if isinstance(witness, dict) and witness.get(
                'complete_native_output_joined_to_outer_result') is True]
        observation_ids = [pdf_witness_observation_id(witness)
                           for witness in complete_witnesses]
        if (not complete_witnesses or None in observation_ids
                or len(observation_ids) != len(set(observation_ids))
                or any((witness.get('source_path'), witness.get('first_page'),
                        witness.get('last_page')) not in expected_pages
                       or witness.get('actual_parent_tool_call_id') != identity
                       or witness.get('parent_tool') != history['name']
                       or witness.get('outer_tool') != history['name']
                       for witness in complete_witnesses)):
            continue
        delivery_outputs = delivery.get('complete_native_outputs')
        if delivery_outputs is not None:
            if (not isinstance(delivery_outputs, list)
                    or len(delivery_outputs) != len(complete_witnesses)
                    or any(not isinstance(row, dict) for row in delivery_outputs)):
                continue
            delivered_ids = [row.get('observation_id') for row in delivery_outputs]
            if (None in delivered_ids or len(delivered_ids) != len(set(delivered_ids))
                    or set(delivered_ids) != set(observation_ids)):
                continue
        elif len(complete_witnesses) != 1:
            continue
        for witness in complete_witnesses:
            key = (witness.get('source_path'), witness.get('first_page'),
                   witness.get('last_page')) if isinstance(witness, dict) else None
            page = expected_pages.get(key)
            if page is None:
                continue
            exact_argv = [pdf_contract['executable_path'], '-layout', '-f',
                str(page['first_page']), '-l', str(page['last_page']),
                page['path'], '-']
            command = ' '.join(exact_argv)
            native_hashes = {
                arguments_sha256(dict(command=command)),
                arguments_sha256(dict(command=command, timeout=None, workdir=None)),
            }
            final = _full_snapshot(seed_paths.get(page['path'], ''))
            matching_delivery_descriptors = [row for row in
                history.get('output_delivery_descriptors', [])
                if isinstance(row, dict)
                and row.get('kind') == witness.get('native_output_delivery_kind')
                and row.get('sha256') == witness.get('complete_native_output_sha256')
                and row.get('bytes') == witness.get('complete_native_output_bytes')]
            observation_id = pdf_witness_observation_id(witness)
            matching_receipt_outputs = ([row for row in delivery_outputs
                if row.get('observation_id') == observation_id
                and row.get('source_path') == witness.get('source_path')
                and row.get('first_page') == witness.get('first_page')
                and row.get('last_page') == witness.get('last_page')
                and row.get('native_terminal_arguments_sha256')
                    == witness.get('native_terminal_arguments_sha256')
                and row.get('complete_native_output_sha256')
                    == witness.get('complete_native_output_sha256')
                and row.get('complete_native_output_bytes')
                    == witness.get('complete_native_output_bytes')]
                if delivery_outputs is not None else [])
            if (witness.get('contract_version') != PDF_WITNESS_CONTRACT
                    or witness.get('actual_parent_tool_call_id') != identity
                    or witness.get('parent_tool') != history['name']
                    or witness.get('parent_arguments_sha256') != history['arguments_sha256']
                    or witness.get('parent_code_sha256') != history.get('code_sha256')
                    or witness.get('outer_tool') != history['name']
                    or witness.get('outer_arguments_sha256') != history['arguments_sha256']
                    or witness.get('outer_code_sha256') != history.get('code_sha256')
                    or witness.get('native_terminal_arguments_sha256') not in native_hashes
                    or witness.get('fixed_utility_path') != pdf_contract['executable_path']
                    or witness.get('fixed_utility_sha256') != pdf_contract['executable_sha256']
                    or witness.get('fixed_utility_identity_before')
                        != witness.get('fixed_utility_identity_after')
                    or witness.get('fixed_utility_stable') is not True
                    or utility is None or utility['sha256'] != pdf_contract['executable_sha256']
                    or utility.get('identity') != witness.get('fixed_utility_identity_after')
                    or witness.get('exact_argv') != exact_argv
                    or witness.get('source_full_sha256') != page['source_sha256']
                    or witness.get('source_identity_before')
                        != witness.get('source_identity_after')
                    or witness.get('source_stable') is not True
                    or final is None or final['sha256'] != page['source_sha256']
                    or witness.get('source_bytes') != final['bytes']
                    or final.get('identity') != witness.get('source_identity_after')
                    or witness.get('successful_exit_code') != 0
                    or witness.get('native_terminal_successful') is not True
                    or witness.get('outer_dispatch_successful') is not True
                    or witness.get('native_output_delivered_in_outer_result') is not True
                    or witness.get('native_output_delivery_kind') not in {
                        'exact_raw_outer_output', 'exact_bounded_json_string_leaf'}
                    or len(matching_delivery_descriptors) != 1
                    or witness.get('complete_native_output_joined_to_outer_result') is not True
                    or not isinstance(witness.get('complete_native_output_sha256'), str)
                    or witness.get('outer_result_output_sha256')
                        != history.get('output_sha256')
                    or (delivery_outputs is not None
                        and len(matching_receipt_outputs) != 1)
                    or (delivery_outputs is None
                        and witness.get('complete_native_output_sha256')
                            != delivery.get('complete_native_output_sha256'))
                    or witness.get('outer_result_body_sha256')
                        != delivery.get('actual_native_result_sha256')
                    or delivery.get('actual_tool_result_sha256')
                        != history.get('actual_tool_result_sha256')
                    or type(witness.get('complete_native_output_bytes')) is not int
                    or witness['complete_native_output_bytes'] < 1):
                continue
            observations[page['path']].append(dict(call_id=identity,
                first_page=page['first_page'], last_page=page['last_page'],
                selected_text_layer_delivered_to_next_main=True,
                output_sha256=witness['complete_native_output_sha256']))
    checks = []
    for path in required:
        wanted = {(row['first_page'], row['last_page']) for row in pages
                  if row['path'] == path}
        found = {(row['first_page'], row['last_page']) for row in observations[path]}
        passed = bool(wanted) and found == wanted
        checks.append(dict(path=path, passed=passed,
            requested_app_capability='pdf_read', original_tool='terminal',
            observed_page_ranges=observations[path], selected_text_layer_only=True,
            ocr_claimed=False, layout_parity_claimed=False,
            whole_question_claimed=False))
    return dict(status='passed' if all(row['passed'] for row in checks) else 'failed',
        checks=checks, contract=PDF_WITNESS_CONTRACT,
        mapping='exact pinned pdftotext pages through native terminal and next MAIN delivery')


def validate_processing_sources(task, resolved_seed_bytes):
    """V1 is complete UTF-8 text-range processing, never binary/PDF parsing."""
    selected_contract = task.get('qualification', {}).get('local_source_contract')
    if selected_contract == PDF_WITNESS_CONTRACT:
        contract = validate_pdf_task_contract(task)
        seeds = {row['path']: row for row in task.get('seed_files', [])}
        for row in contract['pages']:
            seed, data = seeds.get(row['path']), resolved_seed_bytes.get(row['path'])
            mime = seed.get('mime_type', '') if isinstance(seed, dict) else ''
            if (not isinstance(data, bytes) or len(data) > 8 * 1024 * 1024
                    or not isinstance(mime, str)
                    or mime.split(';')[0].strip().lower() != 'application/pdf'
                    or hashlib.sha256(data).hexdigest() != row['source_sha256']):
                raise ValueError('Fixed terminal PDF witness requires matching PDF seed bytes')
        return
    if selected_contract not in (PROCESSING_CONTRACT, UNION_CONTRACT):
        return
    seeds = {row['path']: row for row in task.get('seed_files', [])}
    requirements = task.get('oracles', {}).get('required_local_sources', [])
    if not isinstance(requirements, list) or len(requirements) > 128:
        raise ValueError('Invalid native text source-processing requirements')
    for row in requirements:
        if (not isinstance(row, dict) or row.get('required_tool') not in {'read_file', 'execute_code'}
                or (row.get('encoding') != 'text' and not (row.get('required_tool') == 'read_file' and 'encoding' not in row))
                or type(row.get('offset')) is not int or type(row.get('limit')) is not int
                or row['offset'] < 1 or not 1 <= row['limit'] <= 2000):
            raise ValueError('Native source-processing v1 requires complete text ranges')
        path = row.get('path')
        seed, data = seeds.get(path), resolved_seed_bytes.get(path)
        raw_mime = seed.get('mime_type', 'text/plain') if seed else None
        mime = raw_mime.split(';')[0].strip().lower() if isinstance(raw_mime, str) else ''
        if (not isinstance(data, bytes) or len(data) > 8 * 1024 * 1024
                or not (mime.startswith('text/') or mime in {
                    'application/json', 'application/xml', 'application/xhtml+xml',
                    'application/javascript', 'application/csv', 'application/sql'})
                or hashlib.sha256(data).hexdigest() != row.get('sha256')):
            raise ValueError('Native source-processing v1 requires matching textual seed bytes')
        try:
            lines = data.decode('utf-8').splitlines()
        except UnicodeError as error:
            raise ValueError('Native source-processing v1 requires complete UTF-8 text') from error
        if row['offset'] - 1 + row['limit'] > len(lines):
            raise ValueError('Native source-processing v1 required range exceeds complete seed lines')
