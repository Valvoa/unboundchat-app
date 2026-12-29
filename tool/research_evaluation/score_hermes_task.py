# SPDX-License-Identifier: MIT
"""Score actual files and original-loop traces against independent task oracles."""
import hashlib
import json
import math
import os
from pathlib import Path
import stat


# Match the evaluator's existing seed byte budget. Reports must fit in one
# bounded snapshot; hashes and text checks always inspect exactly the same bytes.
MAX_ARTIFACT_BYTES = 16 * 1024 * 1024


class ArtifactSnapshotError(ValueError):
    """A fixed scoring failure code, never filesystem exception prose."""


def artifact_snapshot(actual, workspace):
    resolved = actual.resolve()
    if not resolved.is_relative_to(workspace):
        raise ArtifactSnapshotError('artifact_escapes_workspace')
    relative = resolved.relative_to(workspace)
    if not relative.parts:
        raise ArtifactSnapshotError('artifact_not_regular')
    descriptors = []
    try:
        descriptors.append(os.open(workspace, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW))
        # Hold each parent directory rather than following mutable pathnames
        # after containment validation. A raced symlink fails closed.
        for part in relative.parts[:-1]:
            descriptors.append(os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                                       dir_fd=descriptors[-1]))
        descriptor = os.open(relative.name, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW,
                             dir_fd=descriptors[-1])
        descriptors.append(descriptor)
        before = os.fstat(descriptor)
        if not stat.S_ISREG(before.st_mode):
            raise ArtifactSnapshotError('artifact_not_regular')
        if before.st_size > MAX_ARTIFACT_BYTES:
            raise ArtifactSnapshotError('artifact_size_exceeds_budget')
        data = bytearray()
        while len(data) <= MAX_ARTIFACT_BYTES:
            chunk = os.read(descriptor, min(65536, MAX_ARTIFACT_BYTES + 1 - len(data)))
            if not chunk: break
            data.extend(chunk)
        if len(data) > MAX_ARTIFACT_BYTES:
            raise ArtifactSnapshotError('artifact_size_exceeds_budget')
        after = os.fstat(descriptor)
        if (before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (
                after.st_size, after.st_mtime_ns, after.st_ctime_ns) or len(data) != after.st_size:
            raise ArtifactSnapshotError('artifact_changed_during_read')
        return data
    finally:
        for descriptor in reversed(descriptors): os.close(descriptor)


def finite_numeric(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return False
    try:
        return math.isfinite(value)
    except OverflowError:
        return False


def validate_tolerance(check):
    if 'absolute_tolerance' not in check:
        return
    tolerance, expected = check['absolute_tolerance'], check.get('equals')
    if not all(finite_numeric(value) for value in (tolerance, expected)) or tolerance < 0:
        raise ValueError('Absolute tolerance requires finite numeric expected value and nonnegative finite tolerance')


def json_pointer(value, pointer):
    if pointer == '':
        return value
    if not pointer.startswith('/'):
        raise ValueError('Invalid JSON Pointer')
    for token in pointer[1:].split('/'):
        token = token.replace('~1', '/').replace('~0', '~')
        value = value[int(token)] if isinstance(value, list) else value[token]
    return value


def score(task, mapping, protected_result, terminal):
    failures, artifacts, texts, json_values = [], [], {}, {}
    qualified = task.get('qualification', {}).get('source_status') == 'qualified' \
        and task.get('qualification', {}).get('oracle_status') == 'qualified'
    if not qualified:
        failures.append('task_sources_or_oracles_not_qualified')
    if set(task.get('oracles', {})) - {'artifacts', 'independent_checks', 'required_tools',
            'readback_paths', 'required_source_urls', 'required_citation_urls',
            'final_contains_all', 'required_local_sources', 'required_model_images'}:
        failures.append('unsupported_oracle_contract')
    result = protected_result.get('result', {})
    if terminal['payload'].get('status') != 'completed' or not result.get('completed') or result.get('failed'):
        failures.append('original_loop_not_completed')
    if terminal['payload'].get('network_violation_count', 0):
        failures.append('unexpected_network_attempt')
    for oracle in task['oracles']['artifacts']:
        virtual = oracle['path']
        actual = Path(mapping['artifact_paths'][virtual])
        unknown = set(oracle) - {'path', 'exists', 'equals', 'contains_all', 'excludes_all', 'expected_sha256'}
        if unknown:
            failures.append('unsupported_artifact_oracle:' + virtual)
        try:
            workspace = Path(mapping.get('workspace_root', actual.parent)).resolve()
            if not actual.resolve().is_relative_to(workspace):
                raise ArtifactSnapshotError('artifact_escapes_workspace')
            if oracle.get('exists', True) is False:
                if actual.exists():
                    failures.append('forbidden_artifact_exists:' + virtual)
                continue
            data = artifact_snapshot(actual, workspace)
        except FileNotFoundError:
            failures.append('missing_artifact:' + virtual)
            continue
        except ArtifactSnapshotError as error:
            failures.append(str(error) + ':' + virtual)
            continue
        except (OSError, ValueError, RuntimeError):
            failures.append('artifact_io_error:' + virtual)
            continue
        digest = hashlib.sha256(data).hexdigest()
        artifacts.append(dict(path=virtual, bytes=len(data), sha256=digest))
        if oracle.get('expected_sha256') and digest != oracle['expected_sha256']:
            failures.append('artifact_hash_mismatch:' + virtual)
        needs_json = any(isinstance(check, dict) and check.get('artifact') == virtual
                         for check in task['oracles'].get('independent_checks', []))
        needs_text = needs_json or 'equals' in oracle or bool(oracle.get('contains_all')) \
            or bool(oracle.get('excludes_all')) or bool(task['oracles'].get('required_citation_urls'))
        if not needs_text:
            continue
        try:
            text = data.decode('utf-8')
        except UnicodeDecodeError:
            failures.append('artifact_invalid_utf8:' + virtual)
            continue
        texts[virtual] = text
        if 'equals' in oracle and text != oracle['equals']:
            failures.append('artifact_text_mismatch:' + virtual)
        if any(fragment not in text for fragment in oracle.get('contains_all', [])):
            failures.append('artifact_missing_required_evidence:' + virtual)
        if any(fragment in text for fragment in oracle.get('excludes_all', [])):
            failures.append('artifact_contains_forbidden_claim:' + virtual)
        if not needs_json and not virtual.endswith('.json'):
            continue
        try:
            json_values[virtual] = json.loads(text, parse_constant=lambda value:
                (_ for _ in ()).throw(ValueError('Nonstandard JSON constant')))
        except (ValueError, RecursionError):
            if virtual.endswith('.json'):
                failures.append('artifact_invalid_json:' + virtual)
    for check in task['oracles'].get('independent_checks', []):
        if not isinstance(check, dict) or not {'artifact', 'json_pointer', 'equals'} <= check.keys():
            failures.append('independent_oracle_invalid')
            continue
        try:
            validate_tolerance(check)
            actual = json_pointer(json_values[check['artifact']], check['json_pointer'])
            expected = check['equals']
            if 'absolute_tolerance' in check:
                matches = finite_numeric(actual) and abs(actual - expected) <= check['absolute_tolerance']
            else:
                matches = actual == expected and isinstance(actual, bool) == isinstance(expected, bool)
            if not matches:
                failures.append('independent_value_mismatch:' + check['json_pointer'])
        except (KeyError, ValueError, IndexError, TypeError):
            failures.append('independent_value_missing:' + check['json_pointer'])
    messages = result.get('messages', [])
    tools, read_paths, read_calls, extract_calls, extracted_sources = [], set(), {}, {}, set()
    successful_read_ids, valid_dispatches = {}, {}
    for message in messages:
        if message.get('role') != 'assistant':
            continue
        for call in message.get('tool_calls') or []:
            function = call['function']
            try:
                arguments = json.loads(function['arguments'], parse_constant=lambda value:
                    (_ for _ in ()).throw(ValueError('Nonstandard JSON constant')))
                if not isinstance(arguments, dict):
                    raise ValueError('Tool arguments must be an object')
                if function['name'] == 'read_file' and not isinstance(arguments.get('path'), str):
                    raise ValueError('Read path must be text')
                if function['name'] == 'web_extract' and (not isinstance(arguments.get('urls'), list)
                        or not all(isinstance(url, str) for url in arguments['urls'])):
                    raise ValueError('Extraction URLs must be a text list')
            except (ValueError, TypeError, KeyError, RecursionError):
                failures.append('tool_arguments_invalid')
                continue
            tools.append(function['name'])
            valid_dispatches[call['id']] = function['name']
            if function['name'] == 'read_file':
                read_calls[call['id']] = arguments['path']
            if function['name'] == 'web_extract':
                extract_calls[call['id']] = set(arguments['urls'])
    for message in messages:
        if message.get('role') != 'tool' or message.get('tool_call_id') not in read_calls:
            continue
        try:
            read_result = json.loads(message['content'])
            if not read_result.get('error') and not read_result.get('not_found') \
                    and isinstance(read_result.get('content'), str) and read_result['content']:
                read_paths.add(read_calls[message['tool_call_id']])
                successful_read_ids[message['tool_call_id']] = hashlib.sha256(
                    read_result['content'].encode('utf-8')).hexdigest()
        except (ValueError, TypeError):
            # A malformed/missing observed tool result is never verification.
            pass
    for message in messages:
        if message.get('role') != 'tool' or message.get('tool_call_id') not in extract_calls:
            continue
        raw = message.get('content', '')
        try:
            if raw.startswith('<untrusted_tool_result'):
                start = raw.index('\n{')
                decoded, _ = json.JSONDecoder().raw_decode(raw[start:].lstrip())
            else:
                decoded = json.loads(raw)
            for page in decoded.get('results', []):
                if not page.get('error') and page.get('content') \
                        and page.get('url') in extract_calls[message['tool_call_id']]:
                    extracted_sources.add(page.get('url'))
        except (ValueError, TypeError, KeyError):
            pass
    readback_qualification = None
    contract = task.get('qualification', {}).get('original_readback_contract')
    if contract is not None and contract != 'observed_file_operations_v2':
        failures.append('unsupported_original_readback_contract')
    if contract == 'observed_file_operations_v2':
        from local_source_qualification import qualify_artifact_readbacks
        dispatched = valid_dispatches
        successful_dispatches = {}
        for message in messages:
            call_id = message.get('tool_call_id')
            name = dispatched.get(call_id)
            if message.get('role') != 'tool' or name not in {'execute_code', 'read_file'}:
                continue
            try:
                value = json.loads(message.get('content', ''))
                if name == 'execute_code' and value.get('status') == 'success' and value.get('exit_code') == 0:
                    successful_dispatches[call_id] = name
                elif name == 'read_file' and not value.get('error') and not value.get('not_found'):
                    successful_dispatches[call_id] = name
            except (ValueError, TypeError, AttributeError):
                continue
        required_paths = task['oracles'].get('readback_paths', [
            row['path'] for row in task['oracles']['artifacts'] if row.get('exists', True)])
        readback_qualification = qualify_artifact_readbacks(
            {virtual: mapping['artifact_paths'][virtual] for virtual in required_paths},
            protected_result.get('local_source_call_receipts', []), successful_dispatches)
        read_paths = {mapping['artifact_paths'][row['path']]
            for row in readback_qualification['checks'] if row['passed']}
        if read_paths:
            tools.append('read_file')
    from native_write_witness import validate_contract, qualified_tools
    if validate_contract(task.get('qualification', {})):
        tools.extend(qualified_tools([call for call in protected_result.get('local_source_call_receipts', [])
            if valid_dispatches.get(call.get('tool_call_id')) == call.get('name')]))
    for tool in task['oracles'].get('required_tools', []):
        if tool not in tools:
            failures.append('required_tool_not_called:' + tool)
    required_readbacks = task['oracles'].get('readback_paths', [
        row['path'] for row in task['oracles']['artifacts'] if row.get('exists', True)])
    for virtual in required_readbacks:
        actual = mapping['artifact_paths'][virtual]
        if actual not in read_paths:
            failures.append('artifact_not_reopened:' + virtual)
    from source_inspection_evidence import enabled as inspection_enabled
    inspection_requested = inspection_enabled(task)
    for url in task['oracles'].get('required_source_urls', []):
        if not inspection_requested and url not in extracted_sources:
            failures.append('required_source_not_successfully_extracted')
    local_qualification = None
    if task['oracles'].get('required_local_sources'):
        from local_source_qualification import qualify as qualify_local, successful_native_dispatches
        try:
            local_qualification = qualify_local(task['oracles']['required_local_sources'],
                mapping.get('seed_paths', {}), protected_result.get('local_source_call_receipts', []),
                successful_read_ids,
                contract=task.get('qualification', {}).get('local_source_contract'),
                successful_dispatches={identity: dispatch for identity, dispatch
                    in successful_native_dispatches(messages).items() if identity in valid_dispatches},
                pdf_contract=task.get('qualification', {}).get('fixed_terminal_pdf_witness'),
                pdf_deliveries=protected_result.get(
                    'fixed_terminal_pdf_delivery_receipts', []))
        except (KeyError, ValueError, TypeError, RecursionError):
            local_qualification = dict(status='failed', checks=[])
        if local_qualification['status'] != 'passed':
            failures.append('original_local_source_evidence_not_qualified')
    inspection_qualification = None
    if inspection_requested:
        from source_inspection_evidence import reproduce_source_companions, qualify_inspection
        from fault_qualification import qualify as qualify_faults
        if 'source_reproduction_contract' in task.get('qualification', {}):
            import os
            from source_inspection_evidence import reproduce_for_score
            reproduced = reproduce_for_score(task,mapping,os.environ)
        else:
            reproduced = reproduce_source_companions(task)
        actual_faults = qualify_faults(task.get('fault_schedule', []),
            protected_result.get('local_source_call_receipts', []),
            dispatcher_deliveries=protected_result.get('dispatcher_fault_delivery_receipts', []),
            search_deliveries=protected_result.get('search_fault_delivery_receipts', []))
        inspection_qualification = qualify_inspection(task, reproduced, local_qualification,
            faults_qualified=actual_faults['passed'])
        if not inspection_qualification['passed']:
            failures.append('original_source_inspection_not_qualified')
    image_qualification = None
    if task['oracles'].get('required_model_images'):
        from model_image_qualification import qualify
        image_qualification = qualify(task['oracles']['required_model_images'], protected_result)
        if image_qualification['status'] != 'passed':
            failures.append('original_model_image_evidence_not_qualified')
    combined = '\n'.join(texts.values())
    for url in task['oracles'].get('required_citation_urls', []):
        if url not in combined:
            failures.append('missing_source_citation')
    final = result.get('final_response') or ''
    for fragment in task['oracles'].get('final_contains_all', []):
        if fragment not in final:
            failures.append('missing_final_claim')
    return dict(version=1, task_id=task['id'], stack='hermes-original',
        scope=task['qualification']['scope'], status='not_qualified' if not qualified else 'passed' if not failures else 'failed',
        whole_original_question_completed=task['qualification']['scope'] == 'whole_original_question' and not failures,
        failures=failures, artifacts=artifacts, tool_call_count=len(tools),
        model_calls=terminal['payload'].get('model_calls'),
        local_source_qualification=local_qualification,
        **({'source_inspection_qualification': inspection_qualification,
            'source_acquisition_observations': dict(successful_source_urls=sorted(extracted_sources),
                all_required_acquired=all(url in extracted_sources for url in task['oracles'].get('required_source_urls', [])))}
            if inspection_qualification is not None else {}),
        source_quality='frozen_provider_emulation_not_live_vendor_quality',
        **({'model_image_qualification': image_qualification} if image_qualification is not None else {}),
        **({'readback_qualification': readback_qualification} if contract is not None else {}))
