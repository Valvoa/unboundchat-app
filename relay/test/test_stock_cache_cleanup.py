# SPDX-License-Identifier: MIT
"""Offline stock deletion contracts; no cache preparation or downloads."""
import contextlib
import inspect
import io
import os
from pathlib import Path
import runpy
import signal
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from unittest.mock import patch

SCRIPT = Path(__file__).with_name('run-stock-hermes.sh').resolve()
SNAPSHOT = Path(__file__).with_name('stock-snapshot.py').resolve()

# Source embedded in fake child scripts. It signals the parent only while the parent is still the
# process seen at start (same pid and /proc start time, pid above 1); after an orphaning the
# new parent is the user's service manager and must never be signalled.
SAFE_SIGNAL = """
import os
def proc_start(pid):
    try:
        with open(f'/proc/{pid}/stat') as stat:
            return stat.read().rsplit(')', 1)[1].split()[19]
    except (OSError, IndexError):
        return None
def signal_if_same(pid, started, sig):
    if type(pid) is not int or pid <= 1 or started is None or proc_start(pid) != started:
        return False
    os.kill(pid, sig)
    return True
PARENT = os.getppid()
PARENT_START = proc_start(PARENT)
def signal_parent(sig):
    return os.getppid() == PARENT and signal_if_same(PARENT, PARENT_START, sig)
"""


def writable(root):
    if root.is_symlink():
        return
    for directory, directories, files in os.walk(root, followlinks=False):
        for path in [Path(directory), *(Path(directory) / n for n in directories + files)]:
            if not path.is_symlink():
                path.chmod(stat.S_IMODE(path.stat().st_mode) | stat.S_IWUSR)


def readonly(root):
    for path in [*root.rglob('*'), root]:
        if not path.is_symlink():
            path.chmod(stat.S_IMODE(path.stat().st_mode) & ~0o222)


class StockCacheCleanupTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.addCleanup(writable, self.root)
        self.outside = self.root / 'outside'
        self.outside.mkdir()
        self.marker = self.outside / 'untouched'
        self.marker.write_text('foreign data')
        self.marker.chmod(0o444)
        self.outside.chmod(0o555)

    def tree(self, root):
        nested = root / 'nested'
        nested.mkdir(parents=True)
        (nested / '.mailmap').write_text('snapshot')
        (nested / 'external-directory').symlink_to(self.outside, target_is_directory=True)
        (nested / 'external-file').symlink_to(self.marker)
        (nested / 'dangling').symlink_to(self.root / 'missing')
        readonly(root)
        self.assertEqual(root.stat().st_mode & 0o222, 0)
        self.assertEqual(nested.stat().st_mode & 0o222, 0)
        self.assertEqual((nested / '.mailmap').stat().st_mode & 0o222, 0)
        return root

    def shell(self, code, **environment):
        inherited = {key: value for key, value in os.environ.items()
                     if not key.startswith(('HERMES_STOCK_', 'UNBOUND_STOCK_',
                                            'UNBOUND_TEST_HERMES'))}
        result = subprocess.run(
            ['bash', '-c', 'set -euo pipefail\nsource "$STOCK_SCRIPT"\n' + code],
            env={**inherited, 'STOCK_SCRIPT': str(SCRIPT), 'TEST_ROOT': str(self.root),
                 **environment}, text=True, capture_output=True, timeout=15)
        return result

    def removed(self, path):
        self.assertFalse(path.exists(), path)
        self.assertEqual(self.marker.read_text(), 'foreign data')
        self.assertEqual(stat.S_IMODE(self.outside.stat().st_mode), 0o555)
        self.assertEqual(stat.S_IMODE(self.marker.stat().st_mode), 0o444)

    def test_latest_prune_keeps_selected_and_ignores_release_symlink(self):
        cache = self.root / 'latest'
        old = self.tree(cache / 'v0.22.5')
        selected = self.tree(cache / 'v0.22.6')
        (cache / 'v0.22.4').symlink_to(self.outside, target_is_directory=True)
        result = self.shell('stock_prune_latest_cache "$TEST_ROOT/latest" v0.22.6')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.removed(old)
        self.assertTrue((selected / 'nested/.mailmap').is_file())
        self.assertEqual(selected.stat().st_mode & 0o222, 0)
        self.assertEqual((selected / 'nested/.mailmap').stat().st_mode & 0o222, 0)
        self.assertTrue((cache / 'v0.22.4').is_symlink())

    def test_owned_run_cleanup_preserves_success_failure_and_cancel_status(self):
        for status in (0, 23, 130, 143):
            with self.subTest(status=status):
                run = self.tree(self.root / f'unboundchat-hermes-stock.{status}')
                result = self.shell('''
stock_tmp_root="$TEST_ROOT"
run_root="$TEST_ROOT/unboundchat-hermes-stock.$STATUS"
stock_retain_failure() { return 0; } # Retention has separate ownership contracts.
set +e
stock_cleanup "$STATUS"
exit "$?"
''', STATUS=str(status))
                self.assertEqual(result.returncode, status, result.stderr)
                self.removed(run)

    def test_main_exit_trap_preserves_contract_status_and_removes_readonly_tree(self):
        for status in (0, 71):
            with self.subTest(status=status):
                result = self.shell('''
TMPDIR="$TEST_ROOT"
stock_use_snapshot() { :; }
stock_prepare_cache() { python_command=(stock_business); }
stock_start_relay() { :; }
stock_wait_ready() { base_url=http://127.0.0.1:1; }
stock_retain_failure() { return 0; } # Independently covered by ownership tests.
stock_business() {
  if [[ "$1" == "$relay_root/test/test_stock_fixture_lifecycle.py" ]]; then
    mkdir -p "$run_root/nested"
    printf 'snapshot' > "$run_root/nested/.mailmap"
    ln -s "$OUTSIDE" "$run_root/nested/external"
    chmod 444 "$run_root/nested/.mailmap"
    chmod 555 "$run_root/nested" "$run_root"
    return "$STATUS"
  fi
}
stock_main
''', STATUS=str(status), OUTSIDE=str(self.outside))
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual(list(self.root.glob('unboundchat-hermes-stock.*')), [])
                self.removed(self.root / 'absent')

    def test_import_smoke_removes_readonly_home_on_success_failure_and_term(self):
        fake = self.root / 'fake-python'
        fake.write_text('#!/usr/bin/env python3\n' + SAFE_SIGNAL + '''import signal, stat
from pathlib import Path
root = Path(os.environ['HOME'])
(root / 'nested').mkdir()
(root / 'nested/file').write_text('snapshot')
(root / 'nested/link').symlink_to(os.environ['OUTSIDE'], target_is_directory=True)
for path in [*root.rglob('*'), root]:
    if not path.is_symlink():
        path.chmod(stat.S_IMODE(path.stat().st_mode) & ~0o222)
if os.environ['STATUS'] in ('130', '143'):
    signal_parent(signal.SIGINT if os.environ['STATUS'] == '130' else signal.SIGTERM)
else:
    raise SystemExit(int(os.environ['STATUS']))
''')
        fake.chmod(0o755)
        for status in (0, 7, 130, 143):
            with self.subTest(status=status):
                result = self.shell('''
run_root="$TEST_ROOT"
hermes_commit=synthetic
source_root="$TEST_ROOT/source"
stock_import_smoke "$TEST_ROOT/fake-python"
''', STATUS=str(status), OUTSIDE=str(self.outside))
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual(list(self.root.glob('import-smoke.*')), [], result.stderr)
                self.removed(self.root / 'absent')

    def test_stale_venv_removed_before_recreation(self):
        venv = self.tree(self.root / 'cache/venv')
        (self.root / 'cache/source/.git').mkdir(parents=True)
        (self.root / 'requirements').write_text('synthetic')
        result = self.shell('''
cache_root="$TEST_ROOT/cache"
source_root="$cache_root/source"
venv_root="$cache_root/venv"
hermes_commit=synthetic
stock_latest_requirements() { echo "$TEST_ROOT/requirements"; }
git() {
  case "$*" in
    *'rev-parse HEAD'*) echo synthetic ;;
    *'diff --quiet'*) return 0 ;;
    *) return 91 ;;
  esac
}
python3.14() { echo synthetic; }
uv() {
  [[ "$1" == venv && ! -e "$venv_root" ]] || return 92
  echo recreation-reached
  return 42 # Stop before any environment creation/install.
}
stock_prepare_cache
''')
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertIn('recreation-reached', result.stdout)
        self.removed(venv)

    def test_publication_rollback_and_shared_remover_preserve_external_links(self):
        snapshot = runpy.run_path(str(SNAPSHOT))
        cache = self.root / 'cache'
        (cache / 'venv').mkdir(parents=True)
        (cache / 'venv/.inputs').write_text('synthetic')
        (cache / 'source').mkdir()
        (cache / 'source/link').symlink_to(self.marker)
        original_rename = Path.rename

        def fail_publication(path, target):
            if path.name.startswith('.pending-'):
                self.assertEqual(path.stat().st_mode & 0o222, 0)
                raise OSError('synthetic_publication_interruption')
            return original_rename(path, target)

        with patch.object(Path, 'rename', fail_publication):
            with self.assertRaisesRegex(OSError, 'synthetic_publication_interruption'):
                snapshot['publish'](cache, 'a' * 40)
        self.assertEqual(list(cache.rglob('.pending-*')), [])
        owned = self.tree(self.root / 'owned')
        self.remover()(owned, self.root)
        self.removed(owned)
        # Missing trees are harmless; a deletion-root symlink must be refused.
        self.remover()(owned, self.root)
        link = self.root / 'root-link'
        link.symlink_to(self.outside, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, 'stock_remove_refused'):
            self.remover()(link, self.root)
        self.assertTrue(link.is_symlink())
        self.removed(self.root / 'absent')


    def remover(self):
        remove = runpy.run_path(str(SNAPSHOT))['remove_tree']
        # Exercise the old behavior in scratch negative controls, not just its
        # obsolete signature. Dangerous targets below have all mutation mocked.
        if len(inspect.signature(remove).parameters) == 1:
            return lambda path, root: remove(path)
        return remove

    def test_dangerous_targets_refuse_before_any_mutation(self):
        home = self.root / 'fake-home'
        home.mkdir()
        owned = self.root / 'owned'
        owned.mkdir()
        link = owned / 'link'
        link.symlink_to(self.outside, target_is_directory=True)
        working = self.root / 'working'
        working.mkdir()
        cases = [('', self.root), ('/', Path('/')), (str(home), self.root),
                 ('.', self.root), (str(owned), owned),
                 (str(self.outside), owned), (str(link), owned),
                 ('relative', owned), (str(working), self.root),
                 (str(owned / 'child'), ''), (str(owned / 'child'), 'relative'),
                 (str(owned / 'child'), link)]
        remove = self.remover()
        with patch.dict(os.environ, {'HOME': str(home)}), contextlib.chdir(working):
            for path, boundary in cases:
                with self.subTest(path=path), contextlib.ExitStack() as stack:
                    mutations = [stack.enter_context(patch.object(os, name))
                                 for name in ('chmod', 'fchmod', 'unlink', 'rmdir')]
                    rmtree = stack.enter_context(patch('shutil.rmtree'))
                    stack.enter_context(patch('os.walk', return_value=[]))
                    with self.assertRaisesRegex(ValueError, 'stock_remove_refused'):
                        remove(path, boundary)
                    for mutation in [*mutations, rmtree]:
                        mutation.assert_not_called()
        self.assertEqual(self.marker.read_text(), 'foreign data')
        self.assertTrue(link.is_symlink())
        self.assertTrue(home.is_dir())

    def test_shell_refuses_empty_target_and_boundary_before_python(self):
        for arguments in ('"" "$TEST_ROOT"', '"$TEST_ROOT/owned" ""'):
            with self.subTest(arguments=arguments):
                result = self.shell('''
python3() { echo unexpected-python >&2; return 91; }
stock_remove_tree ''' + arguments)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn('stock_remove_refused', result.stderr)
                self.assertNotIn('unexpected-python', result.stderr)

    def test_symlinked_ancestor_outside_boundary_refuses(self):
        owned = self.root / 'owned'
        owned.mkdir()
        link = owned / 'ancestor'
        link.symlink_to(self.outside, target_is_directory=True)
        nested = self.outside / 'nested'
        self.outside.chmod(0o755)
        nested.mkdir()
        self.outside.chmod(0o555)
        with self.assertRaisesRegex(ValueError, 'stock_remove_refused'):
            self.remover()(link / 'nested', owned)
        self.assertEqual(self.marker.read_text(), 'foreign data')
        self.assertEqual(stat.S_IMODE(self.outside.stat().st_mode), 0o555)
        self.assertEqual(stat.S_IMODE(self.marker.stat().st_mode), 0o444)

    def test_external_hard_link_keeps_its_mode(self):
        owned = self.root / 'owned'
        owned.mkdir()
        os.link(self.marker, owned / 'twin')
        readonly(owned)
        self.remover()(owned, self.root)
        self.removed(owned)

    def test_swapped_directory_symlink_is_unlinked_without_following(self):
        owned = self.root / 'owned'
        victim = owned / 'victim'
        victim.mkdir(parents=True)
        parked = self.root / 'parked'
        real_stat, real_lstat = os.stat, os.lstat
        swapped = False

        def after_stat(function, path, *args, **kwargs):
            nonlocal swapped
            result = function(path, *args, **kwargs)
            if not swapped and (str(path) == str(victim) or
                                (path == 'victim' and kwargs.get('dir_fd') is not None)):
                swapped = True
                victim.rename(parked)
                victim.symlink_to(self.outside, target_is_directory=True)
            return result

        with patch.object(os, 'stat', side_effect=lambda *a, **kw: after_stat(real_stat, *a, **kw)), \
             patch.object(os, 'lstat', side_effect=lambda *a, **kw: after_stat(real_lstat, *a, **kw)):
            self.remover()(owned, self.root)
        self.assertTrue(swapped, 'replacement boundary was not exercised')
        self.removed(owned)

    def test_open_directory_moved_outside_root_stops_before_next_mutation(self):
        for stage in ('open', 'scan', 'before_rmdir'):
            with self.subTest(stage=stage):
                boundary = self.root / stage
                victim = boundary / 'owned/victim'
                victim.mkdir(parents=True)
                (victim / 'payload').write_text('keep outside')
                readonly(victim)
                escaped = self.root / f'escaped-{stage}'
                remove = self.remover()
                namespace = remove.__globals__
                real_open, real_scandir = os.open, os.scandir
                real_remove_entry = namespace['_remove_entry']
                moved = False
                modes = {}
                mutations = []

                def move_out():
                    nonlocal moved, modes
                    # Moving a readonly directory across parents needs write
                    # permission for its '..' update; the mover restores it.
                    mode = stat.S_IMODE(victim.stat().st_mode)
                    victim.chmod(mode | stat.S_IWUSR)
                    victim.rename(escaped)
                    escaped.chmod(mode)
                    moved = True
                    modes = {p.name: stat.S_IMODE(p.stat().st_mode)
                             for p in [escaped, *escaped.iterdir()]}

                def after_open(path, *args, **kwargs):
                    descriptor = real_open(path, *args, **kwargs)
                    if stage == 'open' and path == 'victim' and not moved:
                        move_out()
                    return descriptor

                def before_scan(descriptor):
                    if (stage == 'scan' and not moved and
                            os.fstat(descriptor).st_ino == victim.stat().st_ino):
                        move_out()
                    return real_scandir(descriptor)

                def after_child(parent_fd, name, *args, **kwargs):
                    result = real_remove_entry(parent_fd, name, *args, **kwargs)
                    if stage == 'before_rmdir' and name == 'payload' and not moved:
                        move_out()
                    return result

                def record_mutation(function, *args, **kwargs):
                    if moved:
                        mutations.append(function.__name__)
                    return function(*args, **kwargs)

                with contextlib.ExitStack() as stack:
                    stack.enter_context(patch.object(os, 'open', side_effect=after_open))
                    stack.enter_context(patch.object(os, 'scandir', side_effect=before_scan))
                    stack.enter_context(patch.dict(namespace, {'_remove_entry': after_child}))
                    for name in ('fchmod', 'chmod', 'unlink', 'rmdir'):
                        function = getattr(os, name)
                        stack.enter_context(patch.object(
                            os, name, side_effect=lambda *a, _fn=function, **kw:
                            record_mutation(_fn, *a, **kw)))
                    diagnostic = io.StringIO()
                    stack.enter_context(contextlib.redirect_stderr(diagnostic))
                    stack.enter_context(patch.object(sys, 'argv', [
                        str(SNAPSHOT), 'remove', str(boundary / 'owned'),
                        '--within', str(boundary)]))
                    with self.assertRaises(SystemExit) as exited:
                        namespace['main']()
                self.assertTrue(moved, 'relocation boundary was not exercised')
                self.assertEqual(mutations, [], 'mutation continued after relocation')
                self.assertEqual(exited.exception.code, 1)
                self.assertEqual(diagnostic.getvalue(), 'stock_remove_failed: '
                                 'stock_remove_refused: directory left containment root\n')
                self.assertEqual(
                    {p.name: stat.S_IMODE(p.stat().st_mode)
                     for p in [escaped, *escaped.iterdir()]}, modes)
                if stage != 'before_rmdir':
                    self.assertEqual((escaped / 'payload').read_text(), 'keep outside')
                self.assertTrue((boundary / 'owned').is_dir())

    def test_smoke_cleanup_failure_preserves_original_status(self):
        for status in (0, 7, 130, 143):
            with self.subTest(status=status):
                result = self.shell('''
run_root="$TEST_ROOT"
hermes_commit=synthetic
source_root="$TEST_ROOT/source"
stock_remove_tree() { return 55; }
smoke_python() { return "$STATUS"; }
stock_import_smoke smoke_python
''', STATUS=str(status))
                self.assertEqual(result.returncode, status or 55, result.stderr)
                self.assertIn('stock_cleanup_failed', result.stderr)

    def test_run_cleanup_failure_preserves_original_status(self):
        for status in (0, 7, 130, 143):
            with self.subTest(status=status):
                result = self.shell('''
stock_tmp_root="$TEST_ROOT"
run_root="$TEST_ROOT/unboundchat-hermes-stock.synthetic"
stock_retain_failure() { return 0; }
stock_remove_tree() { return 55; }
trap 'status=$?; stock_cleanup "$status"; exit "$?"' EXIT
exit "$STATUS"
''', STATUS=str(status))
                self.assertEqual(result.returncode, status or 55, result.stderr)
                self.assertIn('stock_cleanup_failed', result.stderr)

    def test_failed_smoke_mktemp_stops_before_import_or_removal(self):
        for mode in ('set +e', 'set -e', 'conditional'):
            with self.subTest(mode=mode):
                invocation = ('if stock_import_smoke smoke_python; then exit 0; else exit $?; fi'
                              if mode == 'conditional' else mode + '\nstock_import_smoke smoke_python\nexit $?')
                result = self.shell('''
run_root="$TEST_ROOT"
hermes_commit=synthetic
source_root="$TEST_ROOT/source"
mktemp() { return 37; }
stock_remove_tree() { echo unexpected-removal >&2; return 55; }
smoke_python() { echo unexpected-import >&2; return 7; }
''' + invocation)
                self.assertEqual(result.returncode, 37, result.stderr)
                self.assertIn('stock_smoke_mktemp_failed', result.stderr)
                self.assertNotIn('unexpected-', result.stderr)
                self.assertEqual(self.marker.read_text(), 'foreign data')
                self.assertEqual(list(self.root.glob('import-smoke.*')), [])


class SafeSignalTests(unittest.TestCase):
    def load(self):
        space = {}
        exec(SAFE_SIGNAL, space)
        return space

    def test_unsafe_targets_are_never_signalled(self):
        space = self.load()
        own = space['proc_start'](os.getpid())
        with mock.patch.object(os, 'kill') as kill:
            for pid in (0, 1, -1, '', '12abc', None, True, 1.5):
                self.assertFalse(space['signal_if_same'](pid, own, signal.SIGTERM), pid)
            self.assertFalse(space['signal_if_same'](os.getpid(), None, signal.SIGTERM))
            self.assertFalse(space['signal_if_same'](os.getpid(), own + '0', signal.SIGTERM))
        kill.assert_not_called()

    def test_orphaned_child_does_not_signal_its_new_parent(self):
        space = self.load()
        with mock.patch.object(os, 'getppid', return_value=space['PARENT'] + 12345), \
                mock.patch.object(os, 'kill') as kill:
            self.assertFalse(space['signal_parent'](signal.SIGTERM))
        kill.assert_not_called()

    def test_unchanged_parent_is_signalled_once_through_patched_kill(self):
        space = self.load()
        with mock.patch.object(os, 'kill') as kill:
            self.assertTrue(space['signal_parent'](signal.SIGTERM))
        kill.assert_called_once_with(space['PARENT'], signal.SIGTERM)

    def test_own_child_with_matching_start_time_is_killed(self):
        space = self.load()
        child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'],
                                 start_new_session=True)
        try:
            self.assertTrue(space['signal_if_same'](child.pid, space['proc_start'](child.pid),
                                                    signal.SIGKILL))
            self.assertEqual(child.wait(timeout=10), -signal.SIGKILL)
        finally:
            child.kill()
            child.wait()


if __name__ == '__main__':
    unittest.main()
