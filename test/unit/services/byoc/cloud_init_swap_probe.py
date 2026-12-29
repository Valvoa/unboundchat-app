# SPDX-License-Identifier: MIT
"""Execute the rendered swap stage with all host mutations replaced locally."""
import json
import os
from pathlib import Path
import subprocess
import sys

import yaml


config = yaml.safe_load(Path(sys.argv[1]).read_text())
script = next(f['content'] for f in config['write_files']
              if f['path'] == '/usr/local/sbin/unbound-bootstrap')
assert script.index('stage=swap') < script.index('/home/unbound/install-hermes.sh')
assert script.index('stage=install', script.index('stage=swap')) < script.index('curl ')
trap = script[script.index('finish() {'):script.index('# The outer cleanup owner')]
swap = script[script.index('stage=swap'):script.index('stage=install', script.index('stage=swap'))]

mock_program = r'''#!/usr/bin/python3
import json, os, pathlib, subprocess, sys
root = pathlib.Path(os.environ['SWAP_PROBE_ROOT'])
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
step = name
if name == 'swapon': step += '_show' if args == ['--show=NAME', '--noheadings'] else '_enable'
if name == 'awk' and args[-1].endswith('/proc/meminfo'): step = 'ram_read'
if name == 'awk' and args[-1].endswith('/etc/fstab'): step = 'fstab_read'
with (root / 'trace').open('a') as writer:
    writer.write(json.dumps({'step': step, 'args': args}) + '\n')
if step == os.environ['SWAP_PROBE_FAIL']: sys.exit(42)
if name == 'swapon':
    if step == 'swapon_show':
        if (root / 'active').exists(): print('/existing-swap')
    else:
        assert args == [str(root / 'swapfile')]
        assert (root / 'swapfile').stat().st_mode & 0o777 == 0o600
        (root / 'active').touch()
elif name == 'df':
    assert args == ['-Pk', '/']
    print('Filesystem 1024-blocks Used Available Capacity Mounted on')
    print('disk 40000000 0 ' + os.environ['SWAP_PROBE_FREE_KB'] + ' 0% /')
elif name == 'fallocate':
    assert args == ['-l', os.environ['SWAP_PROBE_SIZE'] + 'M', str(root / 'swapfile')]
    (root / 'swapfile').write_text('allocated')
    if os.environ['SWAP_PROBE_FALLBACK'] == '1': sys.exit(42)
elif name == 'dd':
    assert args == ['if=/dev/zero', 'of=' + str(root / 'swapfile'), 'bs=1M',
                    'count=' + os.environ['SWAP_PROBE_SIZE'], 'status=none']
    (root / 'swapfile').write_text('allocated')
elif name == 'chmod':
    assert args == ['600', str(root / 'swapfile')]
    (root / 'swapfile').chmod(0o600)
elif name == 'mkswap':
    assert args == [str(root / 'swapfile')]
    assert (root / 'swapfile').stat().st_mode & 0o777 == 0o600
elif name == 'sysctl':
    assert args == ['-p', str(root / 'etc/sysctl.d/99-unbound-swap.conf')]
    assert pathlib.Path(args[1]).read_text() == 'vm.swappiness=10\n'
elif name == 'awk':
    sys.exit(subprocess.call(['/usr/bin/awk'] + args))
else: raise AssertionError(name)
'''


def probe(name, *, ram=2097152, free=8388608, active=False, fallback=False,
          fail='', size=4096, existing_entry=False, invalid_file=False):
    root = Path(sys.argv[2]) / name
    root.mkdir()
    for path in ['bin', 'proc', 'etc/sysctl.d', 'var/lib/unbound',
                 'home/unbound/.local/share/unbound-connector']:
        (root / path).mkdir(parents=True, exist_ok=True)
    (root / 'proc/meminfo').write_text(f'MemTotal: {ram} kB\n')
    fstab = root / 'etc/fstab'
    entry = str(root / 'swapfile') + ' none swap sw 0 0\n'
    fstab.write_text('# existing mounts\n' + (entry if existing_entry else ''))
    boot = root / 'home/unbound/.local/share/unbound-connector/boot-pair.json'
    boot.write_text('{}')
    if active:
        (root / 'active').touch()
    if invalid_file:
        (root / 'swapfile').symlink_to(root / 'must-not-write')
    for command in ['swapon', 'df', 'awk', 'fallocate', 'dd', 'chmod', 'mkswap', 'sysctl']:
        binary = root / 'bin' / command
        binary.write_text(mock_program)
        binary.chmod(0o755)
    body = trap + swap + 'stage=install\nprintf "%s\\n" "$stage" > next-stage\n'
    for prefix in ['/var/lib/unbound', '/home/unbound', '/swapfile',
                   '/proc/meminfo', '/etc/fstab', '/etc/sysctl.d']:
        body = body.replace(prefix, str(root) + prefix)
    env = dict(os.environ, PATH=str(root / 'bin') + ':/usr/bin:/bin',
               SWAP_PROBE_ROOT=str(root), SWAP_PROBE_FAIL=fail,
               SWAP_PROBE_FREE_KB=str(free), SWAP_PROBE_SIZE=str(size),
               SWAP_PROBE_FALLBACK='1' if fallback else '0')
    result = subprocess.run(['bash', '-c', 'set -euo pipefail\numask 077\n' + body],
                            cwd=root, env=env, capture_output=True, text=True)
    events = [json.loads(line) for line in result.stdout.splitlines()]
    steps = [json.loads(line)['step'] for line in (root / 'trace').read_text().splitlines()]
    assert events[1] == {'event': 'byoc.swap.started'}, events
    if fail or invalid_file or ram == 0:
        assert result.returncode != 0, result.stderr
        assert events[-1]['event'] == 'byoc.bootstrap.failed', events
        assert events[-1]['stage'] == 'swap', events
        assert events[-1]['error_type'] == 'ProcessExit'
        assert events[-1]['error_code'] == 'byoc_bootstrap_failed'
        assert not boot.exists()
        assert json.loads((root / 'var/lib/unbound/status.json').read_text()) == {'phase': 'failed'}
        assert not (root / 'next-stage').exists()
    else:
        assert result.returncode == 0, result.stderr
        assert (root / 'next-stage').read_text() == 'install\n'
        if active or free < 8388608:
            assert events[-1]['event'] == 'byoc.swap.skipped'
            assert events[-1]['reason'] == ('already_active' if active else 'low_disk')
            assert 'fallocate' not in steps
            assert not (root / 'etc/sysctl.d/99-unbound-swap.conf').exists()
            if active:
                assert steps == ['swapon_show']
            else:
                assert events[-1]['free_mb'] == free // 1024
        else:
            assert events[-1] == {'event': 'byoc.swap.ok', 'size_mb': size}, events
            assert steps.index('chmod') < steps.index('mkswap') < steps.index('swapon_enable')
            assert fstab.read_text().count(entry) == 1
            assert (root / 'etc/sysctl.d/99-unbound-swap.conf').read_text() == 'vm.swappiness=10\n'
            if fallback:
                assert steps.index('fallocate') < steps.index('dd') < steps.index('chmod')
                assert events[-2]['event'] == 'byoc.swap.degraded'
                assert events[-2]['error_code'] == 'byoc_swap_fallocate_failed'
            else:
                assert 'dd' not in steps
            # A second run sees active swap and must leave persistence untouched.
            before = fstab.read_text()
            rerun = subprocess.run(['bash', '-c', 'set -euo pipefail\n' + body],
                                   cwd=root, env=env, capture_output=True, text=True)
            assert rerun.returncode == 0, rerun.stderr
            assert json.loads(rerun.stdout.splitlines()[-1]) == {
                'event': 'byoc.swap.skipped', 'reason': 'already_active'}
            assert fstab.read_text() == before


probe('two-gib')
probe('four-gib', ram=4194304)
probe('above-four-gib', ram=4194305, size=2048)
probe('already-active', active=True, free=0)
probe('low-disk', free=8388607)
probe('fallback', fallback=True)
probe('existing-entry', existing_entry=True)
probe('symlink-refused', invalid_file=True)
probe('invalid-memory', ram=0)
for step in ['swapon_show', 'df', 'ram_read', 'fstab_read', 'chmod',
             'mkswap', 'swapon_enable', 'sysctl', 'dd']:
    probe('failed-' + step, fail=step, fallback=step == 'dd')
print('18 swap scenarios passed')
