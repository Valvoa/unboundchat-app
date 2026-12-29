# SPDX-License-Identifier: MIT
"""Prepare a new paired fixture without dispatch, grants, or source mutation.

Usage: paired_fixture_preparation.py MANIFEST APPROVED_BOUNDARY_TEMPLATE
       --task-id NEW DESTINATION
The template selects capture URLs (including an empty set); preparation never
expands browser/auxiliary authority. Source content-type values stay exact.
"""
import argparse
import copy
import hashlib
import json
import os
from pathlib import Path
import re
import stat
from urllib.parse import urlsplit

from fixture_blobs import copy_referenced_fixture_blobs, resolve_fixture_blobs
from prepare_hermes_task import seed_bytes
from permission_controls import validate as validate_controls
from source_boundary import validate_task as validate_source_boundary
from local_source_qualification import validate_processing_sources, validate_readback_contract
from native_write_witness import validate_contract
from workspace_namespace import task_namespace

MAX_MANIFEST_BYTES = 4 * 1024 * 1024
MAX_BOUNDARY_BYTES = 65536
MAX_PERMISSION_APPLICATIONS = 24
MAX_SOURCE_BYTES = 8 * 1024 * 1024
MAX_UNIQUE_SOURCE_BYTES = 32 * 1024 * 1024
_ID = re.compile(r'[A-Za-z0-9_-]{1,80}\Z')
_SHA = re.compile(r'[0-9a-f]{64}\Z')
_BOUNDARY_KEYS = {'version', 'protocol', 'task_id', 'browser_fixture_root',
                  'browser_file_sha256', 'browser_urls', 'url_capture_routes',
                  'runtime_platform', 'own_auxiliary_scope', 'approve_own_auxiliary_scope'}
_DESCRIPTOR_KEYS = {'url', 'sha256', 'bytes', 'status', 'content_type'}
_BROWSER_FILES = {'driver.mjs', 'node-entry.py', 'chromium-entry.py',
                  'route.json', 'captured.html', 'driver-provenance.json',
                  'download_streams.mjs', 'tabs.mjs', 'native_actions.mjs', 'upload_transport.mjs', 'chromium.sh', 'launch.sh', 'runtime.json'}


def _sha(data):
    return hashlib.sha256(data).hexdigest()


def _encoded(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True,
                      separators=(',', ':'), allow_nan=False).encode('utf-8') + b'\n'


def _real_directories(path):
    for directory in (path, *path.parents):
        if not stat.S_ISDIR(directory.lstat().st_mode):
            raise ValueError('paired_preparation_directory_symlink_or_missing')


def _read(path, bound):
    path = Path(path).absolute()
    _real_directories(path.parent)
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(descriptor, 'rb') as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > bound:
            raise ValueError('paired_preparation_input_bound_or_type')
        raw = stream.read(bound + 1)
    if len(raw) > bound:
        raise ValueError('paired_preparation_input_bound_or_type')
    return raw


def _object_pairs(pairs):
    value = {}
    for key, item in pairs:
        if key in value:
            raise ValueError('paired_preparation_duplicate_json_key')
        value[key] = item
    return value


def _json(raw):
    def invalid_constant(_):
        raise ValueError('paired_preparation_nonfinite_json')
    value = json.loads(raw, object_pairs_hook=_object_pairs,
                       parse_constant=invalid_constant)
    if not isinstance(value, dict):
        raise ValueError('paired_preparation_json_object')
    return value


def _permission_bounds(task):
    controls, schedule = task.get('permission_controls', []), task.get('fault_schedule', [])
    if not isinstance(controls, list) or not isinstance(schedule, list):
        raise ValueError('paired_preparation_permission_shape')
    for row in controls + [r for r in schedule if isinstance(r, dict)
                          and r.get('boundary') == 'control' and r.get('kind') != 'stop']:
        count = row.get('max_applications', 1) if isinstance(row, dict) else None
        if type(count) is not int or not 1 <= count <= MAX_PERMISSION_APPLICATIONS:
            raise ValueError('paired_preparation_permission_applications_24')


def _sources(task):
    if (type(task.get('version')) is not int or task['version'] != 1
            or not isinstance(task.get('id'), str) or not _ID.fullmatch(task['id'])
            or not isinstance(task.get('question'), str) or not task['question']
            or len(task['question'].encode()) > 128 * 1024):
        raise ValueError('paired_preparation_task_identity')
    for key in ('seed_files', 'source_routes', 'fault_schedule', 'permission_controls'):
        rows = task.get(key, [])
        if not isinstance(rows, list) or len(rows) > 128 or any(not isinstance(r, dict) for r in rows):
            raise ValueError('paired_preparation_task_list')
    for key in ('qualification', 'oracles', 'budgets'):
        if not isinstance(task.get(key, {}), dict):
            raise ValueError('paired_preparation_task_object')
    qualification = task.get('qualification', {})
    if qualification.get('source_status') != 'qualified' or qualification.get('oracle_status') != 'qualified':
        raise ValueError('paired_preparation_unqualified_source_or_oracle')
    validate_source_boundary(task)
    validate_contract(qualification)
    task_namespace(task)
    validate_readback_contract(task)
    _permission_bounds(task)
    validate_controls(task.get('permission_controls', []),
                      [r['url'] for r in task.get('source_routes', [])],
                      [r['path'] for r in task.get('oracles', {}).get('artifacts', [])], task=task)
    from permission_recovery import validate as validate_recovery
    from dispatcher_faults import from_schedule as validate_dispatcher
    from network_pause_restore import from_schedule as validate_network
    from source_faults import search_fault_from_schedule, validate_source_faults
    from permission_faults import validate_permission_faults
    schedule = task.get('fault_schedule', [])
    if any(row.get('boundary') not in {'source', 'control', 'network', 'dispatcher', 'search'} for row in schedule):
        raise ValueError('paired_preparation_unsupported_fault_boundary')
    validate_recovery(task)
    validate_dispatcher(schedule, qualification.get('dispatcher_fault_protocol'),
        admitted_urls=qualification.get('dispatcher_fault_urls'),
        known_urls=[row['url'] for row in task.get('source_routes', [])])
    validate_network(schedule, qualification.get('network_fault_protocol'))
    search_fault_from_schedule(schedule, qualification.get('search_fault_protocol'),
                               qualification.get('search_fault_scope'))
    validate_source_faults([row for row in schedule if row['boundary'] == 'source'],
                          len(task.get('source_routes', [])))
    validate_permission_faults([row for row in schedule if row['boundary'] == 'control'])
    from score_hermes_task import validate_tolerance
    for check in task.get('oracles', {}).get('independent_checks', []):
        if (not isinstance(check, dict) or not {'artifact', 'json_pointer', 'equals'} <= set(check)
                or set(check) - {'artifact', 'json_pointer', 'equals', 'absolute_tolerance', 'oracle_basis'}
                or not isinstance(check['artifact'], str) or not isinstance(check['json_pointer'], str)
                or ('oracle_basis' in check and (not isinstance(check['oracle_basis'], str) or not check['oracle_basis'].strip()))):
            raise ValueError('paired_preparation_independent_oracle')
        validate_tolerance(check)
    resolved, seed_rows = {}, {}
    unique_seed_sizes = {}
    for seed in task.get('seed_files', []):
        path = seed.get('path')
        if (not isinstance(path, str) or not path.startswith('/chat/') or '\\' in path
                or any(part in {'', '.', '..'} for part in path[1:].split('/')) or path in resolved):
            raise ValueError('paired_preparation_seed_path')
        data = seed_bytes(seed, resolved)
        if len(data) > MAX_SOURCE_BYTES or ('sha256' in seed and seed['sha256'] != _sha(data)):
            raise ValueError('paired_preparation_seed_hash_or_bound')
        unique_seed_sizes.setdefault(_sha(data), len(data))
        if sum(unique_seed_sizes.values()) > MAX_UNIQUE_SOURCE_BYTES:
            raise ValueError('paired_preparation_unique_seed_aggregate_bound')
        resolved[path], seed_rows[path] = data, seed
    validate_processing_sources(task, resolved)
    from original_vision_proof import validate_task, supports_vision
    supports_vision(task.get('model_profile', {'supports_vision': False}))
    validate_task(task, resolved)
    receipts = task.get('source_receipts', [])
    if not isinstance(receipts, list) or any(not isinstance(r, dict) for r in receipts):
        raise ValueError('paired_preparation_source_receipts')
    sources = {}
    for route in task.get('source_routes', []):
        url = route.get('url')
        parsed = urlsplit(url) if isinstance(url, str) else None
        if (parsed is None or parsed.scheme not in {'http', 'https'} or not parsed.hostname
                or parsed.username is not None or parsed.password is not None or url in sources):
            raise ValueError('paired_preparation_source_url')
        if ('body' in route) == ('seed_path' in route) or any(k in route for k in ('body_base64', 'content_base64')):
            raise ValueError('paired_preparation_source_representation')
        if 'seed_path' in route:
            data = resolved.get(route['seed_path'])
            if data is None:
                raise ValueError('paired_preparation_source_seed')
        elif isinstance(route['body'], str):
            data = route['body'].encode('utf-8')
        else:
            raise ValueError('paired_preparation_source_body')
        headers = route.get('headers')
        if not isinstance(headers, dict) or any(not isinstance(k, str) or not isinstance(v, str)
                for k, v in headers.items()):
            raise ValueError('paired_preparation_exact_content_type')
        content_types = [value for key, value in headers.items() if key.lower() == 'content-type']
        if len(content_types) != 1 or not content_types[0]:
            raise ValueError('paired_preparation_exact_content_type')
        content_type = content_types[0]  # HTTP field names are case-insensitive; value is exact.
        if 'seed_path' in route:
            mime = seed_rows[route['seed_path']].get('mime_type', 'text/plain')
            if not isinstance(mime, str) or mime.split(';')[0].strip().lower() != content_type.split(';')[0].strip().lower():
                raise ValueError('paired_preparation_source_mime_join')
        status = route.get('status', 200)  # Established native route default.
        if (type(status) is not int or status != 200
                or type(route.get('status_code', 200)) is not int or route.get('status_code', 200) != 200
                or ('status_code' in route and route['status_code'] != status)
                or len(data) > MAX_SOURCE_BYTES):
            raise ValueError('paired_preparation_source_status_or_bound')
        digest = _sha(data)
        if 'sha256' in route and route['sha256'] != digest:
            raise ValueError('paired_preparation_source_hash')
        if 'seed_path' in route and route.get('sha256') != digest:
            raise ValueError('paired_preparation_source_hash')
        matches = [r for r in receipts if r.get('url') == url]
        if len(matches) != 1 or matches[0].get('sha256') != digest:
            raise ValueError('paired_preparation_source_receipt_join')
        for receipt in task.get('source_capture_receipts', []):
            if receipt.get('url', receipt.get('source_url')) == url and receipt.get('sha256') != digest:
                raise ValueError('paired_preparation_source_receipt_join')
        sources[url] = dict(url=url, sha256=digest, bytes=len(data), status=status,
                            content_type=content_type)
    return sources


def _auxiliary_scope(scope):
    # Same descriptive fields as native AiTransferConsentScope; no new grants.
    keys = {'destination', 'purpose', 'data', 'revision', 'configuration', 'routing', 'recipients'}
    required = {'destination', 'purpose', 'data', 'revision', 'configuration'}
    categories = {'text', 'history', 'instructions', 'image', 'document', 'audio', 'memory', 'toolResult'}
    if (not isinstance(scope, dict) or not required <= set(scope) or set(scope) - keys
            or scope.get('purpose') != 'ocr' or type(scope.get('revision')) is not int or scope['revision'] < 1
            or not isinstance(scope.get('destination'), str) or not 1 <= len(scope['destination']) <= 512
            or not isinstance(scope.get('configuration'), str) or not 1 <= len(scope['configuration']) <= 128
            or not isinstance(scope.get('routing', ''), str) or len(scope.get('routing', '')) > 128
            or not isinstance(scope.get('data'), list) or any(not isinstance(d, str) for d in scope['data'])
            or len(set(scope['data'])) != len(scope['data']) or not set(scope['data']) <= categories
            or not {'text', 'instructions', 'image'} <= set(scope['data'])):
        raise ValueError('paired_preparation_auxiliary_scope')
    recipients = scope.get('recipients', [])
    if not isinstance(recipients, list) or len(recipients) > 512:
        raise ValueError('paired_preparation_auxiliary_recipients')
    seen = set()
    for recipient in recipients:
        if (not isinstance(recipient, dict) or set(recipient) != {'id', 'name'}
                or not isinstance(recipient['id'], str) or not 1 <= len(recipient['id']) <= 512
                or not isinstance(recipient['name'], str) or not 1 <= len(recipient['name']) <= 200
                or re.search(r'[\x00-\x1f\x7f]', recipient['id'] + recipient['name'])
                or recipient['id'] in seen):
            raise ValueError('paired_preparation_auxiliary_recipients')
        seen.add(recipient['id'])


def _boundary(template, sources, task_id):
    if (set(template) != _BOUNDARY_KEYS or type(template.get('version')) is not int
            or template['version'] != 1 or template['protocol'] != 'owned_native_task_boundaries_v1'
            or not isinstance(template['task_id'], str) or not _ID.fullmatch(template['task_id'])
            or template['runtime_platform'] not in {'android', 'iOS', 'fuchsia', 'linux', 'macOS', 'windows'}
            or type(template['approve_own_auxiliary_scope']) is not bool
            or not isinstance(template['own_auxiliary_scope'], dict)):
        raise ValueError('paired_preparation_boundary_shape')
    _auxiliary_scope(template['own_auxiliary_scope'])
    captures, browser_urls = template['url_capture_routes'], template['browser_urls']
    if (not isinstance(captures, list) or len(captures) > 128
            or not isinstance(browser_urls, list) or any(not isinstance(u, str) for u in browser_urls)
            or len(set(browser_urls)) != len(browser_urls)):
        raise ValueError('paired_preparation_capture_shape')
    selected = []
    for row in captures:
        if (not isinstance(row, dict) or set(row) != _DESCRIPTOR_KEYS
                or row.get('url') not in sources or row['url'] in selected
                or not isinstance(row['sha256'], str) or not _SHA.fullmatch(row['sha256'])
                or type(row['bytes']) is not int or row['bytes'] < 0
                or type(row['status']) is not int or not 100 <= row['status'] <= 599
                or not isinstance(row['content_type'], str)):
            raise ValueError('paired_preparation_capture_descriptor')
        selected.append(row['url'])
    fixture = template['browser_fixture_root']
    pins = template['browser_file_sha256']
    if not isinstance(fixture, str) or not Path(fixture).is_absolute() or not isinstance(pins, dict) or set(pins) != _BROWSER_FILES:
        raise ValueError('paired_preparation_browser_shape')
    captured = {}
    for name in sorted(_BROWSER_FILES):
        data = _read(Path(fixture) / name, MAX_SOURCE_BYTES)
        if pins[name] != _sha(data):
            raise ValueError('paired_preparation_browser_pin')
        if name in {'route.json', 'captured.html'}:
            captured[name] = data
    browser_route = _json(captured['route.json'])
    if type(browser_route.get('bytes')) is not int or browser_route['bytes'] != len(captured['captured.html']) or browser_route.get('sha256') != _sha(captured['captured.html']):
        raise ValueError('paired_preparation_browser_capture')
    for url in browser_urls:
        row = sources.get(url)
        if (row is None or url != browser_route.get('url') or row['sha256'] != browser_route.get('sha256')
                or row['status'] != browser_route.get('status')
                or row['content_type'] != browser_route.get('headers', {}).get('content-type')):
            raise ValueError('paired_preparation_browser_source_join')
    boundary = copy.deepcopy(template)
    boundary['task_id'] = task_id
    boundary['url_capture_routes'] = [sources[url] for url in selected]
    encoded = _encoded(boundary)
    if len(encoded) > MAX_BOUNDARY_BYTES:
        raise ValueError('paired_preparation_boundary_bound')
    return boundary, encoded


def _write(path, data):
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, 'wb') as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())


def prepare(manifest, approved_boundary_template, *, task_id, destination):
    """Validate first, exclusively stage task.json/native-boundary.json second.

    A supplied template is the caller's explicit authority. Template URL selection
    and browser/auxiliary intent are preserved, never inferred from task content.
    Existing inputs and original-only permission validator limits stay untouched.
    """
    manifest, template_path = Path(manifest).absolute(), Path(approved_boundary_template).absolute()
    destination = Path(destination).absolute()
    _real_directories(destination.parent)
    if destination.exists() or destination.is_symlink():
        raise ValueError('paired_preparation_destination_exists')
    raw = _read(manifest, MAX_MANIFEST_BYTES)
    template_raw = _read(template_path, MAX_BOUNDARY_BYTES)
    compact, template = _json(raw), _json(template_raw)
    if not isinstance(task_id, str) or not _ID.fullmatch(task_id) or task_id == compact.get('id'):
        raise ValueError('paired_preparation_new_task_identity')
    resolved = resolve_fixture_blobs(compact, manifest)
    sources = _sources(resolved)
    boundary, boundary_raw = _boundary(template, sources, task_id)
    cloned = copy.deepcopy(compact)
    cloned['id'] = task_id
    qualification = cloned.setdefault('qualification', {})
    qualification['native_surface_boundary_sha256'] = _sha(boundary_raw)
    qualification['paired_preparation_lineage'] = dict(parent_task_id=compact['id'],
        parent_manifest_sha256=_sha(raw), approved_boundary_template_sha256=_sha(template_raw))
    task_raw = _encoded(cloned)
    if len(task_raw) > MAX_MANIFEST_BYTES:
        raise ValueError('paired_preparation_manifest_bound')
    receipt = dict(protocol='paired_fixture_preparation_v1', task_id=task_id,
        parent_task_id=compact['id'], parent_manifest_sha256=_sha(raw),
        approved_boundary_template_sha256=_sha(template_raw),
        native_surface_boundary_sha256=_sha(boundary_raw), task_manifest_sha256=_sha(task_raw),
        selected_capture_urls=[r['url'] for r in boundary['url_capture_routes']],
        paired_permission_application_limit=MAX_PERMISSION_APPLICATIONS,
        native_dispatches=0, model_calls=0)
    # Re-read trusted inputs before allocation to refuse concurrent changes.
    if _read(manifest, MAX_MANIFEST_BYTES) != raw or _read(template_path, MAX_BOUNDARY_BYTES) != template_raw:
        raise ValueError('paired_preparation_input_changed')
    _real_directories(destination.parent)
    destination.mkdir(mode=0o700, exist_ok=False)
    try:
        staged = copy_referenced_fixture_blobs(compact, manifest, destination / 'task.json')
        if _sources(resolve_fixture_blobs(compact, destination / 'task.json')) != sources:
            raise ValueError('paired_preparation_staged_source_changed')
        receipt['staged_blob_bytes'] = staged
        _write(destination / 'native-boundary.json', boundary_raw)
        _write(destination / 'task.json', task_raw)
        receipt['status'] = 'prepared_not_dispatched'
        _write(destination / 'preparation.json', _encoded(receipt))
    except (OSError, ValueError, TypeError, KeyError) as error:
        receipt.update(status='failed_private_preparation_preserved', failure_type=type(error).__name__)
        _write(destination / 'preparation-failure.json', _encoded(receipt))
        raise
    return receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('manifest')
    parser.add_argument('approved_boundary_template')
    parser.add_argument('--task-id', required=True)
    parser.add_argument('destination')
    args = parser.parse_args()
    receipt = prepare(args.manifest, args.approved_boundary_template,
                      task_id=args.task_id, destination=args.destination)
    print(json.dumps(receipt, sort_keys=True))


if __name__ == '__main__':
    main()
