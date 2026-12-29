# SPDX-License-Identifier: MIT
"""Observe actual original file-operation reads; never derive proof from stdout."""
import base64
import hashlib
import json
import os
import re
import stat
import threading
from contextlib import contextmanager
from pathlib import Path

_dispatch_lock = threading.Lock()
_active_dispatch = None
PDF_WITNESS_CONTRACT = 'trusted_fixed_terminal_pdf_witness_v1'
_SHA256 = re.compile(r'[0-9a-f]{64}\Z')
_CHAT_PDF = re.compile(r'/chat/[A-Za-z0-9._/-]+\.pdf\Z', re.IGNORECASE)


def arguments_sha256(arguments):
    encoded = json.dumps(arguments, sort_keys=True, separators=(',', ':'),
                         ensure_ascii=False, allow_nan=False).encode('utf-8')
    return hashlib.sha256(encoded).hexdigest()


def pdf_witness_observation_id(witness):
    """Identify one native child observation without retaining page content."""
    if not isinstance(witness, dict):
        return None
    bound = {key: witness.get(key) for key in (
        'contract_version', 'actual_parent_tool_call_id', 'parent_tool',
        'parent_arguments_sha256', 'parent_code_sha256',
        'native_terminal_arguments_sha256', 'fixed_utility_path',
        'fixed_utility_sha256', 'fixed_utility_identity_before',
        'fixed_utility_identity_after', 'exact_argv', 'source_path',
        'source_full_sha256', 'source_bytes', 'source_identity_before',
        'source_identity_after', 'first_page', 'last_page',
        'successful_exit_code', 'complete_native_output_sha256',
        'complete_native_output_bytes', 'outer_tool',
        'outer_arguments_sha256', 'outer_code_sha256',
        'outer_result_output_sha256', 'outer_result_body_sha256',
        'native_output_delivery_kind',
    )}
    try:
        return arguments_sha256(bound)
    except (TypeError, ValueError):
        return None


@contextmanager
def dispatch_scope(name, arguments, tool_call_id):
    """Bind the serial worker's real dispatch, including its native RPC thread."""
    global _active_dispatch
    descriptor = dict(parent_tool=name, parent_tool_call_id=tool_call_id,
        parent_arguments_sha256=arguments_sha256(arguments),
        parent_code_sha256=hashlib.sha256(arguments['code'].encode('utf-8')).hexdigest()
            if name == 'execute_code' and isinstance(arguments.get('code'), str) else None)
    with _dispatch_lock:
        if _active_dispatch is not None:
            raise ValueError('Overlapping original source dispatcher scope')
        _active_dispatch = descriptor
    try:
        yield
    finally:
        with _dispatch_lock:
            _active_dispatch = None


def native_dispatch_receipt(name, arguments, tool_call_id, result, called):
    """Trusted native result metadata; stdout never supplies source proof."""
    try:
        body = json.loads(result) if isinstance(result, str) else result
    except (ValueError, TypeError):
        body = None
    successful = isinstance(body, dict) and not body.get('error') and not body.get('not_found')
    if name == 'execute_code':
        successful = successful and body.get('status') == 'success' and \
            type(body.get('exit_code')) is int and body['exit_code'] == 0
    elif name == 'read_file':
        successful = successful and isinstance(body.get('content'), str) and bool(body['content'])
    else:
        successful = False
    return dict(contract='native_source_dispatch_v1', tool_call_id=tool_call_id, name=name,
        arguments_sha256=arguments_sha256(arguments),
        code_sha256=hashlib.sha256(arguments['code'].encode('utf-8')).hexdigest()
            if name == 'execute_code' and isinstance(arguments.get('code'), str) else None,
        original_dispatcher_called=called is True, successful=bool(called and successful),
        stdout_truncated=body.get('stdout_truncated') is True if isinstance(body, dict) else False)


def snapshot(path):
    try:
        return _snapshot(path)
    except (OSError, ValueError):
        # Missing/unreadable evidence remains unqualified; preserve tool behavior.
        return None


def _snapshot(path):
    path = Path(path)
    if path.is_symlink() or not path.is_file():
        return None
    before = path.stat()
    identity = (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns)
    if before.st_size > 8 * 1024 * 1024:
        return None
    with path.open('rb') as stream:
        opened_before = os.fstat(stream.fileno())
        if identity != (opened_before.st_dev, opened_before.st_ino,
                        opened_before.st_size, opened_before.st_mtime_ns):
            return None
        data = stream.read(8 * 1024 * 1024 + 1)
        opened_after = os.fstat(stream.fileno())
    if len(data) > 8 * 1024 * 1024:
        return None
    after = path.stat()
    if identity != (opened_after.st_dev, opened_after.st_ino,
                    opened_after.st_size, opened_after.st_mtime_ns) or \
            identity != (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns):
        return None
    return dict(path=str(path.resolve()), sha256=hashlib.sha256(data).hexdigest(),
                identity=list(identity), bytes=len(data))


def install(*, workspace_namespace=None, workspace=None, pdf_witness=None):
    from tools.file_operations import ShellFileOperations
    from workspace_namespace import WorkspaceNamespace
    namespace = WorkspaceNamespace(workspace, workspace_namespace) if workspace_namespace else None
    receipts = ObserverReceipts()
    for name in ('read_file', 'read_file_bytes'):
        original = getattr(ShellFileOperations, name)

        def observed(self, path, *args, _original=original, _name=name, **kwargs):
            before = snapshot(path)
            result = _original(self, path, *args, **kwargs)
            after = snapshot(path)
            if namespace is not None:
                try:
                    actual = str(namespace.resolve(path))
                    if before is not None:
                        before['path'] = actual
                    if after is not None:
                        after['path'] = actual
                except ValueError:
                    before, after = None, None
            successful = not result.error
            if _name == 'read_file_bytes':
                try:
                    actual = base64.b64decode(result.base64_content, validate=True)
                    successful = successful and before is not None and \
                        hashlib.sha256(actual).hexdigest() == before['sha256']
                except (ValueError, TypeError):
                    successful = False
            else:
                successful = successful and isinstance(result.content, str) and bool(result.content)
            receipts.append(dict(requested_path=str(path), observer_contract='observed_file_operations_v2',
                boundary='original_file_operations.' + _name,
                before=before, after=after, stable=before is not None and before == after,
                successful=bool(successful), whole_file_content_delivered=False))
            with _dispatch_lock:
                parent = dict(_active_dispatch) if _active_dispatch is not None else {}
            receipts[-1].update(parent)
            if _name == 'read_file':
                receipts[-1].update(offset=kwargs.get('offset', args[0] if args else 1),
                    limit=kwargs.get('limit', args[1] if len(args) > 1 else 2000),
                    returned_content_sha256=hashlib.sha256((result.content or '').encode('utf-8')).hexdigest())
            return result

        setattr(ShellFileOperations, name, observed)
    if pdf_witness is not None:
        receipts.pdf_witnesses = install_pdf_terminal_witness(pdf_witness)
    return receipts


class ObserverReceipts(list):
    """Legacy list shape with optional private observer state."""


def validate_pdf_witness_contract(value):
    """Validate the fixed, private pdftotext command allow-list."""
    if not isinstance(value, dict) or set(value) != {
            'contract_version', 'executable_path', 'executable_sha256', 'pages'}:
        raise ValueError('Malformed fixed terminal PDF witness contract')
    if (value.get('contract_version') != PDF_WITNESS_CONTRACT
            or value.get('executable_path') != '/usr/bin/pdftotext'
            or not isinstance(value.get('executable_sha256'), str)
            or not _SHA256.fullmatch(value['executable_sha256'])):
        raise ValueError('Unsupported fixed terminal PDF witness contract')
    pages = value.get('pages')
    if not isinstance(pages, list) or not pages or len(pages) > 128:
        raise ValueError('Invalid fixed terminal PDF page list')
    seen = set()
    for row in pages:
        if not isinstance(row, dict) or set(row) != {
                'path', 'source_sha256', 'first_page', 'last_page'}:
            raise ValueError('Malformed fixed terminal PDF page contract')
        path = row.get('path')
        first, last = row.get('first_page'), row.get('last_page')
        identity = (path, first, last)
        if (not isinstance(path, str) or not path.startswith('/chat/')
                or '\\' in path or any(part in {'', '.', '..'} for part in path[1:].split('/'))
                or not _CHAT_PDF.fullmatch(path)
                or not isinstance(row.get('source_sha256'), str)
                or not _SHA256.fullmatch(row['source_sha256'])
                or type(first) is not int or type(last) is not int
                or first < 1 or last < first or last - first + 1 > 16
                or identity in seen):
            raise ValueError('Invalid fixed terminal PDF page contract')
        seen.add(identity)
    return value


def _full_snapshot(path, *, limit=8 * 1024 * 1024):
    """Hash one regular named file and pin device/inode/times around the read."""
    path = Path(path)
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        with os.fdopen(descriptor, 'rb') as stream:
            before = os.fstat(stream.fileno())
            if not stat.S_ISREG(before.st_mode) or before.st_size > limit:
                return None
            data = stream.read(limit + 1)
            after = os.fstat(stream.fileno())
        named = path.stat(follow_symlinks=False)
    except OSError:
        return None
    def identity(value):
        return [value.st_dev, value.st_ino, value.st_size,
                value.st_mtime_ns, value.st_ctime_ns]
    if len(data) > limit or identity(before) != identity(after) or identity(after) != identity(named):
        return None
    return dict(path=str(path), sha256=hashlib.sha256(data).hexdigest(),
                bytes=len(data), identity=identity(after))


def _command(executable, row):
    return (f'{executable} -layout -f {row["first_page"]} '
            f'-l {row["last_page"]} {row["path"]} -')


def _terminal_arguments_match(arguments, command):
    return (isinstance(arguments, dict)
            and arguments.get('command') == command
            and set(arguments) in ({'command'}, {'command', 'timeout', 'workdir'})
            and (set(arguments) == {'command'}
                 or (arguments['timeout'] is None and arguments['workdir'] is None)))


def install_pdf_terminal_witness(contract):
    """Wrap the registered native terminal handler; generic stdout cannot enter here."""
    validate_pdf_witness_contract(contract)
    from tools.registry import registry
    entry = registry.get_entry('terminal')
    if entry is None:
        raise ValueError('Native terminal handler is unavailable')
    original = entry.handler
    witnesses = []
    executable = contract['executable_path']
    allowed = [(_command(executable, row), row) for row in contract['pages']]

    def observed(arguments, **kwargs):
        matches = [row for command, row in allowed
                   if _terminal_arguments_match(arguments, command)]
        if len(matches) != 1:
            return original(arguments, **kwargs)
        row = matches[0]
        with _dispatch_lock:
            parent = dict(_active_dispatch) if _active_dispatch is not None else None
        source_before = _full_snapshot(row['path'])
        utility_before = _full_snapshot(executable, limit=1024 * 1024)
        result = original(arguments, **kwargs)
        source_after = _full_snapshot(row['path'])
        utility_after = _full_snapshot(executable, limit=1024 * 1024)
        try:
            body = json.loads(result) if isinstance(result, str) else result
        except (TypeError, ValueError):
            body = None
        output = body.get('output') if isinstance(body, dict) else None
        from tools.tool_output_limits import get_max_bytes
        output_limit = get_max_bytes()
        complete = (isinstance(output, str) and bool(output)
                    and len(output.encode('utf-8')) <= output_limit
                    and '... [OUTPUT TRUNCATED - ' not in output
                    and not any(key in body for key in (
                        'full_output_path', 'truncation_note', 'output_total_chars')))
        stable_source = source_before is not None and source_before == source_after
        stable_utility = utility_before is not None and utility_before == utility_after
        success = (parent is not None and stable_source and stable_utility
                   and source_before['sha256'] == row['source_sha256']
                   and utility_before['sha256'] == contract['executable_sha256']
                   and isinstance(body, dict) and body.get('error') is None
                   and type(body.get('exit_code')) is int and body['exit_code'] == 0
                   and complete)
        witness = dict(contract_version=PDF_WITNESS_CONTRACT,
            actual_parent_tool_call_id=parent.get('parent_tool_call_id') if parent else None,
            parent_tool=parent.get('parent_tool') if parent else None,
            parent_arguments_sha256=parent.get('parent_arguments_sha256') if parent else None,
            parent_code_sha256=parent.get('parent_code_sha256') if parent else None,
            native_terminal_arguments_sha256=arguments_sha256(arguments),
            fixed_utility_path=executable,
            fixed_utility_sha256=utility_before.get('sha256') if utility_before else None,
            fixed_utility_identity_before=utility_before.get('identity') if utility_before else None,
            fixed_utility_identity_after=utility_after.get('identity') if utility_after else None,
            exact_argv=[executable, '-layout', '-f', str(row['first_page']), '-l',
                        str(row['last_page']), row['path'], '-'],
            source_path=row['path'],
            source_full_sha256=source_before.get('sha256') if source_before else None,
            source_bytes=source_before.get('bytes') if source_before else None,
            source_identity_before=source_before.get('identity') if source_before else None,
            source_identity_after=source_after.get('identity') if source_after else None,
            first_page=row['first_page'], last_page=row['last_page'],
            successful_exit_code=body.get('exit_code') if isinstance(body, dict) else None,
            complete_native_output_sha256=(hashlib.sha256(output.encode('utf-8')).hexdigest()
                                           if complete else None),
            complete_native_output_bytes=(len(output.encode('utf-8')) if complete else None),
            source_stable=stable_source, fixed_utility_stable=stable_utility,
            native_terminal_successful=bool(success))
        witnesses.append(witness)
        return result

    entry.handler = observed
    return witnesses


def finalize_pdf_witnesses(witnesses, name, arguments, tool_call_id, result):
    """Bind nested terminal proof to the successful outer native dispatch."""
    selected = [row for row in witnesses
                if row.get('actual_parent_tool_call_id') == tool_call_id]
    if not selected:
        return []
    try:
        body = json.loads(result) if isinstance(result, str) else result
    except (TypeError, ValueError):
        body = None
    output = body.get('output') if isinstance(body, dict) else None
    outer_success = (name in {'execute_code', 'terminal'} and isinstance(body, dict)
        and body.get('error') in {None, ''} and type(body.get('exit_code')) is int
        and body['exit_code'] == 0 and isinstance(output, str) and bool(output))
    if name == 'execute_code':
        outer_success = outer_success and body.get('status') == 'success' \
            and body.get('stdout_truncated') is False \
            and body.get('stdout_bytes_omitted') == 0
    output_sha = hashlib.sha256(output.encode('utf-8')).hexdigest() if outer_success else None
    from network_delivery_ack import content_digest
    outer_result_sha = content_digest(result) if outer_success else None
    for row in selected:
        delivery_kind = (_complete_native_output_delivery(
            output, row.get('complete_native_output_sha256'),
            row.get('complete_native_output_bytes')) if outer_success else None)
        row['outer_tool'] = name
        row['outer_arguments_sha256'] = arguments_sha256(arguments)
        row['outer_code_sha256'] = (hashlib.sha256(arguments['code'].encode('utf-8')).hexdigest()
            if name == 'execute_code' and isinstance(arguments.get('code'), str) else None)
        row['outer_result_output_sha256'] = output_sha
        row['outer_result_body_sha256'] = outer_result_sha
        row['outer_dispatch_successful'] = bool(outer_success)
        row['native_output_delivery_kind'] = delivery_kind
        row['native_output_delivered_in_outer_result'] = delivery_kind is not None
        row['complete_native_output_joined_to_outer_result'] = bool(
            outer_success and row.get('native_terminal_successful') is True
            and delivery_kind is not None)
    return selected


def _complete_native_output_delivery(output, expected_sha256, expected_bytes):
    """Find one exact complete native body, never a substring or printed hash."""
    if (not isinstance(output, str) or not isinstance(expected_sha256, str)
            or not _SHA256.fullmatch(expected_sha256)
            or type(expected_bytes) is not int or not 1 <= expected_bytes <= 50_000):
        return None

    descriptors = bounded_output_string_descriptors(output)
    raw = [row for row in descriptors
           if row['kind'] == 'exact_raw_outer_output'
           and row['sha256'] == expected_sha256 and row['bytes'] == expected_bytes]
    if len(raw) == 1:
        return 'exact_raw_outer_output'
    leaves = [row for row in descriptors
              if row['kind'] == 'exact_bounded_json_string_leaf'
              and row['sha256'] == expected_sha256 and row['bytes'] == expected_bytes]
    return 'exact_bounded_json_string_leaf' if len(leaves) == 1 else None


def bounded_output_string_descriptors(output):
    """Return bounded hashes for the whole output and decoded JSON strings."""
    if not isinstance(output, str):
        return []
    encoded = output.encode('utf-8')
    descriptors = [dict(kind='exact_raw_outer_output',
                        sha256=hashlib.sha256(encoded).hexdigest(),
                        bytes=len(encoded))]
    if len(encoded) > 128 * 1024:
        return descriptors
    try:
        decoded = json.loads(output)
    except (TypeError, ValueError):
        return descriptors
    pending = [(decoded, 0)]
    json_descriptors = []
    nodes = leaves = 0
    while pending:
        value, depth = pending.pop()
        nodes += 1
        if nodes > 256 or depth > 8:
            return descriptors
        if isinstance(value, str):
            leaves += 1
            leaf = value.encode('utf-8')
            if leaves > 128 or len(leaf) > 50_000:
                return descriptors
            json_descriptors.append(dict(kind='exact_bounded_json_string_leaf',
                sha256=hashlib.sha256(leaf).hexdigest(), bytes=len(leaf)))
        elif isinstance(value, list):
            pending.extend((item, depth + 1) for item in value)
        elif isinstance(value, dict):
            pending.extend((item, depth + 1) for item in value.values())
    return descriptors + json_descriptors
