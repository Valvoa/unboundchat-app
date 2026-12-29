# SPDX-License-Identifier: MIT
"""Invoke the unmodified stock enroll subcommand without unrelated CLI plugins."""
import argparse
from pathlib import Path
import os
import sys

# Reuse the existing policy before importing stock Hermes. All writes and network
# operations are confined to this disposable world and loopback.
original = sys.argv[:]
sys.argv = [original[0], os.environ['CROSS_STACK_ROOT']]
import stock  # noqa: E402,F401
sys.argv = original

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--profile', choices=['default'], required=True)
    parser.add_argument('gateway', choices=['gateway'])
    parser.add_argument('command', choices=['enroll'])
    parser.add_argument('--connector-url', required=True)
    parser.add_argument('--gateway-id', required=True)
    args = parser.parse_args()
    # This is exactly the callback selected by stock's gateway/enroll parser.
    from hermes_cli.gateway_enroll import cmd_gateway_enroll
    cmd_gateway_enroll(args)
    Path(os.environ['CROSS_STACK_ROOT'], 'enroll-ok').write_text('ready')
