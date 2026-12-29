#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Package a prepared Linux Flutter bundle without changing the host system."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import shlex
import stat
import subprocess
import tempfile
import textwrap

from verify_browser_runtime import verify_bundle

ROOT = Path(__file__).resolve().parents[2]
APP_ID = 'com.marko.unboundchat'
DEPENDENCIES = (
    'libgtk-3-0t64, libayatana-appindicator3-1, libkeybinder-3.0-0, '
    'libsecret-1-0, libcurl4t64, liblzma5, '
    'libgstreamer1.0-0, libgstreamer-plugins-base1.0-0, '
    'gstreamer1.0-plugins-good, gstreamer1.0-libav, '
    'libnss3, libnspr4, libatk-bridge2.0-0t64, libatspi2.0-0t64, '
    'libcups2t64, libxkbcommon0, libxdamage1, libxfixes3, libxrandr2, '
    'libgbm1, libasound2t64, '
    # libepoxy opens the graphics loaders at runtime.
    'libegl1, libgles2, libgl1, '
    'ca-certificates, fonts-noto-core, '
    'fonts-noto-cjk, fonts-noto-color-emoji, network-manager, '
    'apparmor (>= 4.0), desktop-file-utils, speech-dispatcher, '
    'speech-dispatcher-espeak-ng, pulseaudio-utils, ffmpeg, util-linux, mount'
)


def write_file(path, text, mode=0o644):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(mode)


# These are public installed assets, never user data or build credentials.
RUNTIME_EXECUTABLES = (
    'unboundchat', 'data/browser/runtime/bin/node',
    'data/browser/launch.sh', 'data/browser/chromium.sh',
    'data/browser/chromium/chrome-headless-shell-linux64/chrome-headless-shell',
)


def validate_bundle_entries(bundle: Path):
    root = bundle.resolve()
    for path in bundle.rglob('*'):
        mode = path.lstat().st_mode
        if stat.S_ISLNK(mode):
            try:
                target = path.resolve(strict=True)
            except (OSError, RuntimeError):
                raise SystemExit('Invalid bundle symlink.') from None
            # Keep copytree's existing file-link dereference behavior, but never
            # import outside files or traverse directory links/cycles.
            if not target.is_relative_to(root) or not target.is_file():
                raise SystemExit('Unsupported bundle symlink.')
        elif not (stat.S_ISREG(mode) or stat.S_ISDIR(mode)):
            raise SystemExit('Unsupported bundle file type.')


def normalize_package_modes(stage: Path):
    for path in [stage, *stage.rglob('*')]:
        mode = path.lstat().st_mode
        if stat.S_ISDIR(mode):
            path.chmod(0o755)
        elif stat.S_ISREG(mode):
            path.chmod(0o755 if mode & 0o111 else 0o644)
        else:
            raise SystemExit('Unsupported package file type.')


def validate_package_modes(stage: Path):
    for path in [stage, *stage.rglob('*')]:
        mode = path.lstat().st_mode
        allowed = (0o755,) if stat.S_ISDIR(mode) else (0o644, 0o755)
        if not (stat.S_ISDIR(mode) or stat.S_ISREG(mode)) or stat.S_IMODE(mode) not in allowed:
            raise SystemExit('Invalid public package permission.')
    for relative in RUNTIME_EXECUTABLES:
        if stat.S_IMODE((stage / 'opt/unboundchat' / relative).stat().st_mode) != 0o755:
            raise SystemExit('Required runtime is not executable.')


APPARMOR_PROFILE = '/etc/apparmor.d/unboundchat-browser'


def apparmor_load_script():
    """Shell for DEB postinst and RPM %post; AppArmor never fails the install.

    Debian's dh_apparmor pattern. Containers on an AppArmor host share the
    kernel flag in /sys but often lack securityfs, so a present parser can still
    fail; aa-enabled checks the policy interface itself. Any parser failure
    keeps the parser's own diagnostic, adds one reason line and continues: on a
    real host the profile loads from /etc/apparmor.d at the next boot.
    """
    return f'''unboundchat_apparmor=no
if command -v aa-enabled >/dev/null 2>&1; then
  if aa-enabled --quiet; then
    unboundchat_apparmor=yes
  fi
elif [ -r /sys/module/apparmor/parameters/enabled ] &&
    [ "$(cat /sys/module/apparmor/parameters/enabled)" = Y ]; then
  unboundchat_apparmor=yes
fi
if [ "$unboundchat_apparmor" = yes ]; then
  if command -v apparmor_parser >/dev/null 2>&1; then
    unboundchat_status=0
    apparmor_parser -r -T -W {APPARMOR_PROFILE} || unboundchat_status=$?
    if [ "$unboundchat_status" -ne 0 ]; then
      echo "unboundchat: apparmor_parser could not load the browser profile (exit $unboundchat_status); the agent browser may not start until it loads (next boot, or: sudo apparmor_parser -r {APPARMOR_PROFILE})" >&2
    fi
  else
    echo 'unboundchat: AppArmor is enabled but apparmor_parser is missing; the browser profile is not loaded' >&2
  fi
fi
'''


def apparmor_unload_script(removal_test):
    """Shell for DEB prerm and RPM %preun; a failed unload never blocks removal.

    `removal_test` is the shell test for a real removal (not an upgrade). An
    edited or deleted conffile makes `apparmor_parser -R` fail; that must warn,
    not leave a package that only `--noscripts` can remove.
    """
    return f'''if {removal_test} && [ -r /sys/kernel/security/apparmor/profiles ] &&
    grep -q '^unboundchat-browser ' /sys/kernel/security/apparmor/profiles; then
  if command -v apparmor_parser >/dev/null 2>&1; then
    unboundchat_status=0
    apparmor_parser -R {APPARMOR_PROFILE} || unboundchat_status=$?
    if [ "$unboundchat_status" -ne 0 ]; then
      echo "unboundchat: apparmor_parser could not unload the browser profile (exit $unboundchat_status); removal continues and the kernel keeps the profile until the next restart" >&2
    fi
  else
    echo 'unboundchat: AppArmor is enabled but apparmor_parser is missing; the browser profile is not unloaded' >&2
  fi
fi
'''


def postinst_script(application: Path):
    # Embed only directories shipped by this package. Do not walk the installed
    # tree, which could contain unrelated files or attacker-controlled links.
    directories = ['/opt/unboundchat'] + [
        '/opt/unboundchat/' + str(path.relative_to(application))
        for path in sorted(application.rglob('*')) if path.is_dir()
    ]
    arguments = ' '.join(shlex.quote(path) for path in directories)
    return """#!/bin/sh
set -eu
if [ "$1" = configure ]; then
  # dpkg retains modes of existing directories on upgrade. Validate all owned
  # paths and parents before normalizing any mode; /opt is the trusted boundary.
  if [ -L /opt ] || [ ! -d /opt ]; then
    echo 'Unsafe application directory boundary.' >&2
    exit 1
  fi
  set -- DIRECTORY_ARGUMENTS
  for directory do
    if [ -L "$directory" ] || [ ! -d "$directory" ]; then
      echo 'Unsafe package-owned application directory.' >&2
      exit 1
    fi
  done
  for directory do
    chmod 0755 -- "$directory"
  done
APPARMOR_LOAD  update-desktop-database -q
fi
""".replace('APPARMOR_LOAD', textwrap.indent(apparmor_load_script(), '  ')).replace(
        # Last, so shipped directory names are never rewritten.
        'DIRECTORY_ARGUMENTS', arguments)


def package(bundle: Path, output: Path, diagnostic: bool):
    if output.exists():
        raise SystemExit('Output already exists; choose a new package path.')
    for relative in ['unboundchat', 'lib/libflutter_linux_gtk.so',
                     'data/browser/runtime/bin/node', 'data/browser/driver.mjs',
                     'data/browser/sandbox.mjs', 'data/browser/code_process_owner.mjs',
                     'data/browser/chromium/chrome-headless-shell-linux64/chrome-headless-shell']:
        if not (bundle / relative).is_file():
            raise SystemExit(f'Incomplete application bundle: {relative}')
    if not diagnostic and not (bundle / 'lib/libapp.so').is_file():
        raise SystemExit('Release packaging requires an AOT build; use --diagnostic for local trials.')
    if not diagnostic and (bundle / 'data/flutter_assets/kernel_blob.bin').exists():
        raise SystemExit('Release bundle contains debug assets; rebuild with a clean asset directory.')
    validate_bundle_entries(bundle)
    verify_bundle(bundle / 'data/browser')
    version_match = re.search(r'^version: ([0-9]+\.[0-9]+\.[0-9]+\+[0-9]+)$',
                              (ROOT / 'pubspec.yaml').read_text(), re.MULTILINE)
    if not version_match:
        raise SystemExit('App version is missing or invalid.')
    version = version_match.group(1)
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='unboundchat-deb-', dir=output.parent) as temporary:
        stage = Path(temporary)
        stage.chmod(0o755)
        application = stage / 'opt/unboundchat'
        shutil.copytree(bundle, application)
        application.chmod(0o755)
        verify_bundle(application / 'data/browser')
        source_head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
        dirty = bool(subprocess.check_output(['git', 'status', '--porcelain'], cwd=ROOT, text=True))
        if dirty and not diagnostic:
            raise SystemExit('Release packaging requires a clean source checkout.')
        files = {}
        for path in sorted(application.rglob('*')):
            if path.is_file():
                files[str(path.relative_to(application))] = hashlib.sha256(path.read_bytes()).hexdigest()
        manifest = json.dumps({
            'version': version, 'sourceCommit': source_head, 'sourceDirty': dirty,
            'diagnostic': diagnostic, 'architecture': 'amd64', 'files': files,
        }, indent=2) + '\n'
        write_file(application / 'data/package-manifest.json', manifest)
        write_file(stage / f'usr/share/applications/{APP_ID}.desktop', f'''[Desktop Entry]
Type=Application
Name=UnboundChat
Exec=/opt/unboundchat/unboundchat %U
Icon={APP_ID}
Terminal=false
StartupNotify=true
StartupWMClass={APP_ID}
Categories=Network;InstantMessaging;
MimeType=x-scheme-handler/unboundchat;
''')
        icon = stage / f'usr/share/icons/hicolor/512x512/apps/{APP_ID}.png'
        icon.parent.mkdir(parents=True, exist_ok=True)
        # ffmpeg is already part of the checked-in Linux build toolchain.
        # 1024x1024/apps is not a registered hicolor directory on normal desktops.
        subprocess.run([
            'ffmpeg', '-nostdin', '-hide_banner', '-loglevel', 'error',
            '-i', str(ROOT / 'assets/icons/logo.png'),
            '-vf', 'scale=512:512:flags=lanczos', '-frames:v', '1',
            '-threads', '1', '-update', '1', str(icon),
        ], check=True)
        profile = stage / 'etc/apparmor.d/unboundchat-browser'
        profile.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / 'linux/packaging/unboundchat-browser.apparmor', profile)
        size = sum(path.stat().st_size for path in stage.rglob('*') if path.is_file())
        write_file(stage / 'DEBIAN/control', f'''Package: unboundchat
Version: {version}
Section: net
Priority: optional
Architecture: amd64
Maintainer: UnboundChat
Installed-Size: {(size + 1023) // 1024}
Depends: {DEPENDENCIES}
Recommends: gnome-keyring
Description: UnboundChat private AI chat application
 Linux desktop application with a sandboxed, app-owned browser runtime.
''')
        write_file(stage / 'DEBIAN/conffiles', '/etc/apparmor.d/unboundchat-browser\n')
        write_file(stage / 'DEBIAN/postinst', postinst_script(application), 0o755)
        write_file(stage / 'DEBIAN/prerm', '#!/bin/sh\nset -eu\n'
                   + apparmor_unload_script('[ "$1" = remove ]'), 0o755)
        write_file(stage / 'DEBIAN/postrm', '''#!/bin/sh
set -eu
if [ "$1" = remove ] || [ "$1" = purge ]; then
  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database -q
  fi
fi
''', 0o755)
        normalize_package_modes(stage)
        validate_package_modes(stage)
        subprocess.run(['dpkg-deb', '--root-owner-group', '--build', str(stage), str(output)], check=True)
        # Compilation on Ubuntu 24.04 does not prove the package can install
        # on the builder's Ubuntu release. Resolve the actual artifact without
        # installing anything, and reject plans that would remove host packages.
        subprocess.run(['apt-get', '--simulate', '--no-remove', 'install',
                        str(output.resolve())], check=True)
    output.with_suffix('.manifest.json').write_text(manifest)
    digest = hashlib.sha256(output.read_bytes()).hexdigest()
    output.with_suffix(output.suffix + '.sha256').write_text(f'{digest}  {output.name}\n')
    print(f'Created {output}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--diagnostic', action='store_true')
    args = parser.parse_args()
    package(args.bundle.resolve(), args.output.resolve(), args.diagnostic)
