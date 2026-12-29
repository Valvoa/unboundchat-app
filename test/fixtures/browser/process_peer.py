# SPDX-License-Identifier: MIT
# Synthetic private-pipe peer for Linux transport lifecycle tests.
import json
import os
import sys
import time
import uuid

# Exercise the real parent admission: no mocked ownership receipt or launch
# bypass. The kernel-defined zero enrolls this exact writing process.
token = os.environ['UNBOUND_BROWSER_OWNER']
cgroup = os.environ['UNBOUND_BROWSER_CGROUP']
cgfd = os.open(cgroup, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
cgstat = os.fstat(cgfd)
assert str(cgstat.st_dev) == os.environ['UNBOUND_BROWSER_CGROUP_DEV']
assert str(cgstat.st_ino) == os.environ['UNBOUND_BROWSER_CGROUP_INO']
control = os.open('cgroup.procs', os.O_WRONLY | os.O_NOFOLLOW, dir_fd=cgfd)
try:
    assert os.write(control, b'0') == 1
finally:
    os.close(control)
with open('/proc/self/cgroup') as membership:
    assert membership.read().strip() == '0::' + cgroup[len('/sys/fs/cgroup'):]
print(json.dumps({'event': 'owner_ready', 'token': token, 'pid': os.getpid(),
                  'cgroupDev': str(cgstat.st_dev), 'cgroupIno': str(cgstat.st_ino)}), flush=True)
ack = json.loads(sys.stdin.readline())
assert set(ack) == {'ownerAck', 'stage', 'stageDev', 'stageIno'}
assert ack['ownerAck'] == token
stage = ack['stage']
stagefd = os.open(stage, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
ststat = os.fstat(stagefd)
assert str(ststat.st_dev) == ack['stageDev'] and str(ststat.st_ino) == ack['stageIno']
print(json.dumps({'event': 'owner_stage_ready', 'token': token, 'pid': os.getpid(),
                  'stageDev': str(ststat.st_dev), 'stageIno': str(ststat.st_ino)}), flush=True)

for line in sys.stdin:
    command = json.loads(line)
    if 'authorization' in command:
        print(json.dumps({'id': pending, 'result': command['allow']}), flush=True)
        continue
    ident = command['id']
    method = command['method']
    if method == 'close':
        print(json.dumps({'id': ident, 'result': {'closed': True}}), flush=True)
        break
    elif method == 'pid':
        result = os.getpid()
    elif method == 'exit_abruptly':
        os._exit(86)
    elif method == 'ownership':
        result = {'cgroup': cgroup, 'stage': stage}
    elif method == 'escaped_writer':
        reader, writer = os.pipe()
        path = os.path.join(stage, str(uuid.uuid4()))
        first = os.fork()
        if first == 0:
            os.close(reader)
            os.setsid()
            second = os.fork()
            if second != 0:
                os.write(writer, str(second).encode())
                os._exit(0)
            os.close(writer)
            # No inherited protocol pipe keeps the owned helper alive.
            for descriptor in (0, 1, 2):
                os.close(descriptor)
            descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            while True:
                os.write(descriptor, b'x')
                time.sleep(.01)
        os.close(writer)
        escaped_pid = int(os.read(reader, 32))
        os.close(reader)
        os.waitpid(first, 0)
        deadline = time.monotonic() + 3
        while not os.path.exists(path):
            assert time.monotonic() < deadline
            time.sleep(.01)
        result = {'pid': escaped_pid, 'path': path}
    elif method == 'authorize':
        pending = ident
        print(json.dumps({'event': 'authorize', 'requestId': 'request-1',
                          'url': 'https://public.example/', 'navigation': True}), flush=True)
        continue
    elif method == 'remote_error':
        print(json.dumps({'id': ident, 'error': {'code': 'synthetic-secret', 'reason': 'synthetic-secret'}}), flush=True)
        continue
    elif method == 'stderr':
        print('synthetic-secret', file=sys.stderr, flush=True)
        result = True
    elif method == 'malformed':
        print('{not-json', flush=True)
        continue
    elif method == 'oversized':
        sys.stdout.write('x' * (12 * 1024 * 1024 + 1))
        sys.stdout.flush()
        continue
    elif method == 'wait':
        time.sleep(60)
        continue
    else:
        result = command['params']
    print(json.dumps({'id': ident, 'result': result}), flush=True)
