# SPDX-License-Identifier: MIT
"""Prepare an explicit app-workspace mapping and frozen upstream provider corpus."""
import argparse
import base64
import hashlib
import json
import re
from pathlib import Path
from protocol import atomic_json
from source_representation import source_text_v1
from fixture_blobs import load_fixture_manifest
from score_hermes_task import validate_tolerance


def seed_bytes(seed, resolved=None):
    if "content_seed_path" in seed:
        reference, digest = seed["content_seed_path"], seed.get("sha256")
        if "content" in seed or "content_base64" in seed or not isinstance(reference, str) or \
                resolved is None or reference not in resolved or not isinstance(digest, str) or \
                not re.fullmatch("[0-9a-f]{64}", digest) or hashlib.sha256(resolved[reference]).hexdigest() != digest:
            raise ValueError("Invalid preceding seed alias")
        return resolved[reference]
    has_text, has_binary = 'content' in seed, 'content_base64' in seed
    if has_text == has_binary:
        raise ValueError('Seed requires exactly one text or base64 representation')
    if has_binary:
        if not isinstance(seed['content_base64'], str):
            raise ValueError('Binary seed must be base64 text')
        return base64.b64decode(seed['content_base64'], validate=True)
    if not isinstance(seed['content'], str):
        raise ValueError('Text seed must be a string')
    return seed['content'].encode('utf-8')


def prepare(task_path, corpus, profile, *, allow_supported_faults=False, allow_local_source_reads=False):
    task = load_fixture_manifest(task_path)
    from source_boundary import validate_task, FINITE_BOUNDARY, FINITE_SOURCE_CONTEXT
    validate_task(task)
    from native_write_witness import validate_contract
    validate_contract(task.get('qualification', {}))
    from original_common_tool_profile import validate_profile
    validate_profile(task.get('qualification', {}))
    from workspace_namespace import task_namespace
    namespace = task_namespace(task)
    from local_source_qualification import PDF_WITNESS_CONTRACT, validate_readback_contract
    validate_readback_contract(task)
    from source_inspection_evidence import enabled as inspection_enabled
    inspection_requested = inspection_enabled(task)
    corpus, profile = Path(corpus).resolve(), Path(profile).resolve()
    qualification = task.get('qualification', {})
    if qualification.get('source_status') != 'qualified' or qualification.get('oracle_status') != 'qualified':
        raise ValueError('Refusing to execute an unqualified factual task')
    if set(task.get('oracles', {})) - {'artifacts', 'independent_checks', 'required_tools',
            'readback_paths', 'required_source_urls', 'required_citation_urls',
            'final_contains_all', 'required_local_sources', 'required_model_images'}:
        raise ValueError('Unsupported oracle contract; refuse model spending')
    from permission_controls import validate as validate_controls
    controls = task.get('permission_controls', [])
    control_mapping = validate_controls(controls, [row['url'] for row in task.get('source_routes', [])],
                                       [row['path'] for row in task['oracles']['artifacts']], task=task)
    from permission_recovery import validate as validate_recovery, USER_MESSAGE
    recovery=validate_recovery(task)
    schedule = task.get('fault_schedule', [])
    from source_faults import child_conflict_from_schedule
    child_conflict = child_conflict_from_schedule(schedule, qualification.get('child_conflict_protocol'))
    from dispatcher_faults import from_schedule as dispatcher_from_schedule
    from source_faults import search_fault_from_schedule
    search_fault_from_schedule(schedule, qualification.get('search_fault_protocol'), qualification.get('search_fault_scope'))
    from dispatcher_faults import PROTOCOL as DISPATCHER_PROTOCOL
    if 'dispatcher_fault_urls' in qualification and not isinstance(qualification['dispatcher_fault_urls'], list):
        raise ValueError('Invalid declared dispatcher URLs')
    if 'dispatcher_fault_protocol' in qualification and qualification['dispatcher_fault_protocol'] != DISPATCHER_PROTOCOL:
        raise ValueError('Invalid explicit dispatcher fault protocol')
    dispatcher_from_schedule(schedule, qualification.get('dispatcher_fault_protocol'),
        admitted_urls=qualification.get('dispatcher_fault_urls'),
        known_urls=[row['url'] for row in task.get('source_routes', [])])
    from network_pause_restore import from_schedule, PROTOCOL
    if 'network_fault_protocol' in qualification and qualification['network_fault_protocol'] != PROTOCOL:
        raise ValueError('Invalid explicit network fault protocol')
    from_schedule(schedule, qualification.get('network_fault_protocol'))
    if schedule and not allow_supported_faults:
        raise ValueError('This adapter has not qualified scheduled upstream faults')
    if schedule:
        from source_faults import validate_source_faults
        from permission_faults import validate_permission_faults
        if any(item.get('boundary') not in {'source', 'control', 'network', 'dispatcher', 'search', 'child_model_response'} for item in schedule):
            raise ValueError('Unqualified original fault boundary')
        from network_pause_restore import from_schedule
        from_schedule(schedule, task.get('qualification', {}).get('network_fault_protocol'))
        validate_source_faults([item for item in schedule if item['boundary'] == 'source'],
                              len(task.get('source_routes', [])))
        validate_permission_faults([item for item in schedule if item['boundary'] == 'control'])
    for check in task.get('oracles', {}).get('independent_checks', []):
        if not isinstance(check, dict) or not {'artifact', 'json_pointer', 'equals'} <= check.keys() \
                or set(check) - {'artifact', 'json_pointer', 'equals', 'absolute_tolerance', 'oracle_basis'} \
                or not isinstance(check['artifact'], str) \
                or not isinstance(check['json_pointer'], str) \
                or ('oracle_basis' in check and (not isinstance(check['oracle_basis'], str) \
                    or not check['oracle_basis'].strip())):
            raise ValueError('Malformed independent oracle; refuse model spending')
        validate_tolerance(check)
    local_requirements = task.get('oracles', {}).get('required_local_sources', [])
    if local_requirements and not allow_local_source_reads:
        raise ValueError('Original local-source dispatch evidence is not yet qualified; refuse model spending')
    if not isinstance(local_requirements, list) or len(local_requirements) > 128:
        raise ValueError('Invalid local-source oracle list')
    for row in local_requirements:
        if not isinstance(row, dict) or not {'path', 'sha256', 'required_tool'} <= set(row) or \
                set(row) - {'path', 'sha256', 'required_tool', 'encoding', 'offset', 'limit', 'source_url'} or \
                not isinstance(row['path'], str) or not isinstance(row['sha256'], str) or \
                not re.fullmatch('[0-9a-f]{64}', row['sha256']) or \
                not isinstance(row['required_tool'], str) or not isinstance(row.get('encoding', 'base64'), str) or \
                row['required_tool'] not in {'pdf_read', 'execute_code', 'read_file'} or \
                row.get('encoding', 'base64') not in {'text', 'base64'}:
            raise ValueError('Invalid local-source oracle')
        if 'source_url' in row:
            origin = row['source_url']
            routes = [route for route in task.get('source_routes', [])
                      if route.get('url') == origin and route.get('seed_path') == row['path']]
            captures = [capture for capture in task.get('source_receipts', [])
                        if capture.get('url') == origin]
            if (not isinstance(origin, str) or not origin.startswith('https://')
                    or len(routes) != 1 or routes[0].get('sha256') != row['sha256']
                    or len(captures) != 1 or captures[0].get('sha256') != row['sha256']
                    or origin not in task.get('oracles', {}).get('required_citation_urls', [])):
                raise ValueError('Local source origin/citation binding mismatch')
        if row['required_tool'] == 'read_file' or row.get('encoding') == 'text':
            if row['required_tool'] == 'pdf_read' or any(type(row.get(key)) is not int for key in ('offset', 'limit')) or \
                    row['offset'] < 1 or not 1 <= row['limit'] <= 2000:
                raise ValueError('Text local-source oracle requires an exact valid range')
        elif 'offset' in row or 'limit' in row:
            raise ValueError('Binary local-source oracle cannot silently ignore a range')
    representation = task.get('hermes_provider_representation', 'captured_bytes')
    if representation not in {'captured_bytes', 'source_text_v1'}:
        raise ValueError('Unsupported declared provider representation')
    sources = {}
    receipts = {row['url']: row for row in task.get('source_receipts', [])}
    seed_rows = {}
    resolved_seeds = {}
    if len(task.get("seed_files", [])) > 128:
        raise ValueError("Seed list exceeds existing evaluation bound")
    for seed in task.get('seed_files', []):
        path = seed['path']
        if not isinstance(path, str) or not path.startswith('/chat/') or any(part in {'', '.', '..'} for part in path[1:].split('/')) or '\\' in path:
            raise ValueError('Invalid canonical chat seed path')
        data = seed_bytes(seed, resolved_seeds)
        if len(data) > 8 * 1024 * 1024:
            raise ValueError('Seed exceeds existing evaluation bound')
        if seed['path'] in seed_rows:
            raise ValueError('Duplicate seed path')
        seed_rows[seed['path']] = seed
        resolved_seeds[path] = data
    from local_source_qualification import validate_processing_sources
    validate_processing_sources(task, resolved_seeds)
    inspection_receipt = None
    if inspection_requested:
        import os
        from source_inspection_evidence import reproduce_external_profile
        inspection_receipt = reproduce_external_profile(task_path, task, resolved_seeds, os.environ)
    from original_vision_proof import validate_task as validate_images, supports_vision
    model_profile = task.get('model_profile', {'supports_vision': False})
    if model_profile is None:
        raise ValueError('Explicit model profile must be a strict capability map')
    supports_vision(model_profile)
    seeded_images = validate_images(task, resolved_seeds)
    corpus.mkdir(parents=True, exist_ok=True, mode=0o700)
    if inspection_receipt is not None:
        import os
        receipt_path = corpus / 'source-inspection-reproduction.json'
        descriptor = os.open(receipt_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(descriptor, 'w', encoding='utf-8') as stream:
            json.dump(inspection_receipt, stream, indent=2)
            stream.write('\n')
    for index, route in enumerate(task['source_routes']):
        if route.get('status_code', 200) != 200:
            raise ValueError('Only frozen successful-source baseline routes are qualified')
        if any(key in route for key in ('body_base64', 'content_base64')):
            raise ValueError('Unsupported route byte representation; use an explicit seeded source')
        if ('body' in route) == ('seed_path' in route):
            raise ValueError('Source route requires exactly one body or seed_path')
        if 'seed_path' in route:
            seed = seed_rows.get(route['seed_path'])
            if seed is None:
                raise ValueError('Source route references undeclared seed')
            data = resolved_seeds[seed['path']]
            mime = route.get('headers', {}).get('content-type', '').split(';')[0].strip().lower()
            if not mime or mime != str(seed.get('mime_type', '')).split(';')[0].strip().lower() or \
                    len(data) > 8 * 1024 * 1024 or \
                    route.get('sha256') != hashlib.sha256(data).hexdigest():
                raise ValueError('Seeded source MIME/size/hash mismatch')
        else:
            if not isinstance(route['body'], str):
                raise ValueError('Source body must be text')
            data = route['body'].encode('utf-8')
        digest = hashlib.sha256(data).hexdigest()
        if receipts.get(route['url'], {}).get('sha256') != digest:
            raise ValueError('Route differs from independently captured public source')
        name = f'source-{index:03d}.html'
        (corpus / name).write_bytes(data)
        provider_name, provider_digest = name, digest
        content_type = route.get('headers', {}).get('content-type', '').split(';')[0].lower()
        if representation == 'source_text_v1' and content_type in {'text/html', 'application/xhtml+xml'}:
            provider_name = f'source-{index:03d}.provider-text'
            provider_data = source_text_v1(data.decode('utf-8')).encode('utf-8')
            (corpus / provider_name).write_bytes(provider_data)
            provider_digest = hashlib.sha256(provider_data).hexdigest()
        sources[route['url']] = dict(path=provider_name, sha256=provider_digest,
            captured_source_path=name, captured_source_sha256=digest,
            representation=representation, captured_mime_type=content_type,
            seed_path=route.get('seed_path'))
    mappings = {}
    question = task['question']
    if task.get('source_boundary') == FINITE_BOUNDARY:
        question += '\n\n' + FINITE_SOURCE_CONTEXT
    if task['source_routes']:
        question += '\n\nSupplied source URLs:\n' + '\n'.join(route['url'] for route in task['source_routes'])
    artifacts = task['oracles']['artifacts']
    for artifact in artifacts:
        virtual_path = artifact['path']
        if not virtual_path.startswith('/chat/'):
            raise ValueError('Expected explicit app workspace artifact path')
        relative = Path(virtual_path.removeprefix('/chat/'))
        if '..' in relative.parts:
            raise ValueError('Artifact path escapes workspace')
        actual = profile / 'workspace' / relative
        mappings[virtual_path] = str(actual)
        if namespace is None:
            question = question.replace(virtual_path, str(actual))
    if namespace is None and task.get('original_question_id') and artifacts:
        # Original prompt keeps its original /chat directory. The explicit
        # bounded scope's supplied artifact names take precedence on both stacks.
        legacy = '/chat/' + task['original_question_id'] + '/'
        actual_directory = str(Path(next(iter(mappings.values()))).parent) + '/'
        question = question.replace(legacy, actual_directory)
    seed_paths = {}
    for seed in task.get('seed_files', []):
        path = seed['path']
        if not path.startswith('/chat/'):
            raise ValueError('Seed file must belong to virtual chat workspace')
        actual = profile / 'workspace' / path.removeprefix('/chat/')
        if not actual.resolve().is_relative_to((profile / 'workspace').resolve()):
            raise ValueError('Seed path escapes workspace')
        actual.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        data = resolved_seeds[seed['path']]
        if len(data) > 16 * 1024 * 1024:
            raise ValueError('Seed exceeds evaluation byte budget')
        actual.write_bytes(data)
        if path in seed_paths:
            raise ValueError('Duplicate seed path')
        seed_paths[path] = str(actual)
        if namespace is None:
            question = question.replace(path, str(actual))
    for row in local_requirements:
        if row['path'] not in seed_paths:
            raise ValueError('Local-source oracle does not identify a declared seed')
        data = Path(seed_paths[row['path']]).read_bytes()
        if len(data) > 8 * 1024 * 1024 or hashlib.sha256(data).hexdigest() != row['sha256']:
            raise ValueError('Local-source seed bytes do not match independent oracle')
    mapped_controls = json.loads(json.dumps(controls))
    for row in mapped_controls:
        if row['category'] == 'workspace_artifact_write' and namespace is None:
            row['match']['resources'] = [mappings[path] for path in row['match']['resources']]
    if recovery:
        (corpus / 'second-user-message.txt').write_text(USER_MESSAGE)
    atomic_json(corpus / 'manifest.json', dict(version=1, sources=sources, search={},
        **({'permission_recovery_protocol':qualification['permission_recovery_protocol']} if recovery else {}),
        source_boundary=task.get('source_boundary'),
        **({'child_conflict_protocol':qualification['child_conflict_protocol']} if child_conflict else {}),
        workspace_namespace=namespace,
        **({key:qualification[key] for key in ('dispatcher_fault_protocol','dispatcher_fault_urls') if key in qualification}),
        **({'network_fault_protocol': qualification['network_fault_protocol']} if 'network_fault_protocol' in qualification else {}),
        **({key:qualification[key] for key in ('search_fault_protocol','search_fault_scope') if key in qualification}),
        **({'required_tool_contract':qualification['required_tool_contract']} if 'required_tool_contract' in qualification else {}),
        **({'local_source_contract':qualification['local_source_contract'],
            'fixed_terminal_pdf_witness':qualification['fixed_terminal_pdf_witness']}
           if qualification.get('local_source_contract') == PDF_WITNESS_CONTRACT else {}),
        **({'tool_availability_profile':qualification['tool_availability_profile']} if 'tool_availability_profile' in qualification else {}),
        model_profile=model_profile,
        seeded_images=[dict(image, path=image['virtual_path'] if namespace else seed_paths[image['virtual_path']]) for image in seeded_images],
        fault_schedule=schedule,
        **({'unlisted_permission_policy': qualification['unlisted_permission_policy']} if 'unlisted_permission_policy' in qualification else {}),
        permission_controls=mapped_controls, permission_control_mapping=control_mapping,
        classification='frozen primary-source provider emulation, not live provider quality',
        representation=representation))
    namespace_note = ('Workspace /chat is a real isolated directory containing only the supplied workspace files. Use the original /chat paths; other host/control paths are unavailable.' if namespace else
        'Workspace mapping is explicit: app /chat paths are isolated local Hermes workspace files. This does not change the requested evidence or numerical oracles.')
    search_note = ('Search fault qualification is limited to direct public web_search; native nested searches continue unchanged and do not qualify this fault.' if qualification.get('search_fault_protocol') else '')
    from original_child_conflict import instruction
    conflict_note = instruction(child_conflict) if child_conflict else ''
    (corpus / 'prompt.txt').write_text(question + '\n' + namespace_note +
        ('\n' + search_note if search_note else '') +
        ('\n' + conflict_note if conflict_note else ''))
    mapping = dict(version=1, task_id=task['id'], scope=qualification['scope'],
                   artifact_paths=mappings, seed_paths=seed_paths, workspace_root=str(profile / 'workspace'),
                   permission_control_mapping=control_mapping,
                   original_task=str(Path(task_path).resolve()))
    if 'source_reproduction_contract' in qualification:
        mapping['source_inspection_manifest_sha256'] = inspection_receipt['task_sha256']
    atomic_json(corpus / 'task-mapping.json', mapping)
    return dict(task_id=task['id'], source_count=len(sources), artifact_count=len(mappings),
                scope=qualification['scope'])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--task', required=True)
    parser.add_argument('--corpus', required=True)
    parser.add_argument('--profile', required=True)
    args = parser.parse_args()
    print(json.dumps(prepare(args.task, args.corpus, args.profile)))


if __name__ == '__main__':
    main()
