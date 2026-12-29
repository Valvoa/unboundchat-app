# SPDX-License-Identifier: MIT
"""Offline cache/reboot probe. Uses the host cloud-init, never provider APIs."""
import json
from pathlib import Path
import pickle
import subprocess
import sys

import yaml
from cloudinit import helpers, sources, version
from cloudinit.settings import PER_INSTANCE
from cloudinit.sources.DataSourceConfigDrive import DataSourceConfigDrive
from cloudinit.sources.DataSourceDigitalOcean import DataSourceDigitalOcean
from cloudinit.sources.DataSourceHetzner import DataSourceHetzner

root, rendered, provider, outcome = sys.argv[1:]
root = Path(root).resolve()
raw = Path(rendered).read_text()
config = yaml.safe_load(raw)
files = {entry['path']: entry['content'] for entry in config['write_files']}
helper = '/usr/local/sbin/unbound-cloud-init-cleanup'
assert config['runcmd'] == [['python3', helper, '/usr/local/sbin/unbound-bootstrap']]
script = files[helper]
for prefix in ['/var/lib/cloud', '/run/cloud-init', '/home/unbound']:
    script = script.replace(prefix, str(root) + prefix)
cleanup = root / 'cleanup.py'
cleanup.write_text(script)
boot_name = '/home/unbound/.local/share/unbound-connector/boot-pair.json'
boot = root / boot_name.lstrip('/')
boot.parent.mkdir(parents=True)
boot.write_text(files[boot_name])
input_data = json.loads(boot.read_text())
secrets = [input_data['secret'], input_data['candidate_token']]
cloud = root / 'var/lib/cloud'
instance = cloud / 'instances/test-instance'
instance.mkdir(parents=True)
(cloud / 'instance').symlink_to('instances/test-instance')
run = root / 'run/cloud-init'
run.mkdir(parents=True)
paths = helpers.Paths({'cloud_dir': str(cloud), 'run_dir': str(run)})
cls = {'hetzner': DataSourceHetzner, 'digitalOcean': DataSourceDigitalOcean,
       'configDrive': DataSourceConfigDrive}[provider]
ds = cls({}, None, paths)
ds.metadata = {'instance-id': 'test-instance', 'network': {'safe': True}}
ds.userdata_raw = raw
if provider == 'digitalOcean':
    ds.metadata_full = {'user_data': raw, 'droplet_id': 'test-instance'}
processed = str(ds.get_userdata())
assert all(s in processed for s in secrets)
assert sources.pkl_store(ds, str(instance / 'obj.pkl'))
for name, data in [('user-data.txt', raw), ('user-data.txt.i', processed),
                   ('cloud-config.txt', raw)]:
    (instance / name).write_text(data)
(run / 'nested').mkdir()
for name in ['combined-cloud-config.json', 'instance-data-sensitive.json', 'nested/merged.json']:
    (run / name).write_text(json.dumps({'merged_cfg': config}))
# The sentinel and ID files are the reboot boundary: removing them is forbidden.
semaphore = instance / 'sem/config_scripts_user'
semaphore.parent.mkdir()
semaphore.write_text('once-per-instance')
write_files_semaphore = instance / 'sem/config_write_files'
write_files_semaphore.write_text('once-per-instance')
(instance / 'boot-finished').write_text('finished')
(cloud / 'data').mkdir()
(cloud / 'data/instance-id').write_text('test-instance')
protected = {p: p.read_bytes() for p in [semaphore, write_files_semaphore, instance / 'boot-finished', cloud / 'data/instance-id']}
for name in ['obj.pkl', 'user-data.txt', 'user-data.txt.i', 'cloud-config.txt']:
    assert all(s.encode() in (instance / name).read_bytes() for s in secrets)
original_stat = {p: (p.stat().st_size, p.stat().st_mode) for p in instance.rglob('*') if p.is_file()}
# A child models the installer/connector and a late cloud-init cache write.
child = root / 'installer.py'
child.write_text('import pathlib,sys\n'
                 'boot=pathlib.Path(sys.argv[1])\n'
                 'pathlib.Path(sys.argv[2]).write_text(boot.read_text())\n'
                 'if sys.argv[3] == "ok": boot.unlink()\n'
                 'sys.exit(0 if sys.argv[3] == "ok" else 42)\n')
if outcome == 'scrub_failed':
    (instance / 'user-data.txt').chmod(0)
result = subprocess.run([sys.executable, str(cleanup), sys.executable, str(child),
                         str(boot), str(run / 'late.json'), outcome],
                        capture_output=True, text=True)
if outcome == 'scrub_failed':
    (instance / 'user-data.txt').chmod(0o600)
    assert result.returncode == 70
    assert not (run / 'late.json').exists()
    assert not boot.exists()
    assert 'cloud_init_scrub.failed' in result.stdout
    assert 'cloud_init_scrub_failed' in result.stdout
    assert 'error_type' in result.stdout
    assert all(s not in result.stdout + result.stderr for s in secrets)
    print('cloud-init ' + version.version_string() + ': ' + provider + ' scrub failure logged; installer blocked')
    sys.exit(0)
assert result.returncode == (0 if outcome == 'ok' else 42), result.stdout
assert not boot.exists()
assert all(s not in result.stdout + result.stderr for s in secrets)
assert 'cloud_init_scrub.started' in result.stdout
assert result.stdout.count('cloud_init_scrub.ok') == 2
for tree in [cloud, run]:
    for path in tree.rglob('*'):
        if path.is_file():
            assert all(s.encode() not in path.read_bytes() for s in secrets), path.name
restored = sources.pkl_load(str(instance / 'obj.pkl'))
assert restored is not None
assert restored.get_instance_id() == 'test-instance'
assert restored.metadata['network'] == {'safe': True}
assert all(s not in str(restored.get_userdata()) for s in secrets)
if provider == 'digitalOcean':
    assert all(s not in restored.metadata_full['user_data'] for s in secrets)
assert all(path.read_bytes() == data for path, data in protected.items())
assert (cloud / 'instance').resolve() == instance
assert all((path.stat().st_size, path.stat().st_mode) == data for path, data in original_stat.items())
# Exercise the real once-per-instance runner, rather than merely checking files.
reboot_paths = helpers.Paths({'cloud_dir': str(cloud), 'run_dir': str(run)}, restored)
def forbidden_replay():
    raise AssertionError('replayed once-per-instance work')
for module in ['config-scripts-user', 'config-write-files']:
    ran, _ = helpers.Runners(reboot_paths).run(module, forbidden_replay, [], freq=PER_INSTANCE)
    assert not ran
print('cloud-init ' + version.version_string() + ': ' + provider + ' ' + outcome + ' cache scrub and reboot state passed')
