# SPDX-License-Identifier: MIT
"""Trusted observations of unchanged native persistence; no model path grants."""
import copy
import hashlib
import inspect
import json
import os
from pathlib import Path
import secrets
import stat
import re

MAX_BYTES = 8 * 1024 * 1024
CONTRACT = 'original_native_persisted_result_v1'
NATIVE_FUNCTIONS = {'maybe_persist_tool_result', '_pageable_text',
    '_build_persisted_message', '_safe_result_filename', 'extract_persisted_path'}
AGGREGATE_CONTRACT = 'original_native_aggregate_persisted_result_v1'


def digest(value):
    return hashlib.sha256(json.dumps(value, ensure_ascii=False,
        separators=(',', ':')).encode()).hexdigest()


def read_owned(path, anchor):
    """Open every fixture child without following links and retain file identity."""
    anchor = Path(anchor).resolve(strict=True)
    path = Path(path)
    if not path.is_absolute() or path != Path(os.path.normpath(path)):
        raise ValueError('Noncanonical owned spill path')
    try:
        parts = path.relative_to(anchor).parts
    except ValueError as error:
        raise ValueError('Spill path outside owning anchor') from error
    if not parts or any(part in {'.', '..', ''} for part in parts):
        raise ValueError('Invalid owned spill child')
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    directory = os.open(anchor, flags | os.O_DIRECTORY)
    try:
        for part in parts[:-1]:
            child = os.open(part, flags | os.O_DIRECTORY, dir_fd=directory)
            os.close(directory)
            directory = child
        descriptor = os.open(parts[-1], flags, dir_fd=directory)
        try:
            before = os.fstat(descriptor)
            if not stat.S_ISREG(before.st_mode) or before.st_size > MAX_BYTES:
                raise ValueError('Owned spill is not a bounded regular file')
            chunks = []
            total = 0
            while chunk := os.read(descriptor, 65536):
                total += len(chunk)
                if total > MAX_BYTES:
                    raise ValueError('Owned spill exceeds existing file bound')
                chunks.append(chunk)
            after = os.fstat(descriptor)
            identity = lambda value: (value.st_dev, value.st_ino,
                value.st_size, value.st_mtime_ns, value.st_ctime_ns)
            if identity(before) != identity(after) or total != after.st_size:
                raise ValueError('Owned spill changed during observation')
            data = b''.join(chunks)
            return data, dict(path=str(path), device=after.st_dev,
                inode=after.st_ino, bytes=total, mtime_ns=after.st_mtime_ns,
                ctime_ns=after.st_ctime_ns,
                sha256=hashlib.sha256(data).hexdigest())
        finally:
            os.close(descriptor)
    finally:
        os.close(directory)


def native_observation(content, output, tool_name, call_id, anchor):
    """Called with the actual inputs/return of pinned maybe_persist_tool_result."""
    from tools import tool_result_storage as native
    from network_delivery_ack import native_serialized_content
    if not isinstance(content, str) or not isinstance(output, str):
        raise ValueError('Unqualified multimodal persistence')
    if content == output:
        return None
    path = native.extract_persisted_path(output)
    if not path:
        raise ValueError('Unqualified native inline truncation')
    if Path(path).name != native._safe_result_filename(call_id):
        raise ValueError('Native spill filename differs from actual call identity')
    data, identity = read_owned(path, anchor)
    expected = native._pageable_text(content).encode('utf-8', errors='replace')
    if data != expected:
        raise ValueError('Native persisted bytes differ from actual native input')
    return dict(contract=CONTRACT, tool_name=tool_name, tool_call_id=call_id,
        input_digest=digest(content), output=output, output_digest=digest(output),
        serialized_result_digest=digest(native_serialized_content(tool_name, output, call_id)),
        spill=identity, native_source=dict(path=str(Path(native.__file__).resolve()),
            sha256=hashlib.sha256(Path(native.__file__).read_bytes()).hexdigest()),
        native_functions={name:hashlib.sha256(inspect.getsource(
            getattr(native, name)).encode()).hexdigest() for name in
            ('maybe_persist_tool_result', '_pageable_text', '_build_persisted_message',
             '_safe_result_filename', 'extract_persisted_path')})


def install_native_observer(dispatcher, anchor):
    """Observe both native persistence stages without changing their behavior."""
    import agent.tool_executor as executor
    original = executor.maybe_persist_tool_result
    if getattr(original, '_evaluation_persistence_observer', False):
        raise ValueError('Duplicate native persistence observer installation')
    def observed(*args, **kwargs):
        bound = inspect.signature(original).bind(*args, **kwargs)
        bound.apply_defaults()
        output = original(*args, **kwargs)
        values = bound.arguments
        observation = native_observation(values['content'], output,
            values['tool_name'], values['tool_use_id'], anchor)
        if observation is not None:
            dispatcher.observe_persisted_transform(observation)
        return output
    observed._evaluation_persistence_observer = True
    executor.maybe_persist_tool_result = observed
    return original


def install_native_aggregate_observer(dispatcher, anchor):
    """Bind actual in-place batch replacements to their prior native TOOL body."""
    import agent.tool_executor as executor
    from tools import tool_result_storage as native
    from network_delivery_ack import native_serialized_content
    original = executor.enforce_turn_budget
    if getattr(original, '_evaluation_persistence_observer', False):
        raise ValueError('Duplicate native aggregate observer installation')

    def observed(*args, **kwargs):
        bound = inspect.signature(original).bind(*args, **kwargs)
        bound.apply_defaults()
        batch = bound.arguments['tool_messages']
        before = copy.deepcopy(batch)
        identities = [row.get('tool_call_id') for row in before]
        if (any(not isinstance(identity, str) or not identity for identity in identities)
                or len(set(identities)) != len(identities)):
            raise ValueError('Native aggregate requires unique actual call IDs')
        result = original(*args, **kwargs)
        if result is not batch or len(batch) != len(before):
            raise ValueError('Native aggregate result identity changed')
        for prior, current in zip(before, batch):
            if prior == current:
                continue
            if (not isinstance(prior, dict) or not isinstance(current, dict)
                    or {k:v for k,v in prior.items() if k != 'content'} !=
                       {k:v for k,v in current.items() if k != 'content'}
                    or prior.get('role') != 'tool'):
                raise ValueError('Native aggregate changed non-content fields')
            identity = prior.get('tool_call_id')
            if identity in getattr(dispatcher, '_pdf_witness_calls', {}):
                raise ValueError('Selected PDF witness requires complete next MAIN body, not aggregate stub')
            actual = dispatcher._native_results.get(identity)
            guardrail = dispatcher._native_guardrails.get(identity)
            if (actual is None or guardrail is None
                    or native_serialized_content(actual['name'], guardrail, identity) != prior.get('content')):
                raise ValueError('Native aggregate input differs from trusted TOOL serialization')
            observation = native_observation(prior['content'], current['content'],
                actual['name'], identity, anchor)
            if observation is None:
                raise ValueError('Native aggregate changed without persistence')
            observation['aggregate'] = dict(contract=AGGREGATE_CONTRACT,
                input_serialized_digest=observation['input_digest'])
            observation['input_digest'] = digest(guardrail)
            # Aggregate replacement is already the final TOOL content. It is
            # never passed through make_tool_result_message a second time.
            observation['serialized_result_digest'] = digest(current['content'])
            observation['native_functions']['enforce_turn_budget'] = hashlib.sha256(
                inspect.getsource(native.enforce_turn_budget).encode()).hexdigest()
            dispatcher.observe_persisted_transform(observation)
        return result

    observed._evaluation_persistence_observer = True
    executor.enforce_turn_budget = observed
    return original


def native_read_projection(identity, arguments, result, task_id, workspace):
    """Project immutable bytes through actual pinned native formatting functions."""
    from tools import file_tools
    from agent import redact
    data, current = read_owned(identity['path'], workspace)
    if current != identity:
        raise ValueError('Mapped source changed before native read projection')
    payload = json.loads(result) if isinstance(result, str) else result
    if not isinstance(payload, dict) or not isinstance(payload.get('content'), str) or payload.get('error'):
        raise ValueError('Mapped native read lacks actual content')
    offset, limit = file_tools.normalize_read_pagination(
        arguments.get('offset', 1), arguments.get('limit', file_tools.DEFAULT_READ_LIMIT))
    lines = data.decode('utf-8').split('\n')
    selected = '\n'.join(lines[offset-1:offset-1+limit])
    operations = file_tools._get_file_ops(task_id)
    projected = operations._add_line_numbers(selected, offset) if selected else ''
    if len(projected) > file_tools._get_max_read_chars():
        projected = file_tools._apply_char_budget({}, projected, offset,
            payload.get('total_lines'), file_tools._get_max_read_chars())
    projected = redact.redact_sensitive_text(projected, file_read=True,
        secret_file=redact._is_secret_file_arg(identity['path']))
    if projected != payload['content']:
        raise ValueError('Actual mapped read differs from native source projection')
    functions = [file_tools.normalize_read_pagination, operations._add_line_numbers, file_tools._apply_char_budget,
        redact.redact_sensitive_text, redact._is_secret_file_arg]
    return dict(contract=CONTRACT, source_sha256=identity['sha256'],
        copy_identity=copy.deepcopy(identity), normalized_offset=offset, normalized_limit=limit, content_sha256=hashlib.sha256(projected.encode()).hexdigest(),
        native_projection_matches=True, native_functions={f.__qualname__:hashlib.sha256(
            inspect.getsource(f).encode()).hexdigest() for f in functions},
        native_truncated_lines=bool(payload.get('truncated_lines')),
        whole_spill_content_delivered=not payload.get('truncated') and not payload.get('truncated_lines'))


class OwnedSpillCopies:
    """Exact-file read authority, validated before and after native dispatch.

    Workspace copies are not OS-immutable. Raw contained code can mutate them;
    identity/hash verification and returned-content checking reject such reads.
    """
    def __init__(self, original_anchor, workspace, native_source=None, epoch=None):
        self.original_anchor = Path(original_anchor).resolve()
        self.workspace = Path(workspace).resolve()
        self.entries = {}
        self.receipts = []
        self.native_source = Path(native_source).resolve() if native_source else None
        self.epoch = epoch
        self.root = self.workspace / '.evaluation_spill'
        self.root.mkdir(mode=0o700, exist_ok=False)

    def register(self, observation):
        if observation.get('contract') != CONTRACT:
            raise ValueError('Unsupported native persistence observation')
        if self.native_source is not None:
            keys = {'contract','tool_name','tool_call_id','input_digest','output',
                'output_digest','serialized_result_digest','spill','native_source','native_functions'}
            function_names = NATIVE_FUNCTIONS
            if 'aggregate' in observation:
                keys = keys | {'aggregate'}
                function_names = NATIVE_FUNCTIONS | {'enforce_turn_budget'}
                aggregate = observation['aggregate']
                if (not isinstance(aggregate, dict) or set(aggregate) != {'contract','input_serialized_digest'}
                        or aggregate['contract'] != AGGREGATE_CONTRACT
                        or not isinstance(aggregate['input_serialized_digest'], str)
                        or not re.fullmatch('[0-9a-f]{64}', aggregate['input_serialized_digest'])
                        or observation['serialized_result_digest'] != observation['output_digest']):
                    raise ValueError('Invalid native aggregate observation')
            source = observation.get('native_source')
            functions = observation.get('native_functions')
            if (set(observation) != keys or not isinstance(source,dict)
                    or source != dict(path=str(self.native_source),
                        sha256=hashlib.sha256(self.native_source.read_bytes()).hexdigest())
                    or not isinstance(functions,dict) or set(functions) != function_names
                    or any(not isinstance(value,str) or not re.fullmatch('[0-9a-f]{64}',value) for value in functions.values())
                    or not isinstance(observation.get('tool_call_id'),str)
                    or not isinstance(observation.get('tool_name'),str)
                    or not isinstance(observation.get('output'),str)
                    or digest(observation['output']) != observation['output_digest']):
                raise ValueError('Native persistence source or strict shape differs')
        identity = observation['spill']
        original = identity['path']
        if original in self.entries:
            raise ValueError('Duplicate native spill registration')
        data, observed = read_owned(original, self.original_anchor)
        if observed != identity:
            raise ValueError('Original spill changed before parent registration')
        target = self.root / (secrets.token_hex(24) + '.txt')
        workspace_fd = os.open(self.workspace, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            directory_fd = os.open('.evaluation_spill', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                dir_fd=workspace_fd)
        finally:
            os.close(workspace_fd)
        try:
            descriptor = os.open(target.name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                0o600, dir_fd=directory_fd)
        finally:
            os.close(directory_fd)
        try:
            offset = 0
            while offset < len(data):
                written = os.write(descriptor, data[offset:])
                if written <= 0:
                    raise ValueError('Owned spill copy did not settle')
                offset += written
            os.fsync(descriptor)
        finally:
            os.close(descriptor)
        copied, copy_identity = read_owned(target, self.workspace)
        if copied != data:
            raise ValueError('Owned spill copy differs from native bytes')
        entry = dict(original=copy.deepcopy(identity), copy=copy_identity,
            tool_call_id=observation['tool_call_id'], epoch=self.epoch,
            native_functions=observation['native_functions'])
        self.entries[original] = entry
        return copy.deepcopy(entry)

    def before_read(self, original):
        if original not in self.entries:
            raise ValueError('Unregistered native spill read')
        entry = self.entries[original]
        for identity, anchor in ((entry['original'], self.original_anchor),
                                  (entry['copy'], self.workspace)):
            _, current = read_owned(identity['path'], anchor)
            if current != identity:
                raise ValueError('Native spill or owned copy changed')
        return entry['copy']['path']

    def after_read(self, original, arguments, result, call_id, projection=None):
        mapped = self.before_read(original)
        data, _ = read_owned(mapped, self.workspace)
        # Preserve real read_file behavior; prove its actual returned lines,
        # including any bounded prefix, rather than manufacturing a result.
        payload = json.loads(result) if isinstance(result, str) else result
        content = payload.get('content') if isinstance(payload, dict) else None
        if not isinstance(content, str) or payload.get('error'):
            raise ValueError('Native mapped read did not return source content')
        offset = projection.get('normalized_offset') if projection else arguments.get('offset', 1)
        limit = projection.get('normalized_limit') if projection else arguments.get('limit', 2000)
        if type(offset) is not int or type(limit) is not int or offset < 1 or limit < 1:
            raise ValueError('Unqualified native spill read arguments')
        lines = data.decode('utf-8').splitlines()
        expected = '\n'.join(f'{offset+i}|{line}' for i,line in
            enumerate(lines[offset-1:offset-1+limit]))
        if projection is not None:
            if (projection.get('contract') != CONTRACT or projection.get('copy_identity') != self.entries[original]['copy']
                    or projection.get('source_sha256') != self.entries[original]['copy']['sha256']
                    or projection.get('content_sha256') != hashlib.sha256(content.encode()).hexdigest()
                    or projection.get('native_projection_matches') is not True
                    or not projection.get('native_functions')):
                raise ValueError('Trusted native read projection binding differs')
        elif not content or not expected.startswith(content):
            raise ValueError('Actual native spill read differs from verified copied bytes')
        receipt = dict(contract=CONTRACT, requested_native_path=original,
            mapped_native_read_path=mapped, originating_tool_call_id=self.entries[original]['tool_call_id'],
            epoch=self.epoch,
            read_tool_call_id=call_id, source_sha256=self.entries[original]['original']['sha256'],
            copy_identity=copy.deepcopy(self.entries[original]['copy']),
            content_sha256=hashlib.sha256(content.encode()).hexdigest(),
            original_and_copy_unchanged=True, genuine_native_read=True,
            native_projection=copy.deepcopy(projection),
            nested_native_path_supported=False)
        self.receipts.append(receipt)
        return receipt
