# SPDX-License-Identifier: MIT
"""Bounded parent-owned pipe client for the original isolated tool dispatcher."""
import json
import os
from pathlib import Path
import selectors
import subprocess
import time
import threading
import re

from isolation import sandbox_command, verify_sandbox_code, write_isolated_config


def worker_command(python, upstream, corpus, profile, sources, workspace, *, workspace_namespace=None, supports_vision=False, spill_publication=None):
    profile, corpus = Path(profile).resolve(), Path(corpus).resolve()
    write_isolated_config(profile, supports_vision=supports_vision)
    tooling = Path(__file__).resolve().parent
    command = sandbox_command(python, upstream, tooling, profile, profile,
                              [str(tooling / 'original_tool_worker.py')])
    # The generic model launcher mounts an exchange; here that placeholder is
    # the disposable TOOL profile only, never the model/control exchange.
    index = command.index('UNBOUND_RESEARCH_BRIDGE_DIRECTORY')
    del command[index - 1:index + 2]
    split = command.index('--chdir')
    workspace = Path(workspace).resolve()
    workspace.mkdir(parents=True, exist_ok=True, mode=0o700)
    from workspace_namespace import WorkspaceNamespace
    mounts = ['--bind', str(workspace), str(workspace)]
    mounts += WorkspaceNamespace(workspace, workspace_namespace).mounts()
    for source in sources.values():
        path = (corpus / source['path']).resolve()
        if not path.is_relative_to(corpus) or not path.is_file():
            raise ValueError('Invalid immutable worker source')
        mounts += ['--ro-bind', str(path), str(path)]
    if spill_publication is not None:
        # Only the dedicated registered-byte publication is visible at the
        # original advertised cache path, never the parent profile.
        mounts += ['--ro-bind', str(spill_publication.root), str(spill_publication.anchor)]
    command[split:split] = mounts + ['--remount-ro', '/']
    command[command.index('--chdir') + 1] = str(workspace)
    command[command.index('TERMINAL_CWD') + 1] = str(workspace)
    return command


class OriginalToolWorker:
    def __init__(self, python, upstream, corpus, profile, manifest,
                 *, workspace, toolsets=('web', 'file', 'terminal', 'code_execution'), timeout=120,
                 revision='b7200efef01dce2097c3c5556843ff3cd2764789', owned_retirement=False, spill_publication=None, delegation_root_task_id=None):
        from local_source_observer import PDF_WITNESS_CONTRACT, validate_pdf_witness_contract
        if manifest.get('local_source_contract') == PDF_WITNESS_CONTRACT:
            validate_pdf_witness_contract(manifest.get('fixed_terminal_pdf_witness'))
        elif 'fixed_terminal_pdf_witness' in manifest:
            raise ValueError('Unselected fixed terminal PDF witness contract')
        if ('unlisted_permission_policy' in manifest
                and manifest['unlisted_permission_policy'] != 'deny_unlisted_permission_v1'):
            raise ValueError('Unsupported original unlisted permission policy')
        if not re.fullmatch('[0-9a-f]{40}', revision):
            raise ValueError('Immutable original tool-worker revision required')
        self.upstream = Path(upstream).resolve()
        actual = subprocess.check_output(['git', '-C', str(upstream), 'rev-parse', 'HEAD'],
                                         text=True, timeout=10).strip()
        if actual != revision or subprocess.call(
                ['git', '-C', str(upstream), 'diff', '--quiet', 'HEAD'], timeout=10):
            raise ValueError('Original tool-worker source provenance mismatch')
        if subprocess.check_output(['git', '-C', str(upstream), 'ls-files',
                '--others', '--exclude-standard'], text=True, timeout=10).strip():
            raise ValueError('Unreviewed original tool-worker source files')
        from network_pause_restore import from_schedule
        network = from_schedule(manifest.get('fault_schedule', []), manifest.get('network_fault_protocol'))
        import secrets
        self.network_epoch = secrets.token_hex(16) if network else None
        self.persistence_epoch = secrets.token_hex(16)
        if type(owned_retirement) is not bool:
            raise ValueError('Owned worker retirement declaration must be bool')
        if delegation_root_task_id is not None and (not owned_retirement or
                not isinstance(delegation_root_task_id, str) or not delegation_root_task_id):
            raise ValueError('Native delegation requires owned worker root identity')
        self.delegation_root_task_id = delegation_root_task_id
        self.native_child_receipts = []
        self.owned_retirement=owned_retirement
        self._owned_closed=threading.Event()
        self._reader_done=threading.Event();self._reader_done.set()
        self._reader_thread=None
        self._retirement_lock=threading.Lock()
        self._owned_retired=False
        self._wakeup=os.pipe() if owned_retirement else None
        self.timeout, self.sequence, self.receipts = timeout, 0, []
        self._call_lock = threading.Lock()
        from native_write_witness import validate_contract
        validate_contract(manifest)
        from workspace_namespace import validate_namespace
        namespace = validate_namespace(manifest.get('workspace_namespace'))
        from original_vision_proof import supports_vision, validate_seeded_images
        vision_enabled = supports_vision(manifest.get('model_profile'))
        seeded_images = validate_seeded_images(manifest.get('seeded_images', []), vision_enabled)
        toolsets = tuple(dict.fromkeys((*toolsets, *(['vision'] if vision_enabled else []))))
        if not vision_enabled and 'vision' in toolsets:
            raise ValueError('Original vision toolset requires explicit capability')
        command = worker_command(python, upstream, corpus, profile, manifest['sources'], workspace,
                                     workspace_namespace=namespace, supports_vision=vision_enabled, spill_publication=spill_publication)
        verify_sandbox_code(command)
        self.process = subprocess.Popen(command, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.buffer = b''
        self.stderr_bytes = 0
        try:
            self._write(dict(version=1, operation='initialize', corpus=str(Path(corpus).resolve()),
                persistence_epoch=self.persistence_epoch,
                **({'delegation_root_task_id':delegation_root_task_id}
                   if delegation_root_task_id is not None else {}),
                **({'tool_availability_profile':manifest['tool_availability_profile']} if 'tool_availability_profile' in manifest else {}),
                sources=manifest['sources'], search=manifest.get('search', {}),
                source_boundary=manifest.get('source_boundary'),
                **({key:manifest[key] for key in ('dispatcher_fault_protocol','dispatcher_fault_urls','search_fault_protocol','search_fault_scope') if key in manifest}),
                **({'required_tool_contract':manifest['required_tool_contract']} if 'required_tool_contract' in manifest else {}),
                **({'local_source_contract':manifest['local_source_contract'],
                    'fixed_terminal_pdf_witness':manifest['fixed_terminal_pdf_witness']}
                   if manifest.get('local_source_contract') == PDF_WITNESS_CONTRACT else {}),
                workspace_namespace=namespace,
                model_profile=dict(supports_vision=vision_enabled), seeded_images=seeded_images,
                **({'unlisted_permission_policy': manifest['unlisted_permission_policy']} if 'unlisted_permission_policy' in manifest else {}),
                permission_controls=manifest.get('permission_controls', []),
                fault_schedule=manifest.get('fault_schedule', []), toolsets=list(toolsets),
                **({'network_epoch': self.network_epoch, 'network_fault_protocol': manifest['network_fault_protocol']} if self.network_epoch else {})))
            ready = self._read()
            if ready.get('version') != 1 or ready.get('operation') != 'ready':
                raise ValueError('Invalid original tool-worker readiness')
            if ready.get('native_delegation_root_task_id') != delegation_root_task_id:
                raise ValueError('Original child-owner readiness mismatch')
            self.tools = ready['tools']
        except BaseException as primary:
            try:
                self.close()
                if spill_publication is not None and not spill_publication.retired:
                    spill_publication.retire()
            except BaseException as cleanup:
                raise BaseExceptionGroup('worker_startup_and_cleanup_failure', [primary, cleanup]) from primary
            raise

    def _write(self, value):
        # The response spends the remainder of this same exchange budget.
        self._request_deadline = time.monotonic() + self.timeout
        data = json.dumps(value).encode()
        if len(data) > 2_000_000:
            raise ValueError('Original tool worker request exceeds IPC budget')
        # Retirement must prove writers have settled before closing descriptors,
        # just as it already does for readers. Calls are serialized by the owner.
        if self.owned_retirement:
            self._begin_io()
        try:
            self._write_inner(data + b'\n', self._request_deadline)
        finally:
            if self.owned_retirement: self._reader_done.set()

    def _begin_io(self):
        # Admission and close are atomic: close cannot observe an idle owner
        # while a newly admitted operation starts using its descriptors.
        with self._retirement_lock:
            if self._owned_closed.is_set():
                raise RuntimeError('Owned original worker is closing')
            self._reader_done.clear()
            self._reader_thread = threading.get_ident()

    def _write_inner(self, data, deadline):
        descriptor = self.process.stdin.fileno()
        os.set_blocking(descriptor, False)
        pending = memoryview(data)
        with selectors.DefaultSelector() as selector:
            selector.register(descriptor, selectors.EVENT_WRITE)
            selector.register(self.process.stderr, selectors.EVENT_READ)
            if self._wakeup is not None:
                selector.register(self._wakeup[0], selectors.EVENT_READ)
            while pending:
                if self._owned_closed.is_set():
                    raise RuntimeError('Owned original worker retired during dispatch')
                remaining = deadline - time.monotonic()
                events = selector.select(max(0, remaining))
                if remaining <= 0 or not events:
                    if not self.owned_retirement: self.close()
                    raise TimeoutError('Original tool worker deadline exceeded')
                for key, _ in events:
                    if self._owned_closed.is_set():
                        raise RuntimeError('Owned original worker retired during dispatch')
                    if key.fileobj is self.process.stderr:
                        diagnostic = os.read(key.fd, 65536)
                        self.stderr_bytes += len(diagnostic)
                        if not diagnostic: selector.unregister(key.fileobj)
                        if self.stderr_bytes > 2_000_000:
                            if not self.owned_retirement: self.close()
                            raise ValueError('Original worker diagnostics exceed budget')
                    elif key.fd == descriptor:
                        try:
                            pending = pending[os.write(descriptor, pending):]
                        except BlockingIOError:
                            # Readiness is advisory; keep the same bounded wait.
                            continue

    def _read(self):
        if not self.owned_retirement:
            return self._read_inner()
        self._begin_io()
        try:
            return self._read_inner()
        finally:
            self._reader_done.set()

    def _read_inner(self):
        deadline = getattr(self, '_request_deadline', None)
        self._request_deadline = None
        if deadline is None:
            deadline = time.monotonic() + self.timeout
        with selectors.DefaultSelector() as selector:
            selector.register(self.process.stdout, selectors.EVENT_READ)
            selector.register(self.process.stderr, selectors.EVENT_READ)
            if self._wakeup is not None:
                selector.register(self._wakeup[0], selectors.EVENT_READ)
            while b'\n' not in self.buffer:
                if self._owned_closed.is_set():
                    raise RuntimeError('Owned original worker retired during dispatch')
                remaining = deadline - time.monotonic()
                events = selector.select(max(0, remaining))
                if remaining <= 0 or not events:
                    if not self.owned_retirement: self.close()
                    raise TimeoutError('Original tool worker deadline exceeded')
                stdout_ready = False
                for key, _ in events:
                    if self._wakeup is not None and key.fd==self._wakeup[0]:
                        raise RuntimeError('Owned original worker retired during dispatch')
                    if key.fileobj is self.process.stderr:
                        diagnostic = os.read(self.process.stderr.fileno(), 65536)
                        self.stderr_bytes += len(diagnostic)
                        if not diagnostic:
                            selector.unregister(self.process.stderr)
                        if self.stderr_bytes > 2_000_000:
                            if not self.owned_retirement: self.close()
                            raise ValueError('Original worker diagnostics exceed budget')
                    else:
                        stdout_ready = True
                if not stdout_ready:
                    continue
                chunk = os.read(self.process.stdout.fileno(), 65536)
                if not chunk:
                    raise RuntimeError('Original tool worker exited before a response')
                self.buffer += chunk
                if len(self.buffer) > 2_000_000:
                    if not self.owned_retirement: self.close()
                    raise ValueError('Original tool worker response exceeds IPC budget')
        if self._owned_closed.is_set():
            raise RuntimeError('Owned original worker retired before reply')
        line, self.buffer = self.buffer.split(b'\n', 1)
        return json.loads(line)

    def call(self, name, arguments, run_id, tool_call_id, *, dispatcher_context=None, persisted_read=None, native_child=None):
        # The original loop may request parallel calls. Serialize this pipe
        # transport explicitly; original tool bodies and hooks remain intact.
        with self._call_lock:
            return self._call(name, arguments, run_id, tool_call_id,
                              dispatcher_context=dispatcher_context, persisted_read=persisted_read, native_child=native_child)

    def refuse(self, name, arguments, run_id, tool_call_id, *, native_child=None):
        # Trusted parent-only policy event; worker independently verifies denial.
        with self._call_lock:
            return self._call(name, arguments, run_id, tool_call_id, operation='policy_refusal', native_child=native_child)

    def _call(self, name, arguments, run_id, tool_call_id, *, dispatcher_context=None, operation='tool_call', persisted_read=None, native_child=None):
        self.sequence += 1
        self._write(dict(version=1, operation=operation, sequence=self.sequence,
            name=name, arguments=arguments, run_id=run_id, tool_call_id=tool_call_id,
            dispatcher_context=dispatcher_context or {},
            **({'persisted_read': persisted_read} if persisted_read is not None else {}),
            **({'native_child':native_child} if native_child is not None else {})))
        result = self._read()
        if any(result.get(key) != expected for key, expected in dict(version=1,
                operation='tool_result', sequence=self.sequence, name=name,
                tool_call_id=tool_call_id).items()):
            self.close()
            raise ValueError('Original tool worker response identity mismatch')
        self.receipts.append(dict(sequence=self.sequence, name=name, run_id=run_id,
            tool_call_id=tool_call_id, network_violations=result['network_violations'],
            source_fault_receipts=result.get('source_fault_receipts', [])))
        if native_child is not None:
            if result.get('native_child') != native_child:
                raise ValueError('Native child dispatch result identity mismatch')
            self.receipts[-1]['native_child'] = native_child
        self.receipts[-1]['filesystem_refusal_receipts'] = result.get('filesystem_refusal_receipts', [])
        self.receipts[-1]['user_turn_receipts'] = result.get('user_turn_receipts', [])
        self.receipts[-1]['first_controller_denial_preserved'] = result.get('first_controller_denial_preserved', False)
        self.receipts[-1]['permission_fault_receipts'] = result.get('permission_fault_receipts', [])
        self.receipts[-1]['source_access_receipts'] = result.get('source_access_receipts', [])
        self.receipts[-1]['local_source_read_receipts'] = result.get('local_source_read_receipts', [])
        if 'fixed_terminal_pdf_witness_receipts' in result:
            witnesses = result['fixed_terminal_pdf_witness_receipts']
            if (not isinstance(witnesses, list) or not 1 <= len(witnesses) <= 128
                    or any(not isinstance(row, dict)
                           or row.get('actual_parent_tool_call_id') != tool_call_id
                           for row in witnesses)):
                raise ValueError('Invalid fixed terminal PDF worker witness')
            self.receipts[-1]['fixed_terminal_pdf_witness_receipts'] = witnesses
        if 'persisted_read_native_projection' in result:
            self.receipts[-1]['persisted_read_native_projection'] = result['persisted_read_native_projection']
        from local_source_observer import arguments_sha256
        dispatch = result.get('native_source_dispatch_receipt')
        if isinstance(dispatch, dict):
            dispatch = dict(dispatch)
            dispatch['arguments_match_input'] = (
                dispatch.get('arguments_sha256') == arguments_sha256(arguments)
                and dispatch.get('tool_call_id') == tool_call_id
                and dispatch.get('name') == name)
        self.receipts[-1]['native_source_dispatch_receipt'] = dispatch
        if 'native_write_receipts' in result:
            from native_write_witness import validate_worker_writes
            self.receipts[-1]['native_write_receipts'] = validate_worker_writes(result['native_write_receipts'])
        self.receipts[-1]['permission_control_receipts'] = result.get('permission_control_receipts', [])
        self.receipts[-1]['source_boundary_refusal_receipts'] = result.get('source_boundary_refusal_receipts', [])
        self.receipts[-1]['model_image_tool_receipts'] = result.get('model_image_tool_receipts', [])
        self.receipts[-1]['search_fault_observations'] = result.get('search_fault_observations', [])
        self.receipts[-1]['search_fault_receipts'] = result.get('search_fault_receipts', [])
        self.receipts[-1]['dispatcher_fault_receipts'] = result.get('dispatcher_fault_receipts', [])
        if self.network_epoch:
            self.receipts[-1]['network_delivery_receipt'] = result['network_delivery_receipt']
            self.receipts[-1]['network_pause_restore_receipts'] = result['network_pause_restore_receipts']
        return result['result']

    def native_child_event(self, event, binding, *, cleanup_deadline=None):
        if self.delegation_root_task_id is None or event not in {'acquire', 'retire'}:
            raise ValueError('Native child lifecycle not opted in')
        from owned_original_delegation import validate_child_binding
        binding = validate_child_binding(binding, self.delegation_root_task_id)
        with self._call_lock:
            previous_timeout = self.timeout
            if event == 'retire':
                remaining = cleanup_deadline - time.monotonic() if type(cleanup_deadline) in (int, float) else 0
                if not 0 < remaining <= 5:
                    raise ValueError('Native child cleanup deadline exhausted or invalid')
                self.timeout = min(self.timeout, remaining)
            try:
                self.sequence += 1
                self._write(dict(version=1, operation='native_child_' + event,
                                 sequence=self.sequence, binding=binding,
                                 **({'cleanup_deadline':cleanup_deadline} if event == 'retire' else {})))
                result = self._read()
            finally:
                self.timeout = previous_timeout
            if (set(result) != {'version','operation','sequence','binding','receipt','failure_type','failure_code'} or
                    result['version'] != 1 or result['sequence'] != self.sequence or
                    result['operation'] != 'native_child_' + event + '_result' or
                    result['binding'] != binding):
                raise ValueError('Native child lifecycle result identity mismatch')
            self.native_child_receipts.append(result)
            if result['failure_type'] is not None:
                raise RuntimeError('Native child lifecycle refused: ' + result['failure_type'] +
                    (':' + result['failure_code'] if result['failure_code'] else ''))
            return result['receipt']

    def begin_user_turn(self, declaration):
        with self._call_lock:
            self.sequence += 1
            self._write(dict(version=1, operation='begin_user_turn', sequence=self.sequence,
                             declaration=declaration))
            result = self._read()
            if set(result) != {'version', 'operation', 'sequence', 'receipt'} or result['version'] != 1 or result['operation'] != 'begin_user_turn_result' or result['sequence'] != self.sequence:
                self.close()
                raise ValueError('Original user-turn response identity mismatch')
            return result['receipt']

    def acknowledge_network_delivery(self, acknowledgement):
        if not self.network_epoch:
            raise ValueError('Network delivery ACK without explicit optin')
        with self._call_lock:
            self.sequence += 1
            self._write(dict(version=1, operation='network_delivery_ack', sequence=self.sequence,
                             acknowledgement=acknowledgement))
            result = self._read()
            if result.get('version') != 1 or result.get('operation') != 'network_delivery_ack_result' or result.get('sequence') != self.sequence or result.get('acknowledged') is not True:
                self.close()
                raise ValueError('Invalid worker network delivery ACK')
            self.receipts[-1]['network_pause_restore_receipts'] = result['network_pause_restore_receipts']
            self.receipts[-1]['network_fault_qualified'] = result['network_fault_qualified']
            return result

    def close(self, *, deadline=None):
        if self.owned_retirement:
            with self._retirement_lock:
                if self._owned_retired: return
                if not self._owned_closed.is_set():
                    self._owned_closed.set()
                    os.write(self._wakeup[1],b'x')
                if self.process.poll() is None: self.process.kill()
                remaining=lambda: 10 if deadline is None else max(0,deadline-time.monotonic())
                self.process.wait(timeout=remaining())
                if self._reader_thread!=threading.get_ident() and not self._reader_done.wait(remaining()):
                    raise RuntimeError('Owned original worker reader retirement unproven')
                for pipe in (self.process.stdin,self.process.stdout,self.process.stderr): pipe.close()
                for descriptor in self._wakeup: os.close(descriptor)
                self._owned_retired=True
            return
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait(timeout=10)
        for pipe in (self.process.stdin, self.process.stdout, self.process.stderr):
            pipe.close()
