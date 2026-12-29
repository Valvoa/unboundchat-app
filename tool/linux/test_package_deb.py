# SPDX-License-Identifier: MIT
"""Regression checks for release-package input validation."""
import io
import os
from pathlib import Path
import shutil
import subprocess
import struct
import sys
import tarfile
import tempfile
import unittest
from unittest import mock

import package_deb

from package_deb import package

PROFILE = '/etc/apparmor.d/unboundchat-browser'
PARSER_DIAGNOSTIC = 'apparmor_parser: unable to find a suitable fs in /proc/mounts\n'


def scriptlet_fake_parser(status):
    """Echo arguments; a failing parser also writes its own diagnostic."""
    diagnostic = f'printf "{PARSER_DIAGNOSTIC[:-1]}\\n" >&2\n' if status else ''
    return f'#!/bin/sh\nprintf "%s\\n" "$*"\n{diagnostic}exit {status}\n'


# Shared by the DEB postinst/prerm and RPM %post/%preun contracts: the install
# and removal scripts must agree on when the profile is loaded or unloaded, and
# AppArmor problems never fail the package transaction.
LOAD = f'-r -T -W {PROFILE}\n'
DESKTOP = 'desktop -q\n'
SCRIPTLET_INSTALL_CASES = (
    {'name': 'parser absent', 'given': {'parser_exit': None},
     'stderr': 'unboundchat: AppArmor is enabled but apparmor_parser is missing; '
               'the browser profile is not loaded\n',
     'stdout': DESKTOP},
    {'name': 'parser loads', 'given': {'parser_exit': 0}, 'stderr': '',
     'stdout': LOAD + DESKTOP},
    {'name': 'parser present but failing', 'given': {'parser_exit': 23},
     'stderr': PARSER_DIAGNOSTIC
     + 'unboundchat: apparmor_parser could not load the browser profile (exit 23); '
       'the agent browser may not start until it loads (next boot, or: '
       f'sudo apparmor_parser -r {PROFILE})\n',
     'stdout': LOAD + DESKTOP},
    {'name': 'aa-enabled yes overrides kernel flag',
     'given': {'parser_exit': 0, 'aa_enabled_exit': 0, 'kernel_flag': 'N'}, 'stderr': '',
     'stdout': 'aa-enabled --quiet\n' + LOAD + DESKTOP},
    {'name': 'aa-enabled no (container without securityfs) skips the parser',
     'given': {'parser_exit': 23, 'aa_enabled_exit': 1, 'kernel_flag': 'Y'}, 'stderr': '',
     'stdout': 'aa-enabled --quiet\n' + DESKTOP},
    {'name': 'kernel flag off skips the parser',
     'given': {'parser_exit': 23, 'kernel_flag': 'N'}, 'stderr': '', 'stdout': DESKTOP},
)
SCRIPTLET_REMOVAL_CASES = (
    {'name': 'parser absent', 'given': {'parser_exit': None},
     'stderr': 'unboundchat: AppArmor is enabled but apparmor_parser is missing; '
               'the browser profile is not unloaded\n',
     'stdout': ''},
    {'name': 'parser unloads', 'given': {'parser_exit': 0}, 'stderr': '',
     'stdout': f'-R {PROFILE}\n'},
    {'name': 'parser present but failing', 'given': {'parser_exit': 23},
     'stderr': PARSER_DIAGNOSTIC
     + 'unboundchat: apparmor_parser could not unload the browser profile (exit 23); '
       'removal continues and the kernel keeps the profile until the next restart\n',
     'stdout': f'-R {PROFILE}\n'},
    {'name': 'profile not loaded skips the parser',
     'given': {'parser_exit': 23, 'loaded': False}, 'stderr': '', 'stdout': ''},
)


class ReleaseInputTest(unittest.TestCase):
    def test_rejects_debug_assets_even_with_an_aot_library(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = root / 'bundle'
            for relative in [
                'unboundchat', 'lib/libflutter_linux_gtk.so', 'lib/libapp.so',
                'data/browser/runtime/bin/node', 'data/browser/driver.mjs',
                'data/browser/sandbox.mjs', 'data/browser/code_process_owner.mjs',
                'data/browser/chromium/chrome-headless-shell-linux64/chrome-headless-shell',
                'data/flutter_assets/kernel_blob.bin',
            ]:
                path = bundle / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            output = root / 'release.deb'
            with self.assertRaisesRegex(SystemExit, 'debug assets'):
                package(bundle, output, diagnostic=False)
            self.assertFalse(output.exists())

@unittest.skipUnless(sys.platform == 'linux', 'Debian payload modes require Linux packaging tools.')
class PackagePermissionTest(unittest.TestCase):
    executables = [
        'unboundchat', 'data/browser/runtime/bin/node',
        'data/browser/launch.sh', 'data/browser/chromium.sh',
        'data/browser/chromium/chrome-headless-shell-linux64/chrome-headless-shell',
    ]

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        source_icon = package_deb.ROOT / 'assets/icons/logo.png'
        self.root = Path(self.temporary.name)
        self.bundle = self.root / 'bundle'
        self.output = self.root / 'release.deb'
        for relative, text in [
            ('pubspec.yaml', 'version: 1.5.131+516\n'),
            ('assets/icons/logo.png', 'icon'),
            ('linux/packaging/unboundchat-browser.apparmor', 'profile'),
        ]:
            path = self.root / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            if relative.endswith('.png'):
                shutil.copyfile(source_icon, path)
            else:
                path.write_text(text)
            path.chmod(0o664)
        self.addCleanup(mock.patch.stopall)
        mock.patch.object(package_deb, 'ROOT', self.root).start()
        # Permission cases isolate mode validation; exact runtime trust is
        # covered by the dedicated manifest/payload contract tests.
        mock.patch.object(package_deb, 'verify_bundle').start()
        mock.patch.object(package_deb.subprocess, 'check_output',
                          side_effect=lambda args, **kwargs: 'test-source\n' if args[1] == 'rev-parse' else '').start()
        real_run = subprocess.run

        def run(command, **kwargs):
            if command[0] == 'apt-get':
                self.assertIn('--simulate', command)
                self.assertIn('--no-remove', command)
                return subprocess.CompletedProcess(command, 0)
            return real_run(command, **kwargs)

        mock.patch.object(package_deb.subprocess, 'run', side_effect=run).start()

    def make_bundle(self, mask):
        previous = os.umask(mask)
        try:
            for relative in self.executables + [
                'lib/libflutter_linux_gtk.so', 'lib/libapp.so',
                'data/browser/driver.mjs',
                'data/browser/sandbox.mjs', 'data/browser/code_process_owner.mjs',
                'data/browser/chromium/chrome-headless-shell-linux64/deb.deps',
                'data/browser/chromium/chrome-headless-shell-linux64/rpm.deps',
            ]:
                path = self.bundle / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('public runtime fixture')
                if relative in self.executables:
                    path.chmod(0o700)
            # Upstream metadata stays private even under a normal builder umask.
            for name in ['deb.deps', 'rpm.deps']:
                (self.bundle / self.executables[-1]).with_name(name).chmod(0o600)
            (self.bundle / 'special-executable').write_text('fixture')
            (self.bundle / 'special-executable').chmod(0o6777)
            (self.bundle / 'internal-link').symlink_to('data/browser/driver.mjs')
        finally:
            os.umask(previous)

    def staged_package(self):
        self.make_bundle(0o022)
        staged = {}

        def run(command, **kwargs):
            if command[0] == 'ffmpeg':
                Path(command[-1]).write_bytes(b'icon fixture')
            elif command[:3] == ['dpkg-deb', '--root-owner-group', '--build']:
                stage = Path(command[3])
                staged.update((path.relative_to(stage).as_posix(), path.read_bytes())
                              for path in stage.rglob('*') if path.is_file())
                Path(command[4]).write_bytes(b'deb fixture')
            elif command[:4] != ['apt-get', '--simulate', '--no-remove', 'install']:
                self.fail(f'Unexpected staging command: {command[0]}')
            return subprocess.CompletedProcess(command, 0)

        with mock.patch.object(package_deb.subprocess, 'run', side_effect=run):
            package(self.bundle, self.output, diagnostic=False)
        return staged

    def test_control_depends_on_graphics_libraries_loaded_by_libepoxy(self):
        control = self.staged_package()['DEBIAN/control'].decode()
        depends = next(line.removeprefix('Depends: ') for line in control.splitlines()
                       if line.startswith('Depends: ')).split(', ')
        for dependency in ('libegl1', 'libgles2', 'libgl1'):
            with self.subTest(dependency=dependency):
                self.assertTrue(dependency in depends, f'Missing DEB dependency: {dependency}')

    def test_maintainer_scripts_guard_apparmor_parser(self):
        staged = self.staged_package()
        for name in ('postinst', 'prerm'):
            with self.subTest(name=name):
                self.assertIn(b'command -v apparmor_parser', staged[f'DEBIAN/{name}'])

    def run_maintainer_script(self, staged, name, action, *, parser_exit, aa_enabled_exit=None,
                              kernel_flag='Y', loaded=True):
        """Run one emitted script (set -eu) with fake AppArmor tools on PATH only."""
        sandbox = Path(tempfile.mkdtemp(dir=self.root))
        opt = sandbox / 'opt'
        shutil.copytree(self.bundle, opt / 'unboundchat')
        commands = sandbox / 'commands'
        commands.mkdir()
        (sandbox / 'enabled').write_text(f'{kernel_flag}\n')
        (sandbox / 'profiles').write_text('unboundchat-browser (enforce)\n' if loaded else '')
        for command in ('cat', 'grep', 'chmod'):
            (commands / command).symlink_to(shutil.which(command))
        package_deb.write_file(commands / 'update-desktop-database',
                               '#!/bin/sh\nprintf "desktop %s\\n" "$*"\n', 0o755)
        if parser_exit is not None:
            package_deb.write_file(commands / 'apparmor_parser',
                                   scriptlet_fake_parser(parser_exit), 0o755)
        if aa_enabled_exit is not None:
            package_deb.write_file(commands / 'aa-enabled',
                                   '#!/bin/sh\nprintf "aa-enabled %s\\n" "$*"\n'
                                   f'exit {aa_enabled_exit}\n', 0o755)
        script = staged[f'DEBIAN/{name}'].decode().replace('/opt', str(opt))
        script = script.replace('/sys/module/apparmor/parameters/enabled',
                                str(sandbox / 'enabled'))
        script = script.replace('/sys/kernel/security/apparmor/profiles',
                                str(sandbox / 'profiles'))
        return subprocess.run(['/bin/sh', '-c', script, name, action],
                              env={'PATH': str(commands)}, capture_output=True, text=True)

    def test_postinst_loads_profile_and_never_fails_configure(self):
        staged = self.staged_package()
        self.assertIn(b'set -eu\n', staged['DEBIAN/postinst'])
        for case in SCRIPTLET_INSTALL_CASES:
            with self.subTest(case=case['name']):
                result = self.run_maintainer_script(staged, 'postinst', 'configure',
                                                    **case['given'])
                self.assertEqual((result.returncode, result.stderr, result.stdout),
                                 (0, case['stderr'], case['stdout']))

    def test_prerm_unload_failure_never_blocks_removal(self):
        staged = self.staged_package()
        self.assertIn(b'set -eu\n', staged['DEBIAN/prerm'])
        for case in SCRIPTLET_REMOVAL_CASES:
            with self.subTest(case=case['name']):
                result = self.run_maintainer_script(staged, 'prerm', 'remove', **case['given'])
                self.assertEqual((result.returncode, result.stderr, result.stdout),
                                 (0, case['stderr'], case['stdout']))

    def test_prerm_keeps_profile_on_upgrade(self):
        staged = self.staged_package()
        result = self.run_maintainer_script(staged, 'prerm', 'upgrade', parser_exit=0)
        self.assertEqual((result.returncode, result.stderr, result.stdout), (0, '', ''))

    def test_rejects_missing_guardian_or_sandbox_before_publication(self):
        self.make_bundle(0o022)
        for name in ('sandbox.mjs', 'code_process_owner.mjs'):
            with self.subTest(name=name):
                helper = self.bundle / 'data/browser' / name
                original = helper.read_bytes()
                helper.unlink()
                with self.assertRaisesRegex(SystemExit, 'Incomplete application bundle'):
                    package(self.bundle, self.output, diagnostic=False)
                self.assertFalse(self.output.exists())
                helper.write_bytes(original)

    def assert_package_modes(self):
        for argument in ['--fsys-tarfile', '--ctrl-tarfile']:
            result = subprocess.run(['dpkg-deb', argument, str(self.output)],
                                    check=True, stdout=subprocess.PIPE)
            with tarfile.open(fileobj=io.BytesIO(result.stdout)) as archive:
                members = archive.getmembers()
                self.assertTrue(members)
                for member in members:
                    self.assertIn(member.mode, [0o644, 0o755], member.name)
                    self.assertTrue(member.isdir() or member.isfile(), member.name)
                    if member.isdir():
                        self.assertEqual(member.mode, 0o755, member.name)
                if argument == '--fsys-tarfile':
                    icon_name = './usr/share/icons/hicolor/512x512/apps/com.marko.unboundchat.png'
                    icon = archive.extractfile(icon_name).read()
                    self.assertEqual(icon[:8], b'\x89PNG\r\n\x1a\n')
                    self.assertEqual(struct.unpack('>II', icon[16:24]), (512, 512))
                    for relative in self.executables:
                        self.assertEqual(archive.getmember('./opt/unboundchat/' + relative).mode, 0o755)
                    link = archive.getmember('./opt/unboundchat/internal-link')
                    self.assertTrue(link.isfile())
                    self.assertEqual(archive.extractfile(link).read(), b'public runtime fixture')
                else:
                    for script in ['postinst', 'prerm', 'postrm']:
                        self.assertEqual(archive.getmember('./' + script).mode, 0o755)

    def test_real_deb_normalizes_fresh_and_reused_cache_permissions(self):
        for source_mask, packaging_mask in [(0o077, 0o077), (0o077, 0o022), (0o002, 0o022)]:
            with self.subTest(source_mask=oct(source_mask), packaging_mask=oct(packaging_mask)):
                if self.bundle.exists():
                    shutil.rmtree(self.bundle)
                self.output.unlink(missing_ok=True)
                self.make_bundle(source_mask)
                original_mode = (self.bundle / self.executables[0]).stat().st_mode
                previous = os.umask(packaging_mask)
                try:
                    package(self.bundle, self.output, diagnostic=False)
                finally:
                    os.umask(previous)
                self.assert_package_modes()
                self.assertEqual((self.bundle / self.executables[0]).stat().st_mode, original_mode)

    def test_rejects_non_executable_required_runtime(self):
        self.make_bundle(0o022)
        (self.bundle / self.executables[-1]).chmod(0o600)
        with self.assertRaisesRegex(SystemExit, 'executable'):
            package(self.bundle, self.output, diagnostic=False)
        self.assertFalse(self.output.exists())

    def test_rejects_external_and_dangling_symlinks_before_copy(self):
        self.make_bundle(0o022)
        private = self.root / 'private-input'
        private.write_text('must never enter package')
        for target in [str(private), '../missing']:
            with self.subTest(target=target):
                link = self.bundle / 'unsafe-link'
                link.unlink(missing_ok=True)
                self.output.unlink(missing_ok=True)
                link.symlink_to(target)
                with self.assertRaisesRegex(SystemExit, 'symlink'):
                    package(self.bundle, self.output, diagnostic=False)
                self.assertFalse(self.output.exists())

    def test_rejects_directory_symlink_and_special_file(self):
        self.make_bundle(0o022)
        link = self.bundle / 'directory-link'
        link.symlink_to('data')
        with self.assertRaisesRegex(SystemExit, 'symlink'):
            package(self.bundle, self.output, diagnostic=False)
        link.unlink()
        os.mkfifo(self.bundle / 'pipe')
        with self.assertRaisesRegex(SystemExit, 'file type'):
            package(self.bundle, self.output, diagnostic=False)
        self.assertFalse(self.output.exists())

    def test_final_validation_rejects_mode_corruption_before_publish(self):
        self.make_bundle(0o022)
        normalize = package_deb.normalize_package_modes

        def corrupted(stage):
            normalize(stage)
            (stage / 'DEBIAN/control').chmod(0o600)

        with mock.patch.object(package_deb, 'normalize_package_modes', side_effect=corrupted):
            with self.assertRaisesRegex(SystemExit, 'permission'):
                package(self.bundle, self.output, diagnostic=False)
        self.assertFalse(self.output.exists())

    def installed_fixture(self):
        self.make_bundle(0o002)
        (self.bundle / "quoted's directory;false").mkdir()
        package(self.bundle, self.output, diagnostic=False)
        extracted = self.root / 'installed'
        control = self.root / 'control'
        subprocess.run(['dpkg-deb', '-x', str(self.output), str(extracted)], check=True)
        subprocess.run(['dpkg-deb', '-e', str(self.output), str(control)], check=True)
        app = extracted / 'opt/unboundchat'
        script = control / 'postinst'
        # Execute the actual emitted maintainer script against a disposable root;
        # production has no environment variable permitting path redirection.
        script.write_text(script.read_text().replace('/opt/unboundchat', str(app)))
        commands = self.root / 'commands'
        commands.mkdir()
        for name in ['apparmor_parser', 'update-desktop-database']:
            command = commands / name
            command.write_text('#!/bin/sh\nexit 0\n')
            command.chmod(0o755)
        environment = {**os.environ, 'PATH': str(commands) + os.pathsep + os.environ['PATH']}
        return app, script, environment

    def test_upgrade_normalizes_only_owned_directories_and_is_idempotent(self):
        app, script, environment = self.installed_fixture()
        owned = [app, *(p for p in app.rglob('*') if p.is_dir())]
        for directory in owned:
            directory.chmod(0o775)
        unrelated = app / 'user-added-directory'
        unrelated.mkdir(mode=0o700)
        marker = unrelated / 'untouched'
        marker.write_text('not a package file')
        marker.chmod(0o600)
        app_file = app / 'data/browser/driver.mjs'
        app_file.chmod(0o640)
        for _ in range(2):
            subprocess.run(['sh', str(script), 'configure'], env=environment, check=True)
            self.assertTrue(all(p.stat().st_mode & 0o777 == 0o755 for p in owned))
            self.assertEqual(unrelated.stat().st_mode & 0o777, 0o700)
            self.assertEqual(marker.stat().st_mode & 0o777, 0o600)
            self.assertEqual(app_file.stat().st_mode & 0o777, 0o640)
        self.assertEqual(marker.read_text(), 'not a package file')

    def test_upgrade_rejects_symlink_escape_before_any_directory_changes(self):
        app, script, environment = self.installed_fixture()
        outside = self.root / 'outside'
        outside.mkdir(mode=0o700)
        original = app / 'data/browser/runtime'
        shutil.rmtree(original)
        original.symlink_to(outside, target_is_directory=True)
        app.chmod(0o775)
        result = subprocess.run(['sh', str(script), 'configure'], env=environment,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b'Unsafe', result.stderr)
        self.assertEqual(app.stat().st_mode & 0o777, 0o775)
        self.assertEqual(outside.stat().st_mode & 0o777, 0o700)

    def test_upgrade_rejects_root_symlink_and_ignores_non_configure_action(self):
        app, script, environment = self.installed_fixture()
        relocated = app.with_name('outside-app')
        app.rename(relocated)
        relocated.chmod(0o700)
        app.symlink_to(relocated, target_is_directory=True)
        result = subprocess.run(['sh', str(script), 'configure'], env=environment,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(relocated.stat().st_mode & 0o777, 0o700)
        subprocess.run(['sh', str(script), 'abort-upgrade'], env=environment, check=True)
        self.assertEqual(relocated.stat().st_mode & 0o777, 0o700)


if __name__ == '__main__':
    unittest.main()
