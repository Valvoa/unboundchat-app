#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Build Linux packages offline from their distro-specific payloads."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tool/linux'))
from package_deb import (APP_ID, apparmor_load_script, apparmor_unload_script,
                         normalize_package_modes, validate_bundle_entries,
                         validate_package_modes, write_file)
from verify_browser_runtime import verify_bundle
from collect_libraries import HOST_LIBRARIES

APPIMAGE_PINS = ROOT / 'tool/linux/appimage_tools.json'

DEFAULT_APPIMAGE_TOOLS = str(Path.home() / '.local/share/unboundchat-tools/appimage')
# Library capabilities are shared by Fedora and openSUSE, unlike their RPM names.
RPM_REQUIRES = (
    'libgtk-3.so.0()(64bit)', 'libayatana-appindicator3.so.1()(64bit)',
    'libkeybinder-3.0.so.0()(64bit)', 'libsecret-1.so.0()(64bit)',
    'libcurl.so.4()(64bit)', 'liblzma.so.5()(64bit)',
    'libgstreamer-1.0.so.0()(64bit)', 'libgstbase-1.0.so.0()(64bit)',
    '(gstreamer1-plugins-good or gstreamer-plugins-good)',
    '(gstreamer1-libav or gstreamer-plugins-libav)',
    'libnss3.so()(64bit)', 'libnspr4.so()(64bit)',
    'libatk-bridge-2.0.so.0()(64bit)', 'libatspi.so.0()(64bit)',
    'libcups.so.2()(64bit)', 'libxkbcommon.so.0()(64bit)',
    'libXdamage.so.1()(64bit)', 'libXfixes.so.3()(64bit)',
    'libXrandr.so.2()(64bit)', 'libgbm.so.1()(64bit)', 'libasound.so.2()(64bit)',
    # libepoxy loads these at runtime, outside the ELF dependency scanner.
    'libEGL.so.1()(64bit)', 'libGLESv2.so.2()(64bit)', 'libGL.so.1()(64bit)',
    'ca-certificates', '(google-noto-sans-fonts or noto-sans-fonts)',
    '(google-noto-sans-cjk-fonts or noto-sans-cjk-fonts)',
    '(google-noto-color-emoji-fonts or noto-coloremoji-fonts)',
    '(NetworkManager or NetworkManager-daemon)',
    '(apparmor-parser >= 4.0 if apparmor)', 'desktop-file-utils',
    'speech-dispatcher', '(speech-dispatcher-espeak-ng or speech-dispatcher-module-espeak)',
    'pulseaudio-utils',
    '(ffmpeg or ffmpeg-free)', 'util-linux',
)


def rpm_version(version):
    match = re.fullmatch(r'([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+)', version)
    if not match:
        raise ValueError('Expected pubspec version X.Y.Z+BUILD.')
    return match.groups()


def desktop_entry(exec_path='/opt/unboundchat/unboundchat'):
    return f'''[Desktop Entry]
Type=Application
Name=UnboundChat
Exec={exec_path} %U
Icon={APP_ID}
Terminal=false
StartupNotify=true
StartupWMClass={APP_ID}
Categories=Network;InstantMessaging;
MimeType=x-scheme-handler/unboundchat;
'''


def app_run():
    return '''#!/bin/sh
set -eu
APPDIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# The app hands every child the caller's library path back
# (linux/runner/appimage_environment.cc); only this process uses the bundle.
unset UNBOUNDCHAT_HOST_LD_LIBRARY_PATH
if [ -n "${LD_LIBRARY_PATH+set}" ]; then
  export UNBOUNDCHAT_HOST_LD_LIBRARY_PATH="$LD_LIBRARY_PATH"
fi
export UNBOUNDCHAT_APPIMAGE_ENV=1
# GTK finds the MIME database through the system data dirs: keep them in a set value.
case ${XDG_DATA_DIRS-} in
  '') unset XDG_DATA_DIRS ;;
  *)
    for unboundchat_xdg_dir in /usr/local/share /usr/share; do
      case ":$XDG_DATA_DIRS:" in
        *":$unboundchat_xdg_dir:"* | *":$unboundchat_xdg_dir/:"*) ;;
        *) XDG_DATA_DIRS="$XDG_DATA_DIRS:$unboundchat_xdg_dir" ;;
      esac
    done
    unset unboundchat_xdg_dir
    export XDG_DATA_DIRS ;;
esac
export LD_LIBRARY_PATH="$APPDIR/opt/unboundchat/lib:$APPDIR/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec "$APPDIR/opt/unboundchat/unboundchat" "$@"
'''


def crash_handler_launcher():
    """Sentry's crash handler is the one child that needs the bundled libcurl.

    sentry_flutter tries $appDir/crashpad_handler before lib/crashpad_handler.
    exec keeps the PID and open descriptors for crashpad's client handshake.
    """
    return '''#!/bin/sh
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
APPDIR=$(CDPATH= cd -- "$HERE/../.." && pwd)
export LD_LIBRARY_PATH="$HERE/lib:$APPDIR/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec "$HERE/lib/crashpad_handler" "$@"
'''


def refuse_host_libraries(appdir):
    """Stop a stale libraries directory from bundling the host graphics stack.

    Only the loader's library directories count: Chromium's private copies
    under data/browser are found through its own RUNPATH.
    """
    for directory in ('usr/lib', 'opt/unboundchat/lib'):
        for path in sorted((appdir / directory).rglob('*')):
            if HOST_LIBRARIES.fullmatch(path.name):
                raise ValueError(f'AppImage bundles a host-owned library: '
                                 f'{path.relative_to(appdir).as_posix()}. Rebuild the '
                                 f'libraries with tool/linux_packaging/collect_libraries.py.')


def elf_soname(readelf_output):
    match = re.search(r'\(SONAME\).*\[([A-Za-z0-9_.+-]+)\]', readelf_output)
    return match[1] if match else None


def bundled_sonames(application):
    names = set()
    for path in application.rglob('*'):
        if not path.is_file():
            continue
        with path.open('rb') as stream:
            if stream.read(4) != b'\x7fELF':
                continue
        result = subprocess.run(['readelf', '-d', str(path)],
                                capture_output=True, text=True, check=True)
        name = elf_soname(result.stdout)
        if name:
            names.add(name)
        elif '.so' in path.name:
            names.add(path.name)
    return names


def rpm_spec(version, private_sonames=()):
    upstream, build = rpm_version(version)
    requires = '\n'.join(f'Requires: {value}' for value in RPM_REQUIRES)
    # Private DSOs satisfy this bundle's links but cannot satisfy system RPMs.
    # Leave the ELF scanner enabled for every external symbol-version need.
    names = sorted(private_sonames)
    if any(not re.fullmatch(r'[A-Za-z0-9._+-]+', name) for name in names):
        raise ValueError('Invalid RPM library name.')
    private = '|'.join(re.escape(name) for name in names)
    private_filter = (f'%global __requires_exclude ^({private})([(].*[)])?$'
                      if private else '')
    return f'''Name: unboundchat
Version: {upstream}
Release: {build}
Summary: UnboundChat private AI chat application
License: LicenseRef-Proprietary
URL: https://unboundchat.net
BuildArch: x86_64
{requires}
Recommends: gnome-keyring
# Already built and signed off as a Flutter bundle. Never strip its libraries
# or run distro buildroot mutators on the pinned Chromium payload.
%global __os_install_post %{{nil}}
%global _build_id_links none
%global __provides_exclude_from ^/opt/unboundchat/.*$
{private_filter}

%description
Private Linux desktop AI chat application with an app-owned sandboxed browser
runtime, desktop integration and offline speech through Speech Dispatcher.

%prep
%build
%install
mkdir -p "$RPM_BUILD_ROOT"
cp -a "$UNBOUND_RPM_PAYLOAD/." "$RPM_BUILD_ROOT/"

%post
{apparmor_load_script()}update-desktop-database -q

%preun
{apparmor_unload_script('[ "$1" = 0 ]')}
%postun
if [ "$1" = 0 ] && command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q
fi

%files
%defattr(-,root,root,-)
/opt/unboundchat
/usr/share/applications/{APP_ID}.desktop
/usr/share/icons/hicolor/512x512/apps/{APP_ID}.png
%config(noreplace) /etc/apparmor.d/unboundchat-browser
'''


def unique_pin_keys(pairs):
    """Reject duplicate keys at every depth, including identical values."""
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f'duplicate_appimage_pin_key: {key}')
        result[key] = value
    return result


def verify_appimage_tools(directory):
    """Fail closed before executing either pinned tool; accept exact basenames."""
    try:
        expected = json.loads(APPIMAGE_PINS.read_text(), object_pairs_hook=unique_pin_keys)['tools']
        if not isinstance(expected, dict):
            raise ValueError('Expected a tool map.')
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise ValueError(f'Invalid AppImage repository pins: {APPIMAGE_PINS}: {error}. '
                         'Restore tool/linux/appimage_tools.json from the reviewed repository.') from error
    paths = []
    for name in ('appimagetool-x86_64.AppImage', 'runtime-x86_64'):
        path = directory / name
        if name not in expected:
            raise ValueError(f'Missing repository pin for {name}. Restore {APPIMAGE_PINS}.')
        if not path.is_file():
            raise ValueError(f'Missing pinned AppImage tool: {path}. Restore it from '
                             f'the upstream source in {APPIMAGE_PINS}.')
        pin = expected[name]
        if (not isinstance(pin, dict) or
                not re.fullmatch(r'[0-9a-f]{64}', str(pin.get('sha256', '')))):
            raise ValueError(f'Invalid repository pin for {name}. Restore {APPIMAGE_PINS}.')
        if file_digest(path) != pin['sha256']:
            raise ValueError(f'AppImage tool checksum mismatch: {name} ({path}). '
                             f'Restore the upstream bytes pinned in {APPIMAGE_PINS}.')
        paths.append(path)
    return paths


def file_digest(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(chunk)
    return value.hexdigest()


def stage_bundle(bundle, payload):
    """Install a Flutter bundle and its desktop integration into a payload."""
    validate_bundle_entries(bundle)
    if not (bundle / 'unboundchat').is_file():
        raise ValueError('Missing Flutter bundle binary.')
    shutil.copytree(bundle, payload / 'opt/unboundchat')
    write_file(payload / f'usr/share/applications/{APP_ID}.desktop', desktop_entry())
    icon = payload / f'usr/share/icons/hicolor/512x512/apps/{APP_ID}.png'
    icon.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(['ffmpeg', '-nostdin', '-hide_banner', '-loglevel', 'error',
                    '-i', str(ROOT / 'assets/icons/logo.png'),
                    '-vf', 'scale=512:512:flags=lanczos', '-frames:v', '1',
                    '-threads', '1', '-update', '1', str(icon)], check=True)
    profile = payload / 'etc/apparmor.d/unboundchat-browser'
    profile.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(ROOT / 'linux/packaging/unboundchat-browser.apparmor', profile)
    normalize_package_modes(payload)


def validate_payload(payload):
    validate_bundle_entries(payload)
    validate_package_modes(payload)
    verify_bundle(payload / 'opt/unboundchat/data/browser')
    desktop = payload / f'usr/share/applications/{APP_ID}.desktop'
    if desktop.read_text() != desktop_entry():
        raise ValueError('Packaged desktop integration changed; review portable desktop entry.')
    subprocess.run(['desktop-file-validate', str(desktop)], check=True)


def build_rpm(top, version):
    application = top / 'SOURCES/payload/opt/unboundchat'
    for directory in ('BUILD', 'BUILDROOT', 'RPMS', 'SPECS', 'SRPMS', 'tmp'):
        (top / directory).mkdir()
    spec = top / 'SPECS/unboundchat.spec'
    spec.write_text(rpm_spec(version, bundled_sonames(application)))
    temporary_scripts = top / 'tmp'
    # RPM expands percent expressions in command-line macro values too.
    topdir = str(top).replace('%', '%%')
    tmppath = str(temporary_scripts).replace('%', '%%')
    subprocess.run(['rpmbuild', '-bb', '--define', f'_topdir {topdir}',
                    '--define', f'_tmppath {tmppath}',
                    '--define', '_smp_mflags -j2',
                    '--define', '_smp_ncpus_max 2',
                    '--define', '_binary_payload w2T2.xzdio',
                    str(spec)], check=True,
                   env={**os.environ, 'TMPDIR': str(temporary_scripts),
                        'UNBOUND_RPM_PAYLOAD': str(top / 'SOURCES/payload')})
    return next((top / 'RPMS/x86_64').glob('*.rpm'))


def validate_fedora_rpm(rpm):
    requirements = subprocess.check_output(['rpm', '-qpR', str(rpm)], text=True)
    if 'CURL_OPENSSL_4' in requirements:
        raise ValueError('Fedora RPM carries the incompatible CURL_OPENSSL_4 requirement.')


def validate_fedora_tree(root, kind):
    """Check container output after exit, before reading or copying its files."""
    if ('..' in root.parts or
            any(parent.is_symlink() for parent in reversed(root.absolute().parents)) or
            not stat.S_ISDIR(root.lstat().st_mode)):
        raise ValueError(f'Unsafe Fedora {kind} path.')
    for path in root.rglob('*'):
        mode = path.lstat().st_mode
        if not (stat.S_ISDIR(mode) or stat.S_ISREG(mode)):
            raise ValueError(f'Unsafe Fedora {kind} path.')


def copy_fedora_evidence(source, output):
    validate_fedora_tree(source, 'evidence')
    symbols = source / 'symbols'
    provenance = source / 'provenance'
    files = [provenance / name for name in ('sentry-native.txt', 'runtime-versions.json')]
    if not symbols.is_dir() or not all(path.is_file() for path in files):
        raise ValueError('Incomplete Fedora build evidence.')
    target = output / 'provenance'
    target.mkdir(parents=True, exist_ok=True)
    for path in files:
        shutil.copy2(path, target / path.name, follow_symlinks=False)
    shutil.copytree(symbols, output / 'symbols', symlinks=True)


def write_fedora_manifest(application, version):
    manifest = application / 'data/package-manifest.json'
    if manifest.exists():
        raise ValueError('Unexpected manifest in Fedora build output.')
    commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
    dirty = bool(subprocess.check_output(['git', 'status', '--porcelain'], cwd=ROOT, text=True))
    files = {path.relative_to(application).as_posix(): file_digest(path)
             for path in sorted(application.rglob('*')) if path.is_file()}
    write_file(manifest, json.dumps({
        'version': version, 'sourceCommit': commit, 'sourceDirty': dirty,
        'diagnostic': False, 'architecture': 'amd64', 'files': files,
    }, indent=2) + '\n')


def build_fedora_rpm(top, bundle, version):
    validate_fedora_tree(bundle, 'bundle')
    if not (bundle / 'lib/libapp.so').is_file():
        raise ValueError('Release packaging requires an AOT build.')
    if (bundle / 'data/flutter_assets/kernel_blob.bin').exists():
        raise ValueError('Release bundle contains debug assets.')
    identity = json.loads((bundle / 'data/flutter_assets/version.json').read_text())
    if f"{identity['version']}+{identity['build_number']}" != version:
        raise ValueError('Fedora payload version differs from pubspec.')
    payload = top / 'SOURCES/payload'
    stage_bundle(bundle, payload)
    validate_payload(payload)
    write_fedora_manifest(payload / 'opt/unboundchat', version)
    rpm = build_rpm(top, version)
    validate_fedora_rpm(rpm)
    return rpm


def package(output, *, libraries=None, deb=None, bundle=None, fedora_bundle=None,
            appimage_only=False, tools=None):
    version = re.search(r'^version: (.+)$', (ROOT / 'pubspec.yaml').read_text(), re.M)[1]
    rpm_version(version)
    rpm_only = fedora_bundle is not None and deb is None and bundle is None
    if not rpm_only and libraries is None:
        raise ValueError('Missing AppImage libraries.')
    if not rpm_only:
        appimagetool, runtime = verify_appimage_tools(tools or Path(
            os.environ.get('UNBOUND_APPIMAGE_TOOLS', DEFAULT_APPIMAGE_TOOLS)))
    output.mkdir(parents=True, exist_ok=True)
    rpm_name = f'UnboundChat-{version}-x86_64.rpm'
    appimage_name = f'UnboundChat-{version}-x86_64.AppImage'
    names = ([rpm_name] if rpm_only else [appimage_name] if appimage_only
             else [rpm_name, appimage_name])
    if any((output / name).exists() for name in names):
        raise ValueError('Package output already exists.')
    with tempfile.TemporaryDirectory(prefix='.linux-formats-', dir=output) as temporary:
        stage = Path(temporary)
        if fedora_bundle is not None:
            rpm = build_fedora_rpm(stage / 'fedora', fedora_bundle, version)
        if rpm_only:
            shutil.copy2(rpm, output / rpm_name)
            print(f'Created {output / rpm_name}')
            return
        top = stage / 'rpm'
        payload = top / 'SOURCES/payload'
        payload.mkdir(parents=True)
        if deb:
            actual = subprocess.check_output(['dpkg-deb', '-f', str(deb), 'Version'], text=True).strip()
            if actual != version:
                raise ValueError('Debian payload version differs from pubspec.')
            subprocess.run(['dpkg-deb', '-x', str(deb), str(payload)], check=True)
        else:
            stage_bundle(bundle, payload)
        validate_payload(payload)
        if fedora_bundle is None and not appimage_only:
            rpm = build_rpm(top, version)
        appdir = stage / 'UnboundChat.AppDir'
        appdir.mkdir()
        shutil.copytree(payload / 'opt', appdir / 'opt')
        shutil.copytree(payload / 'usr', appdir / 'usr')
        write_file(appdir / 'AppRun', app_run(), 0o755)
        # AppImage integration substitutes the portable entrypoint for /opt.
        portable_desktop = desktop_entry('unboundchat')
        write_file(appdir / f'{APP_ID}.desktop', portable_desktop)
        write_file(appdir / f'usr/share/applications/{APP_ID}.desktop', portable_desktop)
        shutil.copytree(libraries, appdir / 'usr/lib', ignore=shutil.ignore_patterns('licenses'))
        shutil.copytree(libraries / 'licenses',
                        appdir / 'usr/share/doc/unboundchat/appimage-libraries')
        refuse_host_libraries(appdir)
        application = appdir / 'opt/unboundchat'
        if not (application / 'lib/crashpad_handler').is_file():
            raise ValueError('Missing Sentry crash handler: opt/unboundchat/lib/crashpad_handler.')
        if (application / 'crashpad_handler').exists():
            raise ValueError('Payload already has opt/unboundchat/crashpad_handler; '
                             'the AppImage owns that launcher.')
        write_file(application / 'crashpad_handler', crash_handler_launcher(), 0o755)
        icon = appdir / f'{APP_ID}.png'
        shutil.copy2(appdir / f'usr/share/icons/hicolor/512x512/apps/{APP_ID}.png', icon)
        shutil.copy2(appdir / f'usr/share/icons/hicolor/512x512/apps/{APP_ID}.png', appdir / '.DirIcon')
        for size in (128, 256):
            sized_icon = appdir / f'usr/share/icons/hicolor/{size}x{size}/apps/{APP_ID}.png'
            sized_icon.parent.mkdir(parents=True, exist_ok=True)
            subprocess.run(['ffmpeg', '-nostdin', '-hide_banner', '-loglevel', 'error',
                            '-i', str(ROOT / 'assets/icons/logo.png'),
                            '-vf', f'scale={size}:{size}:flags=lanczos', '-frames:v', '1',
                            '-threads', '1', '-update', '1', str(sized_icon)], check=True)
        subprocess.run(['desktop-file-validate', str(appdir / f'{APP_ID}.desktop')], check=True)
        normalize_package_modes(appdir)
        validate_package_modes(appdir)
        # Never download a runtime, invoke FUSE, or create caches outside staging.
        env = {**os.environ, 'ARCH': 'x86_64', 'TMPDIR': str(stage),
               'XDG_CACHE_HOME': str(stage / 'cache'), 'SOURCE_DATE_EPOCH': '0'}
        appimage = stage / appimage_name
        subprocess.run([str(appimagetool), '--appimage-extract-and-run',
                        '--runtime-file', str(runtime), '--no-appstream',
                        '--mksquashfs-opt=-processors', '--mksquashfs-opt=2',
                        str(appdir), str(appimage)], env=env, check=True)
        if not appimage_only:
            shutil.copy2(rpm, output / rpm_name)
        shutil.copy2(appimage, output / appimage_name)
    for name in names:
        print(f'Created {output / name}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check-tools', action='store_true')
    inputs = parser.add_mutually_exclusive_group()
    inputs.add_argument('--deb', type=Path)
    inputs.add_argument('--diagnostic-bundle', type=Path)
    inputs.add_argument('--fedora-bundle', type=Path)
    inputs.add_argument('--fedora-evidence', type=Path)
    parser.add_argument('--output', type=Path)
    parser.add_argument('--libraries', type=Path)
    args = parser.parse_args()
    if 'UNBOUND_LINUX_RPM_BUNDLE' in os.environ and not args.fedora_bundle:
        parser.error('UNBOUND_LINUX_RPM_BUNDLE requires --fedora-bundle.')
    if args.check_tools:
        verify_appimage_tools(Path(os.environ.get('UNBOUND_APPIMAGE_TOOLS', DEFAULT_APPIMAGE_TOOLS)))
        for command in ('rpm', 'rpmbuild', 'readelf', 'desktop-file-validate', 'ffmpeg', 'dpkg-deb'):
            if not shutil.which(command):
                raise SystemExit(f'Missing Linux packaging tool: {command}')
        print('Linux packaging tools verified (AppImage tool and runtime SHA-256 match).')
        sys.exit(0)
    if args.fedora_evidence or args.fedora_bundle:
        if not args.output or args.libraries:
            parser.error('Fedora inputs need --output and do not use --libraries')
        if args.fedora_evidence:
            copy_fedora_evidence(args.fedora_evidence, args.output.resolve())
        else:
            package(args.output.resolve(), fedora_bundle=args.fedora_bundle)
        sys.exit(0)
    if not args.output or not args.libraries or not (args.deb or args.diagnostic_bundle):
        parser.error('--output, --libraries and one payload input are required')
    package(args.output.resolve(), libraries=args.libraries.resolve(),
            deb=args.deb.resolve() if args.deb else None,
            bundle=args.diagnostic_bundle.resolve() if args.diagnostic_bundle else None,
            appimage_only=os.environ.get('UNBOUND_LINUX_APPIMAGE_ONLY') == '1')
