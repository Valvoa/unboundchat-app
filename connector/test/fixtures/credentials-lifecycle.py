# SPDX-License-Identifier: MIT
# Keep stock auth persistence; replace only gateway/process boundaries.
import os, json, subprocess
from pathlib import Path
from hermes_cli import gateway as lifecycle_gateway, auth as lifecycle_auth
from gateway import status as lifecycle_status
from hermes_cli import main_dashboard as lifecycle_dashboard
lifecycle_dashboard._get_pid_cgroup_path = lambda pid: None
lifecycle_home = Path(os.environ['HERMES_HOME'])
lifecycle_state = lifecycle_home / 'round6-runtime.json'
lifecycle_marker = lifecycle_home / '.unbound-credentials-restart.json'
def lifecycle_read():
    return (lifecycle_status._read_json_file(lifecycle_state) or {}) if lifecycle_state.exists() else {'pid': 101, 'gateway_state': 'running'}
def lifecycle_event(verb):
    with (lifecycle_home / 'round6-events.jsonl').open('a') as stream:
        stream.write(json.dumps({'verb': verb, 'marker': json.loads(lifecycle_marker.read_text()) if lifecycle_marker.exists() else None}) + '\n')
def lifecycle_fault(boundary):
    if os.environ.get('ROUND6_BOUNDARY') != boundary or (lifecycle_home / 'round6-fired').exists(): return
    (lifecycle_home / 'round6-fired').touch()
    if boundary in {'cleanup_failure', 'restart_failure'}: raise OSError('PRIVATE-INJECTED-ERROR')
    os._exit(17)
def lifecycle_service(kind, verb, system):
    lifecycle_event(verb)
    if verb == 'stop':
        lifecycle_fault('before_stop')
        lifecycle_status._write_json_file(lifecycle_state, {})
        lifecycle_fault('after_stop')
    else:
        lifecycle_fault('restart_failure')
        lifecycle_status._write_json_file(lifecycle_state, {'pid': (lifecycle_read().get('pid') or 101) + 101, 'gateway_state': 'running'})
        lifecycle_fault('after_start')
lifecycle_gateway._installed_service_kind = lambda: None if os.environ.get('ROUND6_KIND') == 'manual' else os.environ.get('ROUND6_KIND', 'systemd')
lifecycle_gateway._service_call = lifecycle_service
lifecycle_status.get_running_pid = lambda **kwargs: lifecycle_read().get('pid')
lifecycle_status.read_runtime_status = lifecycle_read
from hermes_cli import gateway_supervised_restart as lifecycle_external
lifecycle_external.gateway_declares_external_supervisor = lambda pid: True
def lifecycle_handback(pid):
    lifecycle_event('external_restart')
    lifecycle_status._write_json_file(lifecycle_state, {'pid': 202, 'gateway_state': 'running'})
lifecycle_external.restart_externally_supervised_gateway = lifecycle_handback
lifecycle_write = lifecycle_auth.write_credential_pool
def lifecycle_pool_write(*args, **kwargs):
    # Credential additions also persist through this stock function. Inject and
    # record deletion boundaries only when cleanup supplies explicit removals.
    deleting = bool(kwargs.get('removed_ids'))
    if deleting:
        lifecycle_event('cleanup')
        lifecycle_fault('cleanup_failure')
    result = lifecycle_write(*args, **kwargs)
    if deleting: lifecycle_fault('after_cleanup')
    return result
lifecycle_auth.write_credential_pool = lifecycle_pool_write
lifecycle_unlink = Path.unlink
def lifecycle_remove(self, *args, **kwargs):
    if self == lifecycle_marker: lifecycle_fault('before_clear')
    return lifecycle_unlink(self, *args, **kwargs)
Path.unlink = lifecycle_remove
# Detached helpers use exactly these boundary doubles with the stock modules.
lifecycle_popen = subprocess.Popen
# Stock imports annotate fields with subprocess.Popen | None. Keep a type here:
# Python before 3.14 evaluates those annotations during import.
class LifecyclePopen(lifecycle_popen):
    def __new__(cls, argv, *args, **kwargs):
        if argv[-2:] == ['gateway', 'restart']:
            import io
            from types import SimpleNamespace
            lifecycle_service('manual', 'start', False)
            return SimpleNamespace(stdout=io.BytesIO(), wait=lambda: 0)
        return super().__new__(cls)
    def __init__(self, argv, *args, **kwargs):
        if '-c' in argv:
            argv = list(argv)
            index = argv.index('-c') + 1
            argv[index] = Path(os.environ['ROUND6_FIXTURE']).read_text() + '\n' + argv[index]
        super().__init__(argv, *args, **kwargs)
subprocess.Popen = LifecyclePopen

lifecycle_run = subprocess.run
def lifecycle_command(argv, *args, **kwargs):
    if argv[-2:] == ['gateway', 'stop']:
        from types import SimpleNamespace
        if not lifecycle_read().get('pid'): return SimpleNamespace(returncode=1)
        lifecycle_service('manual', 'stop', False)
        return SimpleNamespace(returncode=0)
    return lifecycle_run(argv, *args, **kwargs)
subprocess.run = lifecycle_command
