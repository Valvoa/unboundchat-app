# SPDX-License-Identifier: MIT
"""Closed full-document derivation graph; evaluator preprocessing only.

Root authorities and PDF operator identity come from the external reviewed
profile. Task rows do not authorize executables, acquisition or native parsing.
"""
import base64
import hashlib
import json
import re
from urllib.parse import urlsplit

from document_source_reproduction import reproduce, validate_unique_bytes

PROFILE = 'fixed_document_reproduction_v2'
PARENT_KEYS = {'path', 'source_url', 'sha256', 'bytes', 'mime_type', 'capture_provenance_sha256'}
NODE_KEYS = {'path', 'origin_url', 'sha256', 'bytes', 'mime_type', 'parent_sha256', 'recipe', 'full_source'}
MAX_ROWS = 128


def _fail(reason):
    raise ValueError('source_inspection_document_' + reason)


def _sha(data):
    return hashlib.sha256(data).hexdigest()


def _hash(value):
    return isinstance(value, str) and re.fullmatch('[0-9a-f]{64}', value) is not None


def _url(value):
    if not isinstance(value, str) or any(ord(c) <= 32 for c in value):
        _fail('url')
    parsed = urlsplit(value)
    if parsed.scheme != 'https' or not parsed.hostname or parsed.username is not None or parsed.password is not None or parsed.fragment:
        _fail('url')
    return value


def _rows(value, keys):
    if not isinstance(value, list) or not 1 <= len(value) <= MAX_ROWS:
        _fail('rows')
    result = {}
    for row in value:
        if (not isinstance(row, dict) or set(row) != keys or not isinstance(row.get('path'), str)
                or row['path'] in result or not row['path'].startswith('/chat/')
                or '\\' in row['path'] or any(ord(c) < 32 for c in row['path'])
                or any(part in ('', '.', '..') for part in row['path'][1:].split('/'))
                or not _hash(row.get('sha256')) or type(row.get('bytes')) is not int
                or not 0 < row['bytes'] <= 8 * 1024 * 1024
                or not isinstance(row.get('mime_type'), str) or not row['mime_type']):
            _fail('row_identity')
        result[row['path']] = row
    return result


def _bytes(seed, resolved):
    if resolved is not None:
        data = resolved.get(seed['path'])
    else:
        encoded = seed.get('content_base64')
        if not isinstance(encoded, str) or len(encoded) > (8 * 1024 * 1024 + 2) // 3 * 4:
            _fail('seed_unresolved')
        try:
            data = base64.b64decode(encoded, validate=True)
        except ValueError as error:
            raise ValueError('source_inspection_document_seed_encoding') from error
    if not isinstance(data, bytes) or len(data) > 8 * 1024 * 1024 or _sha(data) != seed.get('sha256'):
        _fail('seed_identity')
    return data


def _graph(task, *, approved_parents, pdf_tool=None, resolved_seed_bytes=None, transform_check=None):
    """Recompute every full node from actual sealed roots before issuing a receipt."""
    if not isinstance(task, dict) or not isinstance(task.get('qualification'), dict) or not isinstance(task.get('oracles'), dict):
        _fail('task_shape')
    if (task.get('qualification', {}).get('source_reproduction_contract') != PROFILE
            or task.get('qualification', {}).get('source_inspection_contract') != 'source_inspection_evidence_v1'
            or task.get('qualification', {}).get('local_source_contract') != 'stable_native_source_union_v1'):
        _fail('contract')
    parents = _rows(task.get('source_document_parents'), PARENT_KEYS)
    authority = _rows(approved_parents, PARENT_KEYS)
    if parents != authority:
        _fail('unapproved_parent_binding')
    nodes = _rows(task.get('local_source_companion_provenance'), NODE_KEYS)
    raw_seeds = task.get('seed_files')
    if not isinstance(raw_seeds, list) or any(not isinstance(s, dict) for s in raw_seeds):
        _fail('seeds')
    seeds = {s.get('path'): s for s in raw_seeds}
    if len(seeds) != len(raw_seeds) or any(not isinstance(p, str) for p in seeds):
        _fail('seed_duplicate')
    source_receipts = task.get('source_receipts')
    if not isinstance(source_receipts, list) or any(not isinstance(r, dict) for r in source_receipts):
        _fail('capture_receipts')
    captures = {r.get('url'): r for r in source_receipts}
    if len(captures) != len(source_receipts):
        _fail('capture_duplicate')
    if any(path not in seeds for path in {*parents, *nodes}):
        _fail('missing_seed')
    declared_bytes = {path: _bytes(seeds[path], resolved_seed_bytes) for path in {*parents, *nodes}}
    validate_unique_bytes(declared_bytes.values())
    origins, streams, raw_roots = {}, {}, {}
    all_bytes = []
    urls = set()
    for path, row in parents.items():
        url = _url(row['source_url'])
        capture = captures.get(url)
        if (url in urls or not _hash(row['capture_provenance_sha256']) or path not in seeds
                or capture is None or capture.get('raw_sha256', capture.get('sha256')) != row['sha256']
                or capture.get('raw_bytes', capture.get('bytes')) != row['bytes']
                or capture.get('mime_type') != row['mime_type']
                or _sha(json.dumps(capture, sort_keys=True, separators=(',', ':')).encode('utf-8'))
                    != row['capture_provenance_sha256']):
            _fail('capture_join')
        matching_routes = [r for r in task.get('source_routes', []) if isinstance(r, dict) and r.get('url') == url]
        if matching_routes:
            if len(matching_routes) != 1:
                _fail('route_duplicate')
            route = matching_routes[0]
            headers = route.get('headers')
            status = route.get('status_code', 200)
            if not isinstance(headers, dict) or type(status) is not int or not 200 <= status <= 299:
                _fail('route_representation')
            mime = [v for k,v in headers.items() if isinstance(k,str) and k.lower() == 'content-type']
            if (len(mime) != 1 or not isinstance(mime[0],str) or mime[0].split(';',1)[0].strip().lower() != row['mime_type']
                    or not isinstance(route.get('body'),str) or route['body'].encode('utf-8') != declared_bytes[path]):
                _fail('route_bytes_or_mime')
        urls.add(url)
        data = declared_bytes[path]
        if len(data) != row['bytes'] or seeds[path].get('mime_type') != row['mime_type'] or row['sha256'] in streams:
            _fail('parent_identity')
        origins[row['sha256']] = url
        streams[row['sha256']] = data
        raw_roots[row['sha256']] = row
        all_bytes.append(data)
    reproduced = []
    output_paths = set()
    for path, row in nodes.items():
        parent = row['parent_sha256']
        url = _url(row['origin_url'])
        if (row['full_source'] is not True or not _hash(parent) or parent not in streams
                or origins[parent] != url or path in parents or path not in seeds
                or row['sha256'] in streams or seeds[path].get('mime_type') != row['mime_type']
                or row['mime_type'] != 'text/plain'):
            _fail('graph_parent_or_output')
        actual = declared_bytes[path]
        if len(actual) != row['bytes']:
            _fail('output_bytes')
        if transform_check is None:
            output, transform = reproduce(row['recipe'], streams[parent],
                expected_parent_sha256=parent, expected_output_sha256=row['sha256'], pdf_tool=pdf_tool)
        else:
            output, transform = transform_check(row, streams[parent], actual)
        if output != actual:
            _fail('incomplete_output')
        root = next(r for digest, r in raw_roots.items() if origins[digest] == url)
        streams[row['sha256']] = output
        origins[row['sha256']] = url
        output_paths.add(path)
        all_bytes.append(output)
        reproduced.append(dict(source_url=url, seed_path=path, parent_raw_sha256=root['sha256'],
            parent_raw_bytes=root['bytes'], derived_sha256=row['sha256'], derived_bytes=len(output),
            transform=row['recipe'], transform_version=1, complete_transform_reproduced=True,
            derivation_parent_sha256=parent, capture_provenance_sha256=root['capture_provenance_sha256'],
            derivation_receipt=transform, network_acquisition_qualified=False))
    unique_bytes = validate_unique_bytes(all_bytes)
    required = task.get('oracles', {}).get('required_source_urls')
    if (not isinstance(required, list) or not 1 <= len(required) <= MAX_ROWS
            or any(not isinstance(u, str) or u not in urls for u in required) or len(set(required)) != len(required)
            or set(origins[digest] for digest in streams if digest not in raw_roots) != urls):
        _fail('required_sources')
    return dict(version=1, contract='source_inspection_evidence_v1', reproduction_contract=PROFILE,
        status='reproduced_pretrial_only', sources=reproduced, raw_bytes=sum(r['bytes'] for r in parents.values()),
        companion_bytes=sum(r['bytes'] for r in nodes.values()), unique_bytes=unique_bytes,
        source_inspection_qualified=False, network_acquisition_qualified=False,
        mandatory_fault_recovery_qualified=False, native_consumption_qualified=False,
        hostile_file_writer_authentication_claimed=False)


def reproduce_document_graph(task, *, approved_parents, pdf_tool=None, resolved_seed_bytes=None):
    return _graph(task, approved_parents=approved_parents, pdf_tool=pdf_tool,
                  resolved_seed_bytes=resolved_seed_bytes)


def validate_owned_graph_receipt(task, receipt, *, approved_parents, pdf_tool, resolved_seed_bytes):
    """Logical full-byte/closed-graph validation AFTER trusted owned reproduction.

    This function executes no PDF program and issues no admission token. It
    compares the completed owner's receipt to actual immutable parent/output
    bytes and exact fixed-recipe provenance, independently of receipt assertions.
    """
    from document_source_reproduction import RECIPES
    if not isinstance(receipt, dict) or not isinstance(receipt.get('sources'), list):
        _fail('owned_receipt_shape')
    sources={r.get('seed_path'):r for r in receipt['sources'] if isinstance(r,dict)}
    if len(sources)!=len(receipt['sources']):
        _fail('owned_receipt_duplicate')
    def check(row, parent, actual):
        if not isinstance(row['recipe'],str) or row['recipe'] not in RECIPES:
            _fail('owned_receipt_recipe')
        expected=dict(recipe=row['recipe'],recipe_version=1,parent_sha256=_sha(parent),
            parent_bytes=len(parent),output_sha256=_sha(actual),output_bytes=len(actual),
            full_source=True,evidence_scope='complete_byte_preprocessing_only')
        if row['recipe']=='pdf_poppler_layout_full_utf8':
            expected.update(pdf_tool_sha256=pdf_tool.executable_sha256,
                pdf_tool_version=pdf_tool.version_response,
                operator_authority_receipt=pdf_tool.operator_authority_receipt)
        if sources.get(row['path'],{}).get('derivation_receipt')!=expected:
            _fail('owned_receipt_derivation')
        return actual,expected
    expected=_graph(task,approved_parents=approved_parents,resolved_seed_bytes=resolved_seed_bytes,
                    transform_check=check)
    ignored={'manifest_sha256','reproducer_sha256','document_runtime','namespace_retirement'}
    if {k:v for k,v in receipt.items() if k not in ignored}!=expected:
        _fail('owned_receipt_graph')
