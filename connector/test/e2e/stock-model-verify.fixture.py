# SPDX-License-Identifier: MIT
"""Network guard for the stock verification helper; loopback doubles only."""
import os
import sys
from pathlib import Path


def local_only(event, args):
    if event == 'socket.connect':
        address = args[1]
        if not isinstance(address, tuple) or address[0] not in ('127.0.0.1', '::1'):
            raise AssertionError('external_socket_refused')
    if event == 'socket.getaddrinfo' and args[0] not in ('127.0.0.1', '::1', 'localhost'):
        raise AssertionError('external_dns_refused')
    if event == 'subprocess.Popen' and Path(os.fsdecode(args[0])).name in {'git', 'bd', 'pip', 'pip3', 'uv', 'curl', 'wget'}:
        raise FileNotFoundError('unapproved_child_command_refused')


sys.addaudithook(local_only)

# Select each stock transport branch while retaining actual stock routing/probe
# code and the loopback endpoint. Production has no such mode override.
from hermes_cli import runtime_provider
resolve = runtime_provider.resolve_runtime_provider
def resolve_test_mode(*args, **kwargs):
    runtime = resolve(*args, **kwargs)
    if os.environ.get('UNBOUND_TEST_VERIFY_MODE'):
        runtime['api_mode'] = os.environ['UNBOUND_TEST_VERIFY_MODE']
    return runtime
runtime_provider.resolve_runtime_provider = resolve_test_mode
