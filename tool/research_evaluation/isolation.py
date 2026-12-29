# SPDX-License-Identifier: MIT
"""Kernel network and filesystem containment for original upstream tool execution."""
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import traceback
import uuid

from contained_bridge_code import (capture_bridge_source_pins,
    stage_contained_bridge_code, verify_staged_bridge_code)


class NetworkDenied(RuntimeError):
    pass


def install_socket_guard(hosts, violations, *, allow_private_unix=False):
    """Fixture DNS is declared transport data, never a real DNS request.

    Namespace isolation also covers native libraries and subprocesses; this
    guard adds observable policy violations for Python requests upstream catches.
    """
    def deny(operation):
        violations.append(dict(operation=operation, frames=[frame.name for frame in
                          traceback.extract_stack(limit=64)[:-1]]))
        raise NetworkDenied('Evaluation network policy denied ' + operation)

    def resolve(host, port, family=0, type=0, proto=0, flags=0):
        if host not in hosts:
            return deny('DNS')
        return [(socket.AF_INET, type or socket.SOCK_STREAM, proto or 6, '',
                 (hosts[host], port or 0))]

    socket.getaddrinfo = resolve
    socket.gethostbyname = lambda host: hosts[host] if host in hosts else deny('DNS')
    original_connect, original_connect_ex, original_sendto = socket.socket.connect, socket.socket.connect_ex, socket.socket.sendto
    def guarded(original, operation):
        def call(connection, *args, **kwargs):
            # AF_UNIX sockets in the worker's private filesystem/network
            # namespace support the original persistent Python kernel RPC.
            if allow_private_unix and connection.family == socket.AF_UNIX:
                return original(connection, *args, **kwargs)
            return deny(operation)
        return call
    socket.socket.connect = guarded(original_connect, 'connect')
    socket.socket.connect_ex = guarded(original_connect_ex, 'connect_ex')
    socket.socket.sendto = guarded(original_sendto, 'sendto')
    socket.create_connection = lambda *args, **kwargs: deny('create_connection')


class SandboxCommand(list):
    """Existing argv shape plus parent-only staging identity receipt."""
    def __init__(self, values, bridge_code_receipt):
        super().__init__(values)
        self.bridge_code_receipt = bridge_code_receipt


def verify_sandbox_code(command):
    """Revalidate curated code immediately before acquiring the native process."""
    if not isinstance(command, SandboxCommand):
        raise ValueError('sandbox_bridge_code_receipt_required')
    return verify_staged_bridge_code(command.bridge_code_receipt)


def sandbox_command(python, upstream, fixtures, profile, exchange, arguments, *, workspace_namespace=None):
    executable = shutil.which('bwrap')
    if not executable:
        raise RuntimeError('bubblewrap required; refusing uncontained upstream execution')
    directories = [Path(value).absolute() for value in
                   (python, upstream, fixtures, profile, exchange)]
    python_path, upstream_path, fixtures_path, profile_path, exchange_path = directories
    tooling = Path(__file__).resolve().parent
    profile_path.mkdir(parents=True, exist_ok=True, mode=0o700)
    source_hashes = capture_bridge_source_pins(tooling)
    receipt = stage_contained_bridge_code(tooling,
        profile_path / ('.bridge-code-' + uuid.uuid4().hex),
        expected_sha256=source_hashes)
    staged = Path(receipt['root'])
    # Test aliases using tooling as fixtures/upstream must not reopen its full
    # directory. The real upstream and immutable corpus mounts stay unchanged.
    if upstream_path.resolve() == tooling:
        upstream_path = staged
    if fixtures_path.resolve() == tooling:
        fixtures_path = staged
    effective_arguments = []
    for argument in arguments:
        candidate = Path(str(argument))
        if candidate.is_absolute() and candidate.parent.resolve() == tooling:
            if candidate.name not in receipt['files']:
                raise ValueError('unreviewed_bridge_entrypoint')
            effective_arguments.append(str(staged / candidate.name))
        else:
            effective_arguments.append(argument)
    base_prefix = subprocess.check_output([str(python_path), '-c',
                      'import sys; print(sys.base_prefix)'], text=True).strip()
    command = [executable, '--die-with-parent', '--unshare-user', '--unshare-net',
               '--unshare-pid',
               '--cap-drop', 'ALL', '--clearenv', '--proc', '/proc', '--dev', '/dev',
               '--tmpfs', '/tmp']
    readonly = [Path('/usr'), Path('/lib'), Path('/lib64'), Path('/bin'),
                Path('/etc/passwd'), Path('/etc/group'),
                python_path.parent.parent, python_path.resolve().parent.parent,
                Path(base_prefix), upstream_path,
                fixtures_path, staged]
    if python_path.is_symlink():
        # uv's venv symlink may target an interpreter-version alias symlink.
        target = Path(os.readlink(python_path))
        if not target.is_absolute():
            target = python_path.parent / target
        readonly.append(target.absolute().parent.parent)
    # Mount writable parents before their immutable children. A task corpus
    # may be inside the exchange directory and must remain read-only there.
    for path in (profile_path, exchange_path):
        path.mkdir(parents=True, exist_ok=True, mode=0o700)
        command += ['--bind', str(path), str(path)]
    for path in dict.fromkeys(readonly):
        if path.exists():
            command += ['--ro-bind', str(path), str(path)]
    # Path.home can resolve UID metadata without mounting the user's home.
    command += ['--dir', str(Path.home())]
    workspace = profile_path / 'workspace'
    workspace.mkdir(exist_ok=True)
    from workspace_namespace import WorkspaceNamespace
    command += WorkspaceNamespace(workspace, workspace_namespace).mounts()
    environment = dict(PATH=str(python_path.parent) + ':/usr/bin:/bin',
        PYTHONPATH=str(upstream_path) + ':' + str(staged),
        HERMES_HOME=str(profile_path), TERMINAL_CWD=str(workspace),
        TERMINAL_ENV='local', UNBOUND_RESEARCH_BRIDGE_DIRECTORY=str(exchange_path),
        UNBOUND_PARENT_NETWORK_NAMESPACE=os.readlink('/proc/self/ns/net'))
    for key, value in environment.items():
        command += ['--setenv', key, value]
    command += ['--chdir', str(workspace), '--', str(python_path), *effective_arguments]
    command = SandboxCommand(command, receipt)
    verify_sandbox_code(command)
    return command


def assert_network_namespace():
    parent = os.environ.get('UNBOUND_PARENT_NETWORK_NAMESPACE')
    if not parent or os.readlink('/proc/self/ns/net') == parent:
        raise RuntimeError('Missing isolated kernel network namespace')


def write_isolated_config(profile, *, supports_vision=False, model_profile=None):
    if type(supports_vision) is not bool:
        raise ValueError('Invalid isolated vision capability')
    from original_compression_seam import declared_profile
    declared = declared_profile(model_profile)
    profile = Path(profile)
    profile.mkdir(parents=True, exist_ok=True, mode=0o700)
    # JSON is YAML-compatible; upstream reads this through its original loader.
    config = dict(web=dict(
        backend='evaluation_frozen', search_backend='evaluation_frozen',
        extract_backend='evaluation_frozen', keyless_rescue=False,
        keyless_fallback=False), terminal=dict(env='local'),
        compression=dict(enabled=bool(declared)), model=dict(default='gpt-6.1-sol',
        provider='custom', base_url='https://evaluation.invalid/v1', context_length=declared['context_length'] if declared else 256000,
        supports_vision=supports_vision))
    if declared:
        config['auxiliary'] = dict(compression=dict(provider='custom', model='gpt-6.1-sol',
            base_url='https://evaluation.invalid/v1', api_key='evaluation-no-credential',
            api_mode='chat_completions'))
    (profile / 'config.yaml').write_text(json.dumps(config))
    if supports_vision or declared:
        cache = profile / 'models_dev_cache.json'
        cache.write_text(json.dumps({'custom': {'id': 'custom', 'name': 'Own-model offline fixture',
            'models': {'gpt-6.1-sol': {'id': 'gpt-6.1-sol',
                'modalities': {'input': ['text', 'image'] if supports_vision else ['text'], 'output': ['text']},
                **({'limit': {'context': declared['context_length'], 'output': declared['max_output_tokens']}} if declared else {}),
                'cost': {}}}}}))
        cache.chmod(0o600)
