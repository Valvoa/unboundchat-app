# SPDX-License-Identifier: MIT
"""Pure packaging contracts; no git, installations, downloads or FUSE."""
import json
import hashlib
import os
import package as packaging
from pathlib import Path
import re
import tempfile
import shutil
import subprocess
import sys
from unittest import mock
import unittest
import urllib.parse

from package import (APP_ID, ROOT, app_run, desktop_entry, rpm_spec, rpm_version,
                     verify_appimage_tools, RPM_REQUIRES, elf_soname, bundled_sonames)
from collect_libraries import HOST_LIBRARIES, library_paths
# package.py puts tool/linux on sys.path; DEB and RPM share one scriptlet contract.
from test_package_deb import (SCRIPTLET_INSTALL_CASES, SCRIPTLET_REMOVAL_CASES,
                              scriptlet_fake_parser)


class PackagingTest(unittest.TestCase):
    def fedora_bundle(self, root):
        bundle = root / 'work/build/linux/x64/release/bundle'
        version = next(line.split(': ', 1)[1] for line in
                       (ROOT / 'pubspec.yaml').read_text().splitlines()
                       if line.startswith('version: '))
        release, build = rpm_version(version)
        packaging.write_file(bundle / 'data/flutter_assets/version.json',
                             json.dumps({'version': release, 'build_number': build}))
        packaging.write_file(bundle / 'lib/libapp.so', 'aot')
        return bundle, version

    def test_spec_rejects_unsafe_library_names(self):
        for name in ('lib%{fixture}.so', 'lib%(fixture).so', 'lib\nfixture.so', 'lib fixture.so'):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, 'Invalid RPM library name'):
                rpm_spec('1.2.3+4', {name})

    def test_inherited_fedora_bundle_requires_explicit_flag(self):
        result = subprocess.run(
            [sys.executable, str(ROOT / 'tool/linux_packaging/package.py'),
             '--diagnostic-bundle', 'fixture', '--libraries', 'fixture',
             '--output', 'fixture'],
            env={**os.environ, 'UNBOUND_LINUX_RPM_BUNDLE': 'fixture'},
            capture_output=True, text=True)
        self.assertIn('UNBOUND_LINUX_RPM_BUNDLE requires --fedora-bundle', result.stderr)

    def test_fedora_bundle_rejects_file_and_ancestor_symlinks(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as temporary:
            root = Path(temporary)
            bundle, version = self.fedora_bundle(root)
            (root / 'indirect').symlink_to(root / 'work', target_is_directory=True)
            identity = bundle / 'data/flutter_assets/version.json'
            identity.rename(root / 'identity')
            identity.symlink_to(root / 'identity')
            for candidate in (bundle, root / 'indirect' / bundle.relative_to(root / 'work')):
                with self.subTest(candidate=candidate), \
                        mock.patch.object(packaging, 'stage_bundle') as stage, \
                        mock.patch.object(packaging, 'validate_payload'), \
                        mock.patch.object(packaging, 'build_rpm'), \
                        mock.patch.object(packaging, 'validate_fedora_rpm'):
                    with self.assertRaisesRegex(ValueError, 'Unsafe Fedora bundle path'):
                        packaging.build_fedora_rpm(root / 'stage', candidate, version)
                    stage.assert_not_called()

    def test_fedora_evidence_refuses_symlink_before_copying(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as temporary:
            root = Path(temporary)
            evidence = root / 'work/.fedora-output'
            packaging.write_file(evidence / 'symbols/app.symbols', 'symbols')
            packaging.write_file(evidence / 'provenance/sentry-native.txt', 'commit')
            runtime = evidence / 'provenance/runtime-versions.json'
            runtime.symlink_to(evidence / 'symbols/app.symbols')
            result = subprocess.run(
                [sys.executable, str(ROOT / 'tool/linux_packaging/package.py'),
                 '--fedora-evidence', str(evidence), '--output', str(root / 'host')],
                capture_output=True, text=True)
            self.assertIn('Unsafe Fedora evidence path', result.stderr)
            self.assertFalse((root / 'host').exists())
            runtime.unlink()
            packaging.write_file(runtime, '{}')
            packaging.copy_fedora_evidence(evidence, root / 'host')
            self.assertEqual((root / 'host/provenance/runtime-versions.json').read_text(), '{}')
            self.assertEqual((root / 'host/symbols/app.symbols').read_text(), 'symbols')

    def test_fedora_release_requires_aot_and_rejects_debug_assets(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as temporary:
            root = Path(temporary)
            bundle, version = self.fedora_bundle(root)
            (bundle / 'lib/libapp.so').unlink()
            with mock.patch.object(packaging, 'stage_bundle') as stage, \
                        mock.patch.object(packaging, 'validate_payload'), \
                        mock.patch.object(packaging, 'build_rpm'), \
                        mock.patch.object(packaging, 'validate_fedora_rpm'):
                with self.assertRaisesRegex(ValueError, 'requires an AOT build'):
                    packaging.build_fedora_rpm(root / 'stage', bundle, version)
                packaging.write_file(bundle / 'lib/libapp.so', 'aot')
                packaging.write_file(bundle / 'data/flutter_assets/kernel_blob.bin', 'debug')
                with self.assertRaisesRegex(ValueError, 'contains debug assets'):
                    packaging.build_fedora_rpm(root / 'stage', bundle, version)
                stage.assert_not_called()

    def test_fedora_release_manifest_hashes_staged_payload(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as temporary:
            root = Path(temporary)
            bundle, version = self.fedora_bundle(root)
            top = root / 'stage'
            staged = top / 'SOURCES/payload/opt/unboundchat'
            packaging.write_file(staged / 'lib/libapp.so', 'aot')
            commit = 'a' * 40
            with mock.patch.object(packaging, 'stage_bundle'), \
                    mock.patch.object(packaging, 'validate_payload'), \
                    mock.patch.object(packaging, 'build_rpm', return_value=root / 'test.rpm'), \
                    mock.patch.object(packaging.subprocess, 'check_output',
                                      side_effect=[commit + '\n', '', 'libcurl.so.4()(64bit)']):
                packaging.build_fedora_rpm(top, bundle, version)
            manifest = staged / 'data/package-manifest.json'
            self.assertTrue(manifest.is_file(), 'Fedora payload omitted the installed manifest')
            self.assertEqual(json.loads(manifest.read_text()), {
                'version': version, 'sourceCommit': commit, 'sourceDirty': False,
                'diagnostic': False, 'architecture': 'amd64',
                'files': {'lib/libapp.so': hashlib.sha256(b'aot').hexdigest()},
            })

    def test_fedora_checks_sentry_commits_before_flutter(self):
        script = (ROOT / 'tool/build_linux.dart').read_text()
        script = 'output=$1; shift\n' + script.split("r\'''\noutput=$1; shift\n", 1)[1].split("\n\'''", 1)[0]
        pin = {
            'repository': 'https://github.com/getsentry/sentry-native.git',
            'tag': 'fixture', 'commit': 'a' * 40,
            'submodules': {f'external/module{n}': str(n) * 40 for n in range(1, 9)},
        }
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as temporary:
            root = Path(temporary)
            packaging.write_file(root / 'tool/linux/sentry_native_pin.json', json.dumps(pin))
            packaging.write_file(root / 'tool/linux/verify_sentry_native.py', (ROOT / 'tool/linux/verify_sentry_native.py').read_text())
            packaging.write_file(root / 'source.tar', '')
            packaging.write_file(root / 'tar', '#!/bin/sh\nexit 0\n', 0o755)
            packaging.write_file(root / 'flutter', '#!/bin/sh\n'
                                 'printf "%s" "$UNBOUND_SENTRY_NATIVE_SOURCE" > flutter-called\n'
                                 'exit 99\n', 0o755)
            packaging.write_file(root / 'git', """#!/bin/sh
case " $* " in
  *" rev-parse HEAD "*) printf '%s\n' "$FIXTURE_HEAD" ;;
  *" submodule status --recursive "*) printf '%s\n' "$FIXTURE_MODULES" ;;
esac
""", 0o755)
            marker = root / 'flutter-called'
            for bad in ('main', *pin['submodules'], None):
                with self.subTest(mismatch=bad):
                    shutil.rmtree(root / '.fedora-sentry', ignore_errors=True)
                    modules = '\n'.join(f" {('9' * 40 if path == bad else commit)} {path}"
                                        for path, commit in pin['submodules'].items())
                    result = subprocess.run(
                        ['bash', '-ec', script, 'bash', str(root), str(root / 'flutter')],
                        cwd=root, capture_output=True, text=True, env={
                            **os.environ, 'PATH': f"{root}:{os.environ['PATH']}",
                            'FIXTURE_HEAD': 'b' * 40 if bad == 'main' else pin['commit'],
                            'FIXTURE_MODULES': modules,
                        })
                    if bad is None:
                        self.assertEqual(result.returncode, 99, result.stderr)
                        self.assertTrue(marker.read_text().endswith('/sentry-native'))
                    else:
                        self.assertFalse(marker.exists(), 'Flutter ran before Sentry pin verification')
                        self.assertIn('Sentry Native pin mismatch', result.stderr)

    def test_fedora_rpm_rejects_ubuntu_curl_requirement(self):
        requirements = 'libcurl.so.4()(64bit)\nlibcurl.so.4(CURL_OPENSSL_4)(64bit)\n'
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as temporary:
            root = Path(temporary)
            bundle, version = self.fedora_bundle(root)
            output = root / 'out'
            rpm = root / 'fixture.rpm'
            rpm.write_bytes(b'fedora rpm')
            with mock.patch.object(packaging, 'stage_bundle') as stage, \
                    mock.patch.object(packaging, 'validate_payload'), \
                    mock.patch.object(packaging, 'write_fedora_manifest'), \
                    mock.patch.object(packaging, 'build_rpm', return_value=rpm), \
                    mock.patch.object(packaging.subprocess, 'check_output', return_value=requirements) as query:
                with self.assertRaisesRegex(ValueError, 'CURL_OPENSSL_4'):
                    packaging.package(output, fedora_bundle=bundle)
                self.assertEqual(list(output.iterdir()), [])
                query.assert_called_once_with(['rpm', '-qpR', str(rpm)], text=True)
                self.assertEqual(stage.call_args.args[0], bundle)
                query.return_value = 'libcurl.so.4()(64bit)\n'
                packaging.package(output, fedora_bundle=bundle)
                self.assertEqual((output / f'UnboundChat-{version}-x86_64.rpm').read_bytes(),
                                 b'fedora rpm')

    def package_appimage(self, root, packed, *, libraries=('libfixture.so',),
                         payload_files=(), crash_handler=True, inspect=None):
        """Run package() on fixture bytes under a private umask.

        Only rpmbuild, appimagetool and ffmpeg are faked. `inspect` sees the
        finished AppDir when appimagetool would pack it; `packed` records it.
        `payload_files` are extra files relative to the payload root."""
        folder = root / 'libraries'
        folder.mkdir(mode=0o700)
        (folder / 'licenses').mkdir(mode=0o700)
        for name in libraries:
            (folder / name).write_bytes(b'library payload')
        executables = [*packaging.validate_package_modes.__globals__['RUNTIME_EXECUTABLES'],
                       *(['lib/crashpad_handler'] if crash_handler else [])]

        def stage(bundle, payload):
            for relative in executables:
                path = payload / 'opt/unboundchat' / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b'executable payload')
                path.chmod(0o755)
            for relative in payload_files:
                packaging.write_file(payload / relative, 'payload file')
            packaging.write_file(payload / f'usr/share/applications/{APP_ID}.desktop', desktop_entry())
            icon = payload / f'usr/share/icons/hicolor/512x512/apps/{APP_ID}.png'
            packaging.write_file(icon, 'icon payload')
            packaging.normalize_package_modes(payload)

        def run(command, **kwargs):
            if command[0] == 'rpmbuild':
                top = Path(command[command.index('--define') + 1].split(' ', 1)[1])
                rpm = top / 'RPMS/x86_64/fixture.rpm'
                rpm.parent.mkdir(parents=True)
                rpm.write_bytes(b'rpm')
            elif '--appimage-extract-and-run' in command:
                appdir = Path(command[-2])
                if inspect:
                    inspect(appdir)
                packed.append(appdir.name)
                Path(command[-1]).write_bytes(b'appimage')
            elif command[0] == 'ffmpeg':
                Path(command[-1]).write_bytes(b'icon')
            return subprocess.CompletedProcess(command, 0)

        old_umask = os.umask(0o077)
        try:
            with mock.patch.object(packaging, 'verify_appimage_tools', return_value=(root / 'tool', root / 'runtime')), \
                    mock.patch.object(packaging, 'stage_bundle', side_effect=stage), \
                    mock.patch.object(packaging, 'verify_bundle'), \
                    mock.patch.object(packaging, 'bundled_sonames', return_value=set()), \
                    mock.patch.object(packaging.subprocess, 'run', side_effect=run):
                packaging.package(root / 'out', libraries=folder, bundle=root / 'bundle')
        finally:
            os.umask(old_umask)

    def test_completed_appdir_is_public_under_private_umask(self):
        def inspect(appdir):
            packaging.validate_package_modes(appdir)
            self.assertEqual((appdir / 'AppRun').stat().st_mode & 0o7777, 0o755)
            self.assertEqual((appdir / 'usr/lib/libfixture.so').read_bytes(), b'library payload')
            self.assertEqual((appdir / 'opt/unboundchat/unboundchat').read_bytes(), b'executable payload')
            self.assertNotIn('--no-sandbox', (appdir / 'AppRun').read_text())
            files = {path.relative_to(appdir).as_posix():
                     hashlib.sha256(path.read_bytes()).hexdigest()
                     for path in appdir.rglob('*') if path.is_file()}
            # Freeze the AppDir fixture bytes while changing RPM metadata.
            digest = hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()
            self.assertEqual(digest, '35ebafc0b3684ea61a51e09aa74b3fe084454193dbc3cabb8eee18617ea6b7fc')

        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as temporary:
            packed = []
            self.package_appimage(Path(temporary), packed, inspect=inspect)
            self.assertEqual(packed, ['UnboundChat.AppDir'])

    def test_appdir_refuses_a_bundled_host_graphics_library(self):
        # Chromium's own copy sits outside the guarded library directories.
        chromium = 'opt/unboundchat/data/browser/chromium/chrome-headless-shell-linux64/libvulkan.so.1'
        cases = (
            ('usr/lib/libwayland-client.so.0',
             {'libraries': ('libfixture.so', 'libwayland-client.so.0')}),
            ('opt/unboundchat/lib/libgbm.so.1',
             {'payload_files': (chromium, 'opt/unboundchat/lib/libgbm.so.1')}),
        )
        for name, options in cases:
            with self.subTest(name=name), \
                    tempfile.TemporaryDirectory(dir=ROOT / 'build') as temporary:
                root = Path(temporary)
                packed = []
                with self.assertRaisesRegex(ValueError, f'host-owned library: {re.escape(name)}'):
                    self.package_appimage(root, packed, **{'payload_files': (chromium,), **options})
                self.assertEqual(packed, [], 'appimagetool ran on a refused AppDir')
                self.assertEqual(sorted(path.name for path in (root / 'out').iterdir()), [])
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as temporary:
            packed = []
            self.package_appimage(Path(temporary), packed, payload_files=(chromium,))
            self.assertEqual(packed, ['UnboundChat.AppDir'])

    def test_appimage_crash_handler_keeps_the_bundled_libraries(self):
        launcher = packaging.crash_handler_launcher()

        def inspect(appdir):
            wrapper = appdir / 'opt/unboundchat/crashpad_handler'
            self.assertEqual(wrapper.stat().st_mode & 0o7777, 0o755)
            self.assertEqual(wrapper.read_text(), launcher)
            self.assertEqual((appdir / 'opt/unboundchat/lib/crashpad_handler').read_bytes(),
                             b'executable payload')

        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as temporary:
            packed = []
            self.package_appimage(Path(temporary), packed, inspect=inspect)
            self.assertEqual(packed, ['UnboundChat.AppDir'])
        for message, options in (
                ('Missing Sentry crash handler', {'crash_handler': False}),
                ('already has opt/unboundchat/crashpad_handler',
                 {'payload_files': ('opt/unboundchat/crashpad_handler',)})):
            with self.subTest(message=message), \
                    tempfile.TemporaryDirectory(dir=ROOT / 'build') as temporary:
                packed = []
                with self.assertRaisesRegex(ValueError, message):
                    self.package_appimage(Path(temporary), packed, **options)
                self.assertEqual(packed, [])

        with tempfile.TemporaryDirectory(dir=ROOT / 'build', prefix='app dir ') as temporary:
            appdir = Path(temporary)
            application = appdir / 'opt/unboundchat'
            packaging.write_file(application / 'lib/crashpad_handler',
                                 '#!/bin/sh\nprintf "%s\\n" "$$" "${LD_LIBRARY_PATH-unset}" "$@"\n',
                                 0o755)
            packaging.write_file(application / 'crashpad_handler', launcher, 0o755)
            bundle = f'{application}/lib:{appdir}/usr/lib'
            arguments = ['--initial-client-fd=7', 'two words', '$(false)']
            for caller, expected in ((None, bundle), ('', bundle),
                                     ('/host/lib', f'{bundle}:/host/lib')):
                with self.subTest(caller=caller):
                    env = {'PATH': os.environ['PATH']}
                    if caller is not None:
                        env['LD_LIBRARY_PATH'] = caller
                    process = subprocess.Popen([str(application / 'crashpad_handler'), *arguments],
                                               env=env, stdout=subprocess.PIPE, text=True)
                    output, _ = process.communicate(timeout=10)
                    self.assertEqual(process.returncode, 0)
                    # Same PID: crashpad's client handshake needs exec, not a child.
                    self.assertEqual(output.splitlines(),
                                     [str(process.pid), expected, *arguments])

    def test_sentry_tries_the_app_directory_crash_handler_first(self):
        # The AppImage wrapper only works while Sentry prefers $appDir/crashpad_handler.
        config = ROOT / '.dart_tool/package_config.json'
        self.assertTrue(config.is_file(), f'Run flutter pub get first: {config} is missing')
        package = next(entry for entry in json.loads(config.read_text())['packages']
                       if entry['name'] == 'sentry_flutter')
        location = Path(urllib.parse.unquote(urllib.parse.urlparse(
            urllib.parse.urljoin(config.as_uri(), package['rootUri'])).path))
        source = (location / 'lib/src/native/c/sentry_native.dart').read_text()
        body = source.split('String? _getDefaultCrashpadPath() {', 1)[1]
        candidates = re.search(r'final candidates = \[\s*([^,\]]+),', body)
        self.assertIsNotNone(candidates, 'Sentry changed how it finds crashpad_handler')
        self.assertEqual(candidates[1].strip(),
                         "'$appDir${Platform.pathSeparator}crashpad_handler'")

    def test_version_maps_build_to_release(self):
        self.assertEqual(rpm_version('1.5.219+604'), ('1.5.219', '604'))
        for version in ('1.5.219', '1.5.219+604\n', 'x;uname', '1.2+3'):
            with self.subTest(version=version), self.assertRaises(ValueError):
                rpm_version(version)

    def test_spec_identity_dependencies_and_scripts(self):
        spec = rpm_spec('1.5.219+604')
        for field in ('Version: 1.5.219\n', 'Release: 604\n', 'BuildArch: x86_64',
                      'License: LicenseRef-Proprietary', 'URL: https://unboundchat.net',
                      'Summary:', '%description', '/opt/unboundchat',
                      f'/usr/share/applications/{APP_ID}.desktop',
                      '%config(noreplace) /etc/apparmor.d/unboundchat-browser',
                      'update-desktop-database -q', 'apparmor_parser -r'):
            self.assertIn(field, spec)
        self.assertNotIn('%pre\n', spec)
        self.assertNotIn('chmod 777', spec)
        for dependency in RPM_REQUIRES:
            self.assertIn(f'Requires: {dependency}\n', spec)
        self.assertIn('(gstreamer1-plugins-good or gstreamer-plugins-good)', RPM_REQUIRES)

    def test_spec_requires_graphics_libraries_loaded_by_libepoxy(self):
        requires = rpm_spec('1.5.219+604').splitlines()
        for soname in ('libEGL.so.1', 'libGLESv2.so.2', 'libGL.so.1'):
            with self.subTest(soname=soname):
                self.assertTrue(f'Requires: {soname}()(64bit)' in requires,
                                f'Missing RPM requirement: {soname}()(64bit)')

    def test_rpm_scriptlets_guard_apparmor_parser(self):
        spec = rpm_spec('1.5.219+604')
        for section, end in (('post', 'preun'), ('preun', 'postun')):
            with self.subTest(section=section):
                script = spec.split(f'%{section}\n', 1)[1].split(f'%{end}\n', 1)[0]
                self.assertIn('command -v apparmor_parser', script)

    def run_rpm_scriptlet(self, section, end, action, *, parser_exit, aa_enabled_exit=None,
                          kernel_flag='Y', loaded=True):
        """Run one generated scriptlet with fake AppArmor tools on PATH only."""
        script = rpm_spec('1.5.219+604').split(f'%{section}\n', 1)[1].split(f'%{end}\n', 1)[0]
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'enabled').write_text(f'{kernel_flag}\n')
            (root / 'profiles').write_text('unboundchat-browser (enforce)\n' if loaded else '')
            for command in ('cat', 'grep'):
                (root / command).symlink_to(shutil.which(command))
            packaging.write_file(root / 'update-desktop-database',
                                 '#!/bin/sh\nprintf "desktop %s\\n" "$*"\n', 0o755)
            if parser_exit is not None:
                packaging.write_file(root / 'apparmor_parser', scriptlet_fake_parser(parser_exit),
                                     0o755)
            if aa_enabled_exit is not None:
                packaging.write_file(root / 'aa-enabled',
                                     '#!/bin/sh\nprintf "aa-enabled %s\\n" "$*"\n'
                                     f'exit {aa_enabled_exit}\n', 0o755)
            script = script.replace('/sys/module/apparmor/parameters/enabled',
                                    str(root / 'enabled')).replace(
                                        '/sys/kernel/security/apparmor/profiles',
                                        str(root / 'profiles'))
            return subprocess.run(['/bin/sh', '-c', script, section, action],
                                  env={'PATH': str(root)}, capture_output=True, text=True)

    def test_rpm_post_loads_profile_and_never_fails_install(self):
        for case in SCRIPTLET_INSTALL_CASES:
            with self.subTest(case=case['name']):
                result = self.run_rpm_scriptlet('post', 'preun', '1', **case['given'])
                self.assertEqual((result.returncode, result.stderr, result.stdout),
                                 (0, case['stderr'], case['stdout']))

    def test_rpm_preun_unload_failure_never_blocks_removal(self):
        for case in SCRIPTLET_REMOVAL_CASES:
            with self.subTest(case=case['name']):
                result = self.run_rpm_scriptlet('preun', 'postun', '0', **case['given'])
                self.assertEqual((result.returncode, result.stderr, result.stdout),
                                 (0, case['stderr'], case['stdout']))

    def test_rpm_preun_keeps_profile_on_upgrade(self):
        result = self.run_rpm_scriptlet('preun', 'postun', '1', parser_exit=0)
        self.assertEqual((result.returncode, result.stderr, result.stdout), (0, '', ''))

    def test_private_sonames_do_not_advertise_system_libraries(self):
        self.assertEqual(elf_soname(' 0x (SONAME) Library soname: [libflutter_linux_gtk.so]'),
                         'libflutter_linux_gtk.so')
        self.assertIsNone(elf_soname(' 0x (NEEDED) Shared library: [libc.so.6]'))
        spec = rpm_spec('1.5.219+604', {'libflutter_linux_gtk.so', 'libapp.so'})
        self.assertIn('%global __provides_exclude_from ^/opt/unboundchat/.*$', spec)
        self.assertIn('libapp\\.so', spec)
        self.assertNotIn('AutoReqProv: no', spec)
        self.assertNotIn('__requires_exclude_from', spec)

    def test_desktop_keeps_debian_identity_and_scheme(self):
        # Fail when Debian integration drifts so release packaging needs review.
        deb_source = (ROOT / 'tool/linux/package_deb.py').read_text()
        desktop = desktop_entry()
        self.assertIn(desktop.replace(APP_ID, '{APP_ID}'), deb_source)
        self.assertEqual(desktop_entry('unboundchat'), desktop.replace(
            'Exec=/opt/unboundchat/unboundchat %U', 'Exec=unboundchat %U'))
        self.assertIn('MimeType=x-scheme-handler/unboundchat;', desktop)

    def test_apprun_preserves_arguments_and_loader_paths(self):
        script = app_run()
        self.assertTrue(script.startswith('#!/bin/sh\nset -eu\n'))
        self.assertIn('exec "$APPDIR/opt/unboundchat/unboundchat" "$@"', script)
        self.assertIn('$APPDIR/opt/unboundchat/lib:$APPDIR/usr/lib', script)
        # AppImage desktop data must not reach the host browser's handler lookup.
        self.assertNotIn('$APPDIR/usr/share', script)
        self.assertNotIn('--no-sandbox', script)

    def test_apprun_remembers_the_callers_library_path(self):
        names = ('UNBOUNDCHAT_APPIMAGE_ENV', 'UNBOUNDCHAT_HOST_LD_LIBRARY_PATH',
                 'LD_LIBRARY_PATH', 'XDG_DATA_DIRS')
        report = ''.join(f'if [ -n "${{{name}+set}}" ]; then printf "{name}=[%s]\\n" "${name}"; '
                         f'else echo "{name} unset"; fi\n' for name in names)
        with tempfile.TemporaryDirectory(dir=ROOT / 'build', prefix='app dir ') as temporary:
            appdir = Path(temporary)
            packaging.write_file(appdir / 'opt/unboundchat/unboundchat', '#!/bin/sh\n' + report, 0o755)
            packaging.write_file(appdir / 'AppRun', app_run(), 0o755)
            bundle = f'{appdir}/opt/unboundchat/lib:{appdir}/usr/lib'
            cases = (
                ({}, ['UNBOUNDCHAT_HOST_LD_LIBRARY_PATH unset', f'LD_LIBRARY_PATH=[{bundle}]',
                      'XDG_DATA_DIRS unset']),
                ({'LD_LIBRARY_PATH': ''},
                 ['UNBOUNDCHAT_HOST_LD_LIBRARY_PATH=[]', f'LD_LIBRARY_PATH=[{bundle}]',
                  'XDG_DATA_DIRS unset']),
                ({'LD_LIBRARY_PATH': '/host/lib', 'XDG_DATA_DIRS': '/caller/share'},
                 ['UNBOUNDCHAT_HOST_LD_LIBRARY_PATH=[/host/lib]',
                  f'LD_LIBRARY_PATH=[{bundle}:/host/lib]',
                  'XDG_DATA_DIRS=[/caller/share:/usr/local/share:/usr/share]']),
                # A value inherited from an outer AppImage start is never trusted.
                ({'UNBOUNDCHAT_HOST_LD_LIBRARY_PATH': '/stale', 'UNBOUNDCHAT_APPIMAGE_ENV': '0'},
                 ['UNBOUNDCHAT_HOST_LD_LIBRARY_PATH unset', f'LD_LIBRARY_PATH=[{bundle}]',
                  'XDG_DATA_DIRS unset']),
            )
            for caller, expected in cases:
                with self.subTest(caller=caller):
                    result = subprocess.run([str(appdir / 'AppRun')], check=True, capture_output=True,
                                            text=True, env={'PATH': os.environ['PATH'], **caller})
                    self.assertEqual(result.stdout.splitlines(),
                                     ['UNBOUNDCHAT_APPIMAGE_ENV=[1]', *expected])

    def test_apprun_keeps_the_system_data_dirs_in_xdg_data_dirs(self):
        system = '/usr/local/share:/usr/share'
        cases = (
            (None, 'XDG_DATA_DIRS unset'),
            ('', 'XDG_DATA_DIRS unset'),
            ('/opt/no-share', f'XDG_DATA_DIRS=[/opt/no-share:{system}]'),
            ('/opt/x:/usr/share', 'XDG_DATA_DIRS=[/opt/x:/usr/share:/usr/local/share]'),
            ('/usr/share/:/opt/x', 'XDG_DATA_DIRS=[/usr/share/:/opt/x:/usr/local/share]'),
            ('/usr/local/share:/usr/share', f'XDG_DATA_DIRS=[{system}]'),
            ('/opt/usr/share:/opt/usr/local/share',
             f'XDG_DATA_DIRS=[/opt/usr/share:/opt/usr/local/share:{system}]'),
        )
        report = ('if [ -n "${XDG_DATA_DIRS+set}" ]; then printf "XDG_DATA_DIRS=[%s]\\n" "$XDG_DATA_DIRS"; '
                  'else echo "XDG_DATA_DIRS unset"; fi\n')
        with tempfile.TemporaryDirectory(dir=ROOT / 'build', prefix='app dir ') as temporary:
            appdir = Path(temporary)
            packaging.write_file(appdir / 'opt/unboundchat/unboundchat', '#!/bin/sh\n' + report, 0o755)
            packaging.write_file(appdir / 'AppRun', app_run(), 0o755)
            for value, expected in cases:
                with self.subTest(value=value):
                    env = {'PATH': os.environ['PATH']}
                    if value is not None:
                        env['XDG_DATA_DIRS'] = value
                    result = subprocess.run([str(appdir / 'AppRun')], check=True, capture_output=True,
                                            text=True, env=env)
                    self.assertEqual(result.stdout.strip(), expected)
                    self.assertNotIn(f'{appdir}/usr/share', result.stdout)

    def test_apprun_does_not_leak_its_loop_variable_into_the_app(self):
        report = 'if [ -n "${dir+set}" ]; then printf "dir=[%s]\\n" "$dir"; else echo "dir unset"; fi\n'
        with tempfile.TemporaryDirectory(dir=ROOT / 'build', prefix='app dir ') as temporary:
            appdir = Path(temporary)
            packaging.write_file(appdir / 'opt/unboundchat/unboundchat', '#!/bin/sh\n' + report, 0o755)
            packaging.write_file(appdir / 'AppRun', app_run(), 0o755)
            for caller, expected in (({'dir': '/caller/dir'}, 'dir=[/caller/dir]'), ({}, 'dir unset')):
                with self.subTest(caller=caller):
                    result = subprocess.run([str(appdir / 'AppRun')], check=True, capture_output=True,
                                            text=True, env={'PATH': os.environ['PATH'],
                                                            'XDG_DATA_DIRS': '/opt/x', **caller})
                    self.assertEqual(result.stdout.strip(), expected)

    def test_apprun_launches_paths_with_spaces_and_preserves_arguments(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'build', prefix='app dir ') as temporary:
            appdir = Path(temporary)
            app = appdir / 'opt/unboundchat/unboundchat'
            app.parent.mkdir(parents=True)
            app.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n')
            app.chmod(0o755)
            launcher = appdir / 'AppRun'
            launcher.write_text(app_run())
            launcher.chmod(0o755)
            arguments = ['unboundchat://auth-callback?code=fixture', 'two words', '$(false)']
            result = subprocess.run([str(launcher), *arguments], check=True,
                                    capture_output=True, text=True)
            self.assertEqual(result.stdout.splitlines(), arguments)

    def test_private_library_without_soname_uses_its_shipped_filename(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as temporary:
            root = Path(temporary)
            (root / 'libprivate.so').write_bytes(b'\x7fELFfixture')
            with mock.patch('package.subprocess.run', return_value=
                            subprocess.CompletedProcess([], 0, stdout='No SONAME')):
                self.assertEqual(bundled_sonames(root), {'libprivate.so'})

    def test_repository_pins_reject_changed_tools_even_with_changed_local_sums(self):
        for changed in ('runtime-x86_64', 'appimagetool-x86_64.AppImage'):
            with self.subTest(changed=changed), tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary)
                pins = directory / 'pins.json'
                names = ('appimagetool-x86_64.AppImage', 'runtime-x86_64')
                pins.write_text(json.dumps({'tools': {
                    name: {'sha256': hashlib.sha256(name.encode()).hexdigest()}
                    for name in names}}))
                for name in names:
                    (directory / name).write_bytes(name.encode())
                (directory / 'SHA256SUMS').write_text('\n'.join(
                    f'{hashlib.sha256(name.encode()).hexdigest()}  {name}' for name in names))
                with mock.patch.object(packaging, 'APPIMAGE_PINS', pins, create=True):
                    self.assertEqual(verify_appimage_tools(directory),
                                     [directory / name for name in names])
                    (directory / changed).write_bytes(b'changed')
                    (directory / 'SHA256SUMS').write_text('\n'.join(
                        f'{hashlib.sha256((directory / name).read_bytes()).hexdigest()}  {name}'
                        for name in names))
                    with self.assertRaisesRegex(ValueError, f'checksum mismatch: {changed}.*Restore'):
                        verify_appimage_tools(directory)
                    with mock.patch('package.subprocess.run') as execute:
                        with self.assertRaisesRegex(ValueError, 'checksum mismatch'):
                            packaging.package(directory / 'out', libraries=directory / 'libraries', tools=directory)
                        execute.assert_not_called()
                    self.assertFalse((directory / 'out').exists())
                    (directory / changed).unlink()
                    with self.assertRaisesRegex(ValueError, 'Missing.*Restore'):
                        verify_appimage_tools(directory)

    def test_default_tools_directory_belongs_to_the_current_home(self):
        script = str(ROOT / 'tool/linux_packaging/package.py')
        with tempfile.TemporaryDirectory() as home, tempfile.TemporaryDirectory() as override:
            env = {key: value for key, value in os.environ.items()
                   if key != 'UNBOUND_APPIMAGE_TOOLS'}
            env['HOME'] = home
            default = str(Path(home) / '.local/share/unboundchat-tools/appimage')
            imported = subprocess.run(
                [sys.executable, '-c', 'import sys; sys.path.insert(0, sys.argv[1]); '
                 'import package; print(package.DEFAULT_APPIMAGE_TOOLS)',
                 str(Path(script).parent)],
                env=env, capture_output=True, text=True, check=True)
            self.assertEqual(imported.stdout.strip(), default)
            for tools, expected in ((None, default), (override, override)):
                with self.subTest(override=tools is not None):
                    run_env = env if tools is None else {**env, 'UNBOUND_APPIMAGE_TOOLS': tools}
                    result = subprocess.run([sys.executable, script, '--check-tools'],
                                            env=run_env, capture_output=True, text=True)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn('Missing pinned AppImage tool: '
                                  f'{Path(expected) / "appimagetool-x86_64.AppImage"}',
                                  result.stderr)

    def test_duplicate_pin_keys_are_refused_at_every_depth(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            pins = directory / 'pins.json'
            names = ('appimagetool-x86_64.AppImage', 'runtime-x86_64')
            for name in names:
                (directory / name).write_bytes(b'fixture')
            digest = hashlib.sha256(b'fixture').hexdigest()
            tool_map = json.dumps({name: {'sha256': digest} for name in names})
            samples = [
                '{"tools":' + tool_map + ',"tools":' + tool_map + '}',
                '{"tools":' + tool_map[:-1] + ',"runtime-x86_64":{"sha256":"' + digest + '"}}}',
                '{"tools":' + tool_map.replace('"sha256": "' + digest + '"',
                    '"sha256":"' + digest + '","sha256":"' + digest + '"') + '}',
            ]
            with mock.patch.object(packaging, 'APPIMAGE_PINS', pins):
                for data in samples:
                    with self.subTest(data=data):
                        pins.write_text(data)
                        with self.assertRaisesRegex(ValueError, 'duplicate_appimage_pin_key'):
                            verify_appimage_tools(directory)

    def test_repository_tool_pins_fail_closed(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            pins = directory / 'pins.json'
            for name in ('runtime-x86_64', 'appimagetool-x86_64.AppImage'):
                (directory / name).write_bytes(b'fixture')
            with mock.patch.object(packaging, 'APPIMAGE_PINS', pins):
                for data in ('{', '{"tools": []}', '{"tools": {}}',
                             '{"tools": {"appimagetool-x86_64.AppImage": {"sha256": "bad"}}}'):
                    with self.subTest(data=data):
                        pins.write_text(data)
                        with self.assertRaisesRegex(ValueError, 'Restore'):
                            verify_appimage_tools(directory)

    def test_library_closure_paths_and_missing_libraries(self):
        self.assertEqual(library_paths('''linux-vdso.so.1 (0x123)
 libgtk-3.so.0 => /lib/x86_64-linux-gnu/libgtk-3.so.0 (0x456)
 /lib64/ld-linux-x86-64.so.2 (0x789)
'''), {'/lib/x86_64-linux-gnu/libgtk-3.so.0', '/lib64/ld-linux-x86-64.so.2'})
        with self.assertRaisesRegex(ValueError, 'Unresolved'):
            library_paths('libsecret-1.so.0 => not found')
        for name in ('libc.so.6', 'libm.so.6', 'ld-linux-x86-64.so.2', 'libGL.so.1'):
            self.assertIsNotNone(HOST_LIBRARIES.fullmatch(name))
        self.assertIsNone(HOST_LIBRARIES.fullmatch('libgtk-3.so.0'))

    def test_host_graphics_stack_is_never_bundled(self):
        # The host EGL driver links these; Fedora 44 Mesa needs wl_fixes_interface.
        for name in ('libwayland-client.so.0', 'libwayland-cursor.so.0', 'libwayland-egl.so.1',
                     'libwayland-server.so.0', 'libgbm.so.1', 'libdrm.so.2',
                     'libdrm_amdgpu.so.1', 'libdrm_intel.so.1'):
            with self.subTest(name=name):
                self.assertIsNotNone(HOST_LIBRARIES.fullmatch(name), f'{name} would be bundled')
        for name in ('libepoxy.so.0', 'libgtk-3.so.0', 'libgdk-3.so.0', 'libstdc++.so.6',
                     'libcurl.so.4', 'libffi.so.8', 'libnss3.so', 'libwayland.so.0',
                     'libdrmfixture.so.1', 'libgbmfixture.so.1'):
            with self.subTest(name=name):
                self.assertIsNone(HOST_LIBRARIES.fullmatch(name), f'{name} would be left to the host')


if __name__ == '__main__':
    unittest.main()
