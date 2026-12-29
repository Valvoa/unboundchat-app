# SPDX-License-Identifier: MIT
"""Offline unit parser and boot-tail probe; never talks to the host manager."""
import json
import os
import shlex
from pathlib import Path
import subprocess
import sys
import tempfile

import yaml


def verify_units(config, root):
    units = [entry for entry in config['write_files']
             if '/systemd/' in entry['path']]
    assert units, 'No systemd units found'
    # The root models a server with the two known executables installed. No
    # downloaded binary is run and the runner's own services are never loaded.
    for binary in ['usr/local/bin/unbound-connector', 'usr/bin/test']:
        path = root / binary
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('#!/bin/sh\nexit 0\n')
        path.chmod(0o755)
    targets = root / 'etc/systemd/system'
    targets.mkdir(parents=True, exist_ok=True)
    (targets / 'sysinit.target').write_text('[Unit]\nDescription=Offline sysinit\n')
    for entry in units:
        path = root / entry['path'].lstrip('/')
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(entry['content'])
        args = ['systemd-analyze', 'verify', '--man=no', '--root=' + str(root)]
        if '/systemd/user/' in entry['path']:
            args.append('--user')
        args.append(entry['path'])
        result = subprocess.run(args, capture_output=True, text=True)
        print('systemd-analyze verify: ' + entry['path'], flush=True)
        print(result.stdout, end='', flush=True)
        print(result.stderr, end='', flush=True)
        assert result.returncode == 0, result.returncode
        print('systemd-analyze verify: exit 0', flush=True)


def boot_tail(config, root, profile, fail_step):
    files = {entry['path']: entry['content'] for entry in config['write_files']}
    script = files['/usr/local/sbin/unbound-bootstrap']
    # Run the actual setup tail and EXIT owner, with local commands replacing
    # root/systemd operations. Download/install and network are outside this probe.
    trap = script[script.index('finish() {'):script.index('# The outer cleanup owner')]
    tail = script[script.index('stage=profile_create'):]
    for prefix in ['/home/unbound', '/var/lib/unbound', '/etc/unbound-connector-session.env']:
        trap = trap.replace(prefix, str(root) + prefix)
        tail = tail.replace(prefix, str(root) + prefix)
    (root / 'var/lib/unbound').mkdir(parents=True)
    (root / 'etc').mkdir()
    boot = root / 'home/unbound/.local/share/unbound-connector/boot-pair.json'
    boot.parent.mkdir(parents=True)
    boot.write_text('{}')
    mock = root / 'bin'
    mock.mkdir()
    program = '''#!/usr/bin/python3
import json, os, pathlib, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
step = name
if name == 'systemctl': step += '_' + args[0]
if name == 'timeout':
    step = 'gateway_enrollment'
    assert args[:7] == ['30s', 'runuser', '-u', 'unbound', '--', 'env', 'HOME=' + os.environ['PROBE_ROOT'] + '/home/unbound']
    assert args[7:9] == ['sh', '-c']
    assert args[9] == 'until grep -qs \"^GATEWAY_RELAY_SECRET=.\" \"$1\" && grep -qs \"^GATEWAY_RELAY_URL=.\" \"$1\"; do sleep 1; done'
    home = os.environ['PROBE_ROOT'] + '/home/unbound/.hermes'
    if os.environ['PROBE_PROFILE'] != 'default': home += '/profiles/' + os.environ['PROBE_PROFILE']
    assert args[10:] == ['sh', home + '/.env']
if name == 'runuser':
    assert args[:3] == ['-u', 'unbound', '--']
    assert args[3:5] == ['env', 'HOME=' + os.environ['PROBE_ROOT'] + '/home/unbound']
    assert sys.stdin.read() == '', 'Hermes must not prompt'
    if 'config' in args:
        step = 'gateway_configure'
        assert args[6:] == ['--profile', os.environ['PROBE_PROFILE'], 'config', 'set', 'gateway.standalone', 'true']
        pathlib.Path(os.environ['PROBE_ROOT'], 'standalone').touch()
    elif 'gateway' in args:
        assert os.environ['PROBE_PROFILE'] == 'default' or pathlib.Path(os.environ['PROBE_ROOT'], 'standalone').exists(), 'stock Hermes refuses a new named gateway without standalone config (78)'

        step = 'gateway_install'
        assert args[5:7] == ['XDG_RUNTIME_DIR=/run/user/1234', 'DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1234/bus']
        assert args[8:] == ['--profile', os.environ['PROBE_PROFILE'], 'gateway', 'install', '--start-on-login', '--start-now']
    else:
        step = 'profile_create'
        assert args[6:] == ['profile', 'create', os.environ['PROBE_PROFILE'], '--no-alias']
with open(os.environ['PROBE_TRACE'], 'a') as writer:
    writer.write(json.dumps({'step': step, 'args': args}) + '\\n')
if step == 'gateway_enrollment' and os.environ['PROBE_FAIL'] == 'gateway_enrollment_timeout': sys.exit(124)
if step == os.environ['PROBE_FAIL']: sys.exit(42)
if name == 'id':
    assert args == ['-u', 'unbound']
    print('1234')
elif name == 'loginctl': assert args == ['enable-linger', 'unbound']
elif name == 'install': pathlib.Path(args[-1]).mkdir(parents=True)
elif name == 'systemctl':
    assert args in [['start', 'user@1234.service'], ['daemon-reload'], ['enable', '--now', 'unbound-connector.service', 'unbound-connector-update.timer']]
'''
    for name in ['runuser', 'id', 'loginctl', 'systemctl', 'install', 'timeout']:
        path = mock / name
        path.write_text(program)
        path.chmod(0o755)
    trace = root / 'trace.jsonl'
    env = dict(os.environ, PATH=str(mock) + ':/usr/bin:/bin',
               PROBE_ROOT=str(root), PROBE_PROFILE=profile,
               PROBE_TRACE=str(trace), PROBE_FAIL=fail_step)
    result = subprocess.run(['bash', '-c', 'set -euo pipefail\n'
                             + 'profile=' + profile + '\nstage=install\n'
                             + trap + tail], env=env, capture_output=True, text=True)
    status = json.loads((root / 'var/lib/unbound/status.json').read_text())
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert events[0]['event'] == 'byoc.bootstrap.started', result.stdout
    steps = [json.loads(line)['step'] for line in trace.read_text().splitlines()]
    expected = ([] if profile == 'default' else ['profile_create', 'gateway_configure']) + [
        'install', 'id', 'loginctl', 'systemctl_start',
        'systemctl_daemon-reload', 'systemctl_enable', 'gateway_enrollment',
        'gateway_install']
    if fail_step:
        timed_out = fail_step == 'gateway_enrollment_timeout'
        assert result.returncode == (124 if timed_out else 42), result.stderr
        assert status == {'phase': 'unknown' if timed_out else 'failed'}
        assert not boot.exists()
        failed_command = 'gateway_enrollment' if timed_out else fail_step
        assert steps == expected[:expected.index(failed_command) + 1], steps
        event = events[-1]
        assert event['event'] == ('byoc.bootstrap.timedOut' if timed_out else 'byoc.bootstrap.failed')
        assert event['error_type'] == ('Timeout' if timed_out else 'ProcessExit')
        assert event['error_code'] == ('byoc_gateway_enrollment_timed_out' if timed_out else 'byoc_bootstrap_failed')
        stages = {'profile_create': 'profile_create', 'gateway_configure': 'gateway_configure',
                  'gateway_enrollment': 'gateway_enrollment',
                  'gateway_enrollment_timeout': 'gateway_enrollment',
                  'install': 'shared_auth_home',
                  'id': 'user_id', 'loginctl': 'linger',
                  'systemctl_start': 'user_manager', 'gateway_install': 'gateway_install',
                  'systemctl_daemon-reload': 'connector_reload',
                  'systemctl_enable': 'connector_start'}
        assert event['stage'] == stages[fail_step], event
        if not timed_out: assert event['exit_code'] == 42
        assert event['elapsed_ms'] >= 0
    else:
        assert result.returncode == 0, result.stderr
        assert status == {'phase': 'started'}
        assert events[-1]['event'] == 'byoc.bootstrap.ok'
        assert steps == expected, steps
        assert (root / 'etc/unbound-connector-session.env').read_text() == (
            'XDG_RUNTIME_DIR=/run/user/1234\n'
            'DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1234/bus\n')
    print('boot tail: ' + profile + ' ' + (fail_step or 'ok') + ' passed')


def enrollment_readiness(config, root, outcome):
    script = next(f['content'] for f in config['write_files']
                  if f['path'] == '/usr/local/sbin/unbound-bootstrap')
    command = next(line.strip() for line in script.splitlines()
                   if line.strip().startswith('timeout 30s runuser'))
    command = command.replace('timeout 30s runuser -u unbound -- env HOME=/home/unbound',
                              'timeout 0.2s env HOME=' + shlex.quote(str(root)))
    env_file = root / '.env'
    fields = []
    if outcome != 'missing_secret': fields.append("GATEWAY_RELAY_SECRET='fixture-only'")
    if outcome != 'missing_url': fields.append("GATEWAY_RELAY_URL='http://127.0.0.1:8787'")
    env_file.write_text('\n'.join(fields) + '\n')
    result = subprocess.run(['bash', '-c', 'hermes_env=' + shlex.quote(str(env_file))
                             + '\n' + command], capture_output=True, text=True)
    assert result.returncode == (0 if outcome == 'ready' else 124), result.stderr
    assert not result.stdout and not result.stderr, 'Never print enrollment credentials'
    print('enrollment readiness: ' + outcome + ' passed')


if __name__ == '__main__':
    config = yaml.safe_load(Path(sys.argv[1]).read_text())
    with tempfile.TemporaryDirectory(prefix='byoc-systemd-', dir='build') as temp:
        root = Path(temp).resolve()
        if len(sys.argv) == 2:
            verify_units(config, root)
        elif sys.argv[2] == 'enrollment':
            enrollment_readiness(config, root, sys.argv[3])
        else:
            boot_tail(config, root, sys.argv[2], sys.argv[3])
