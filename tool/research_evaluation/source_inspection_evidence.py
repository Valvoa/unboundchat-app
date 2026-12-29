# SPDX-License-Identifier: MIT
"""Bounded evaluator reproduction, not HTTP acquisition or native parser credit.

Only fixed complete-visible-HTML recipes execute. Inputs are already parsed task
values or explicitly resolved sealed seed bytes; no paths, sockets or task code
are opened here. Actual native consumption and mandatory fault proof are separate.
"""
import base64
import binascii
import hashlib
from html.parser import HTMLParser
from urllib.parse import urlsplit

CONTRACT = 'source_inspection_evidence_v1'
MAX_RAW_BYTES = 512 * 1024
MAX_SEED_BYTES = 8 * 1024 * 1024
MAX_TOTAL_BYTES = 32 * 1024 * 1024
MAX_SOURCES = 128
LEGACY_RECIPE = ('Python stdlib HTMLParser(convert_charrefs=True); suppress script/style data; '
    'insert newline before p/div/tr/li/h1/h2/h3/br starts; append all other data; strip each '
    'line and omit blank lines; UTF-8 output. Complete visible-text derivative, not selected '
    'paragraph extraction; scripts, markup, attributes and layout are not represented.')
NODE_RECIPE = ('python-htmlparser-visible-all-text-v1; entity decode; skip script/style only; '
    'normalize CR/CRLF to LF; retain complete remaining data text nodes with one separator LF '
    'each; no selected paragraph filtering')
RECIPES = {'html_visible_normalized_v1': 'html_visible_normalized_v1',
    'html_visible_nodes_lf_v1': 'html_visible_nodes_lf_v1',
    LEGACY_RECIPE: 'html_visible_normalized_v1', NODE_RECIPE: 'html_visible_nodes_lf_v1'}


def _fail(reason):
    raise ValueError('source_inspection_' + reason)


def _digest(data):
    return hashlib.sha256(data).hexdigest()


def _url(value):
    if not isinstance(value, str) or any(ord(char) <= 32 for char in value):
        _fail('url')
    parsed = urlsplit(value)
    if (parsed.scheme != 'https' or not parsed.hostname or parsed.username is not None
            or parsed.password is not None or parsed.fragment):
        _fail('url')
    return value


def _index(rows, key):
    if not isinstance(rows, list) or not 1 <= len(rows) <= MAX_SOURCES:
        _fail('source_count')
    indexed = {}
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get(key), str) or row[key] in indexed:
            _fail('source_identity')
        indexed[row[key]] = row
    return indexed


class _VisibleHTML(HTMLParser):
    def __init__(self, normalized):
        super().__init__(convert_charrefs=True)
        self.normalized, self.suppressed, self.nodes = normalized, 0, []

    def handle_starttag(self, tag, attrs):
        if tag in ('script', 'style'):
            self.suppressed += 1
        elif self.normalized and tag in ('p', 'div', 'tr', 'li', 'h1', 'h2', 'h3', 'br'):
            self.nodes.append('\n')

    def handle_endtag(self, tag):
        if tag in ('script', 'style') and self.suppressed:
            self.suppressed -= 1

    def handle_data(self, data):
        if not self.suppressed:
            self.nodes.append(data.replace('\r\n', '\n').replace('\r', '\n'))


def reproduce_html(raw, recipe):
    """Full fixed transform; caller cannot supply code, filters or selectors."""
    if (not isinstance(raw, bytes) or len(raw) > MAX_RAW_BYTES
            or not isinstance(recipe, str) or recipe not in RECIPES):
        _fail('transform_or_bound')
    canonical = RECIPES[recipe]
    try:
        parser = _VisibleHTML(canonical == 'html_visible_normalized_v1')
        parser.feed(raw.decode('utf-8'))
        parser.close()
    except UnicodeError as error:
        raise ValueError('source_inspection_utf8') from error
    if parser.normalized:
        text = '\n'.join(line.strip() for line in ''.join(parser.nodes).splitlines() if line.strip())
    else:
        text = '\n'.join(parser.nodes) + '\n'
    result = text.encode('utf-8')
    if len(result) > MAX_SEED_BYTES:
        _fail('derived_bound')
    return result, canonical


def _raw_route(route, receipt, url):
    body, headers = route.get('body'), route.get('headers')
    if not isinstance(body, str) or len(body) > MAX_RAW_BYTES or not isinstance(headers, dict):
        _fail('raw_route')
    lowered = {}
    for key, value in headers.items():
        if not isinstance(key, str) or not isinstance(value, str) or key.lower() in lowered:
            _fail('raw_headers')
        lowered[key.lower()] = value
    mime = lowered.get('content-type', '').split(';', 1)[0].strip().lower()
    status = route.get('status_code', 200)
    if mime != 'text/html' or type(status) is not int or not 200 <= status <= 299:
        _fail('raw_representation')
    try:
        raw = body.encode('utf-8')
    except UnicodeError as error:
        raise ValueError('source_inspection_raw_utf8') from error
    if (len(raw) > MAX_RAW_BYTES or receipt.get('url') != url
            or receipt.get('sha256') != _digest(raw)
            or type(receipt.get('bytes')) is not int or receipt['bytes'] != len(raw)
            or not isinstance(receipt.get('mime_type'), str)
            or receipt['mime_type'].split(';', 1)[0].strip().lower() != mime):
        _fail('raw_receipt_join')
    return raw


def _seed_bytes(seed, resolved):
    path = seed['path']
    if (not path.startswith('/chat/') or '\\' in path or any(ord(c) < 32 for c in path)
            or any(part in ('', '.', '..') for part in path[1:].split('/'))
            or not isinstance(seed.get('mime_type'), str)
            or seed['mime_type'].split(';', 1)[0].strip().lower() != 'text/plain'):
        _fail('seed_representation')
    if resolved is not None:
        data = resolved.get(path)
    else:
        encoded = seed.get('content_base64')
        if not isinstance(encoded, str) or len(encoded) > (MAX_SEED_BYTES + 2) // 3 * 4:
            _fail('unresolved_seed_or_bound')
        try:
            data = base64.b64decode(encoded, validate=True)
        except (ValueError, binascii.Error) as error:
            raise ValueError('source_inspection_seed_encoding') from error
    if not isinstance(data, bytes) or len(data) > MAX_SEED_BYTES or _digest(data) != seed.get('sha256'):
        _fail('seed_hash_or_bound')
    return data


def reproduce_source_companions(task, *, resolved_seed_bytes=None, document_profile=None, pdf_tool=None):
    """Admission receipt only: never awards reads, HTTP or fault recovery."""
    if not isinstance(task, dict) or (resolved_seed_bytes is not None and not isinstance(resolved_seed_bytes, dict)):
        _fail('task_or_resolution_shape')
    qualification = task.get('qualification', {})
    if not isinstance(qualification, dict):
        _fail('contract')
    if qualification.get('source_inspection_contract') != CONTRACT:
        _fail('contract')
    mode = qualification.get('source_reproduction_contract')
    if 'source_reproduction_contract' in qualification:
        if mode != 'fixed_document_reproduction_v2' or document_profile is None:
            _fail('document_operator_profile_required')
        from source_inspection_documents import reproduce_document_graph
        return reproduce_document_graph(task, approved_parents=document_profile['raw_parent_bindings'],
            pdf_tool=pdf_tool, resolved_seed_bytes=resolved_seed_bytes)
    routes = _index(task.get('source_routes'), 'url')
    receipts = _index(task.get('source_receipts'), 'url')
    seeds = _index(task.get('seed_files'), 'path')
    companions = _index(task.get('local_source_companion_provenance'), 'path')
    reproduced, total_raw, total_derived, used_urls = [], 0, 0, set()
    for path, row in companions.items():
        if (set(row) != {'path', 'sha256', 'origin_url', 'parent_raw_sha256', 'algorithm', 'full_source'}
                or row['full_source'] is not True):
            _fail('complete_companion_shape')
        url = _url(row['origin_url'])
        if url in used_urls or url not in routes or url not in receipts or path not in seeds:
            _fail('parent_url_join')
        used_urls.add(url)
        raw = _raw_route(routes[url], receipts[url], url)
        if row['parent_raw_sha256'] != _digest(raw):
            _fail('parent_sha256')
        data = _seed_bytes(seeds[path], resolved_seed_bytes)
        if row['sha256'] != _digest(data):
            _fail('companion_sha256')
        derived, canonical = reproduce_html(raw, row['algorithm'])
        if derived != data:
            _fail('incomplete_or_changed_companion')
        total_raw += len(raw)
        total_derived += len(data)
        if total_raw > MAX_TOTAL_BYTES or total_derived > MAX_TOTAL_BYTES:
            _fail('aggregate_bound')
        reproduced.append(dict(source_url=url, seed_path=path, parent_raw_sha256=_digest(raw),
            parent_raw_bytes=len(raw), derived_sha256=_digest(data), derived_bytes=len(data),
            transform=canonical, transform_version=1, complete_transform_reproduced=True,
            omitted_representation_features=['markup', 'attributes', 'script', 'style', 'layout', 'graphics']))
    oracles = task.get('oracles', {})
    if not isinstance(oracles, dict):
        _fail('required_source_join')
    required = oracles.get('required_source_urls', [])
    if (not isinstance(required, list) or not 1 <= len(required) <= MAX_SOURCES
            or any(not isinstance(url, str) or url not in used_urls for url in required)
            or len(set(required)) != len(required)):
        _fail('required_source_join')
    return dict(version=1, contract=CONTRACT, status='reproduced_pretrial_only', sources=reproduced,
        raw_bytes=total_raw, companion_bytes=total_derived, source_inspection_qualified=False,
        network_acquisition_qualified=False, mandatory_fault_recovery_qualified=False,
        native_consumption_qualified=False, hostile_file_writer_authentication_claimed=False)



def enabled(task):
    qualification = task.get('qualification', {})
    if not isinstance(qualification, dict):
        _fail('contract')
    if 'source_reproduction_contract' in qualification:
        if (qualification['source_reproduction_contract'] != 'fixed_document_reproduction_v2'
                or qualification.get('source_inspection_contract') != CONTRACT):
            _fail('document_contract')
    if 'source_inspection_contract' not in qualification:
        return False
    if qualification['source_inspection_contract'] != CONTRACT:
        _fail('contract')
    if qualification.get('local_source_contract') != 'stable_native_source_union_v1':
        _fail('native_union_contract')
    return True


def validate_inspection_ranges(task, reproduction, *, resolved_seed_bytes=None):
    """Each required URL needs declared genuine ranges on its full companion."""
    rows = task.get('oracles', {}).get('required_local_sources')
    if not isinstance(rows, list) or not 1 <= len(rows) <= MAX_SOURCES:
        _fail('required_native_ranges')
    source_by_path = {row['seed_path']: row for row in reproduction['sources']}
    joins = {}
    seeds = _index(task.get('seed_files'), 'path')
    for index, row in enumerate(rows):
        if not isinstance(row, dict):
            _fail('required_native_ranges')
        source = source_by_path.get(row.get('path'))
        if source is None:
            continue
        if (('source_url' in row and row['source_url'] != source['source_url'])
                or row.get('sha256') != source['derived_sha256']
                or type(row.get('offset')) is not int or row['offset'] < 1
                or type(row.get('limit')) is not int or not 1 <= row['limit'] <= 2000
                or row.get('required_tool') not in {'read_file', 'execute_code'}
                or (row.get('encoding') != 'text' and not (row['required_tool'] == 'read_file' and 'encoding' not in row))):
            _fail('required_native_range_join')
        data = _seed_bytes(seeds[row['path']], resolved_seed_bytes)
        text = data.decode('utf-8')
        if any(char in text for char in ('\r','\v','\f','\x1c','\x1d','\x1e','\x85','\u2028','\u2029')):
            _fail('native_line_separator')
        lines = text.splitlines()
        if row['offset'] - 1 + row['limit'] > len(lines):
            _fail('native_range_out_of_bounds')
        joins.setdefault(source['source_url'], []).append(index)
    for url in task.get('oracles', {}).get('required_source_urls', []):
        if url not in joins:
            _fail('required_native_range_missing')
    return joins


def qualify_inspection(task, reproduction, local_qualification, *, faults_qualified):
    """Called with independently regenerated bytes and trusted native qualifier."""
    joins = validate_inspection_ranges(task, reproduction)
    requirements = task['oracles']['required_local_sources']
    checks = local_qualification.get('checks', []) if isinstance(local_qualification, dict) else []
    native_valid = (isinstance(checks, list) and len(checks) == len(requirements)
        and local_qualification.get('contract') == 'stable_native_source_union_v1')
    sources = []
    for url in task['oracles'].get('required_source_urls', []):
        ranges = []
        for index in joins[url]:
            requirement = requirements[index]
            check = checks[index] if native_valid else {}
            passed = (check.get('passed') is True and check.get('path') == requirement['path']
                and check.get('covered_intervals') == [[requirement['offset'], requirement['offset'] + requirement['limit']]]
                and check.get('uncovered_intervals') == [] and bool(check.get('observations')))
            ranges.append(dict(path=requirement['path'], offset=requirement['offset'], limit=requirement['limit'],
                passed=passed, covered_intervals=check.get('covered_intervals', []),
                uncovered_intervals=check.get('uncovered_intervals', [])))
        sources.append(dict(source_url=url, passed=bool(ranges) and all(row['passed'] for row in ranges),
            observed_required_ranges=ranges, network_acquisition_qualified=False))
    passed = bool(sources) and all(row['passed'] for row in sources) and faults_qualified is True
    return dict(oracle='required_source_inspection', contract=CONTRACT, passed=passed,
        sources=sources, mandatory_declared_faults_qualified=faults_qualified is True,
        source_inspection_qualified=passed, network_acquisition_qualified=False,
        main_model_whole_source_delivery_qualified=False)



PROFILE = 'fixed_html_reproduction_v1'
# Profiles still pin the actual interpreter digest before and after execution.
PINNED_PYTHON = '/usr/bin/python3'


def _bounded_file(path, maximum, *, follow=False):
    import os
    import stat
    flags = os.O_RDONLY | (0 if follow else os.O_NOFOLLOW)
    descriptor = os.open(path, flags)
    with os.fdopen(descriptor, 'rb') as stream:
        before = os.fstat(stream.fileno())
        if not stat.S_ISREG(before.st_mode) or before.st_size > maximum:
            _fail('file_bound')
        data = stream.read(maximum + 1)
        after = os.fstat(stream.fileno())
    identity = lambda row: (row.st_dev, row.st_ino, row.st_size, row.st_mtime_ns, row.st_ctime_ns)
    if len(data) > maximum or identity(before) != identity(after) or identity(after) != identity(os.stat(path, follow_symlinks=follow)):
        _fail('file_changed')
    return data


def reproduce_external_profile(task_path, task, resolved_seed_bytes, environment):
    """Same fixed stdlib helper used by Dart; external reviewed profile, no task code."""
    import json
    from pathlib import Path
    import subprocess
    import tempfile
    profile_path = environment.get('UNBOUND_SOURCE_INSPECTION_PROFILE_FILE')
    expected = environment.get('UNBOUND_SOURCE_INSPECTION_PROFILE_SHA256')
    boundary = environment.get('UNBOUND_NATIVE_TASK_BOUNDARY')
    if not profile_path or not expected or not boundary:
        _fail('profile_missing')
    if 'source_reproduction_contract' in task.get('qualification', {}):
        return _reproduce_document_external_profile(task_path,task,resolved_seed_bytes,profile_path,expected,boundary)
    profile_raw = _bounded_file(profile_path, 16384)
    if _digest(profile_raw) != expected:
        _fail('profile_digest')
    profile = json.loads(profile_raw)
    keys = {'version','profile','python','python_sha256','helper_sha256','resolver_sha256','task_sha256','boundary_sha256'}
    if (not isinstance(profile, dict) or set(profile) != keys or type(profile['version']) is not int or profile['version'] != 1
            or profile['profile'] != PROFILE or profile['python'] != PINNED_PYTHON):
        _fail('profile_shape')
    import re
    if any(not isinstance(profile[key], str) or not re.fullmatch('[0-9a-f]{64}',profile[key]) for key in keys if key.endswith('_sha256')):
        _fail('profile_pins')
    helper = Path(__file__).resolve()
    resolver = helper.with_name('fixture_blobs.py')
    def pins():
        return dict(task_sha256=_digest(_bounded_file(task_path,4*1024*1024)),
            boundary_sha256=_digest(_bounded_file(boundary,4*1024*1024)),
            python_sha256=_digest(_bounded_file(PINNED_PYTHON,64*1024*1024,follow=True)),
            helper_sha256=_digest(_bounded_file(helper,1024*1024)),
            resolver_sha256=_digest(_bounded_file(resolver,1024*1024)))
    actual = pins()
    if any(profile[key] != value for key,value in actual.items()):
        _fail('profile_binding')
    with tempfile.TemporaryDirectory(prefix='source-inspection-') as directory:
        output = Path(directory)/'reproduction.json'
        try:
            completed = subprocess.run([PINNED_PYTHON,'-I',str(helper),'--manifest',str(Path(task_path).resolve()),'--output',str(output)],
                stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=30,check=False,env={})
        except subprocess.TimeoutExpired as error:
            raise ValueError('source_inspection_helper_timeout') from error
        if completed.returncode != 0:
            _fail('helper_failed')
        receipt = json.loads(_bounded_file(output,1024*1024))
    if pins() != actual or _digest(_bounded_file(profile_path,16384)) != expected:
        _fail('profile_changed')
    independently = reproduce_source_companions(task,resolved_seed_bytes=resolved_seed_bytes)
    validate_inspection_ranges(task,independently,resolved_seed_bytes=resolved_seed_bytes)
    if (receipt.get('manifest_sha256') != actual['task_sha256'] or receipt.get('reproducer_sha256') != actual['helper_sha256']
            or {key:value for key,value in receipt.items() if key not in {'manifest_sha256','reproducer_sha256'}} != independently):
        _fail('profile_output')
    import sys
    receipt.update(actual,external_profile_sha256=expected,prelaunch_interpreter=PINNED_PYTHON,
        preparation_wrapper_interpreter=sys.executable,
        preparation_wrapper_sha256=_digest(_bounded_file(sys.executable,64*1024*1024,follow=True)))
    return receipt


class SourceInspectionRetirementUncertain(RuntimeError):
    def __init__(self, evidence_path, process, primary):
        self.evidence_path=str(evidence_path)
        self.process=process
        self.primary=primary
        super().__init__('source_inspection_namespace_retirement_uncertain:' + self.evidence_path)


def _document_retired(directory):
    from pathlib import Path
    import json
    path=Path(directory)/'namespace-owner/namespace-retired.json'
    if not path.exists():
        return None
    value=json.loads(_bounded_file(path,16384))
    if (not isinstance(value,dict) or value.get('contract')!='bounded_document_namespace_owner_v1'
            or value.get('namespace_tree_retired') is not True or value.get('direct_child_reaped') is not True
            or value.get('streams_settled') is not True or type(value.get('owned_pid')) is not int
            or value['owned_pid']<=0 or type(value.get('returncode')) is not int
            or type(value.get('timed_out')) is not bool or value.get('retirement_seconds')!=5):
        _fail('document_retirement_receipt')
    return value


def _reproduce_document_external_profile(task_path,task,resolved_seed_bytes,profile_path,expected,boundary):
    import json
    from pathlib import Path
    import shutil
    import subprocess
    import sys
    import tempfile
    from source_inspection_document_profile import read_profile,validate_profile
    from source_inspection_documents import validate_owned_graph_receipt
    profile=read_profile(profile_path,expected)
    helper=Path(__file__).resolve()
    actual,tool=validate_profile(profile,manifest=task_path,boundary=boundary,helper=helper,
                                pinned_python=PINNED_PYTHON,validate_tool=False)
    directory=Path(tempfile.mkdtemp(prefix='document-inspection-'))
    output=directory/'reproduction.json'
    process=None
    cleanup=True
    try:
        process=subprocess.Popen([PINNED_PYTHON,'-I',str(helper.with_name('source_inspection_owner.py')),
            '--manifest',str(Path(task_path).resolve()),'--output',str(output),
            '--operator-profile',str(Path(profile_path).resolve()),'--operator-profile-sha256',expected,
            '--boundary',str(Path(boundary).resolve())],stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,stdin=subprocess.DEVNULL,env={})
        cleanup=False
        try:
            process.wait(timeout=35)
        except subprocess.TimeoutExpired as error:
            # Never SIGKILL a supervisor during its bounded tree-retirement phase.
            # Retain the SAME actual process/evidence for explicit owner rejoin.
            raise SourceInspectionRetirementUncertain(directory,process,error) from error
        try:
            retired=_document_retired(directory)
        except (OSError,ValueError,TypeError) as error:
            raise SourceInspectionRetirementUncertain(directory,process,error) from error
        if retired is None:
            raise SourceInspectionRetirementUncertain(directory,process,'missing_retirement_ack')
        cleanup=True
        if retired['timed_out']:
            _fail('helper_timeout')
        if process.returncode!=0:
            _fail('document_helper_failed')
        receipt=json.loads(_bounded_file(output,1024*1024))
        namespace=receipt.get('namespace_retirement')
        if (not isinstance(namespace,dict) or namespace.get('independent_reproductions')!=2
                or namespace.get('computation_limit_seconds')!=30
                or {k:v for k,v in namespace.items() if k not in {'independent_reproductions','computation_limit_seconds'}}!=retired):
            _fail('document_retirement_output')
        after,_=validate_profile(profile,manifest=task_path,boundary=boundary,helper=helper,
                                 pinned_python=PINNED_PYTHON,validate_tool=False)
        if after!=actual or read_profile(profile_path,expected)!=profile:
            _fail('document_profile_changed')
        runtime=dict(**actual,external_profile_sha256=expected,pdf_tool_executable_sha256=tool.executable_sha256)
        if (receipt.get('manifest_sha256')!=actual['task_sha256']
                or receipt.get('reproducer_sha256')!=actual['helper_sha256']
                or receipt.get('document_runtime')!=runtime):
            _fail('document_profile_output')
        validate_owned_graph_receipt(task,receipt,approved_parents=profile['raw_parent_bindings'],
                                     pdf_tool=tool,resolved_seed_bytes=resolved_seed_bytes)
        validate_inspection_ranges(task,receipt,resolved_seed_bytes=resolved_seed_bytes)
        receipt.update(actual,external_profile_sha256=expected,prelaunch_interpreter=PINNED_PYTHON,
            preparation_wrapper_interpreter=sys.executable,
            preparation_wrapper_sha256=_digest(_bounded_file(sys.executable,64*1024*1024,follow=True)))
        return receipt
    finally:
        if cleanup:
            shutil.rmtree(directory)


def reproduce_for_score(task,mapping,environment):
    """V2 rechecks physical manifest and real seeded representations at scoring."""
    from pathlib import Path
    from fixture_blobs import load_fixture_manifest
    manifest=mapping.get('original_task')
    if (not isinstance(manifest,str) or not Path(manifest).is_absolute()
            or mapping.get('task_id')!=task.get('id')
            or mapping.get('source_inspection_manifest_sha256')!=_digest(_bounded_file(manifest,4*1024*1024))
            or load_fixture_manifest(Path(manifest))!=task):
        _fail('document_score_manifest_mapping')
    root=mapping.get('workspace_root')
    paths=mapping.get('seed_paths')
    if not isinstance(root,str) or not Path(root).is_absolute() or not isinstance(paths,dict):
        _fail('document_score_seed_mapping')
    resolved={}
    for seed in task.get('seed_files',[]):
        virtual=seed['path']
        expected=str(Path(root)/virtual.removeprefix('/chat/'))
        actual=paths.get(virtual)
        if actual!=expected or not Path(actual).resolve().is_relative_to(Path(root).resolve()):
            _fail('document_score_seed_mapping')
        data=_bounded_file(actual,MAX_SEED_BYTES)
        if _digest(data)!=seed.get('sha256'):
            _fail('document_score_seed_changed')
        resolved[virtual]=data
    return reproduce_external_profile(manifest,task,resolved,environment)


def main(argv=None):
    """Fixed prelaunch command, reading only manifest and existing sealed blobs."""
    import argparse
    import json
    import os
    from pathlib import Path
    import stat
    import sys
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from fixture_blobs import resolve_fixture_blobs

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--manifest', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--operator-profile',type=Path)
    parser.add_argument('--operator-profile-sha256')
    parser.add_argument('--boundary',type=Path)
    args = parser.parse_args(argv)
    if os.path.lexists(args.output):
        _fail('output_exists')
    descriptor = os.open(args.manifest, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(descriptor, 'rb') as stream:
        before = os.fstat(stream.fileno())
        if not stat.S_ISREG(before.st_mode) or before.st_size > 4 * 1024 * 1024:
            _fail('manifest_bound')
        raw = stream.read(4 * 1024 * 1024 + 1)
        after = os.fstat(stream.fileno())
    identity = lambda item: (item.st_dev, item.st_ino, item.st_size, item.st_mtime_ns, item.st_ctime_ns)
    if (len(raw) > 4 * 1024 * 1024 or identity(before) != identity(after)
            or identity(after) != identity(os.stat(args.manifest, follow_symlinks=False))):
        _fail('manifest_unstable')
    task = resolve_fixture_blobs(json.loads(raw), args.manifest)
    enabled(task)
    document = 'source_reproduction_contract' in task.get('qualification',{})
    if document:
        from source_inspection_document_profile import read_profile,validate_profile
        if args.operator_profile is None or args.operator_profile_sha256 is None or args.boundary is None:
            _fail('document_operator_profile_required')
        profile=read_profile(args.operator_profile,args.operator_profile_sha256)
        actual,tool=validate_profile(profile,manifest=args.manifest,boundary=args.boundary,
            helper=Path(__file__).resolve(),pinned_python=PINNED_PYTHON,validate_tool=True)
        if _digest(_bounded_file(sys.executable,64*1024*1024,follow=True))!=profile['python_sha256']:
            _fail('document_interpreter_identity')
        receipt=reproduce_source_companions(task,document_profile=profile,pdf_tool=tool)
        validate_inspection_ranges(task,receipt)
        after,_=validate_profile(profile,manifest=args.manifest,boundary=args.boundary,
            helper=Path(__file__).resolve(),pinned_python=PINNED_PYTHON,validate_tool=True)
        if after!=actual or read_profile(args.operator_profile,args.operator_profile_sha256)!=profile:
            _fail('document_profile_changed')
        receipt['document_runtime']=dict(**actual,external_profile_sha256=args.operator_profile_sha256,
            pdf_tool_executable_sha256=tool.executable_sha256)
    else:
        if any(v is not None for v in (args.operator_profile,args.operator_profile_sha256,args.boundary)):
            _fail('undeclared_document_profile')
        receipt = reproduce_source_companions(task)
        validate_inspection_ranges(task, receipt)
    receipt['manifest_sha256'] = _digest(raw)
    receipt['reproducer_sha256'] = _digest(Path(__file__).read_bytes())
    output = os.open(args.output, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(output, 'w', encoding='utf-8') as stream:
        json.dump(receipt, stream, indent=2)
        stream.write('\n')
    print(json.dumps(dict(sources=len(receipt['sources']), source_inspection_qualified=False,
        network_acquisition_qualified=False, native_consumption_qualified=False)))


if __name__ == '__main__':
    main()
