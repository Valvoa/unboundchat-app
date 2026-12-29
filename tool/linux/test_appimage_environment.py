# SPDX-License-Identifier: MIT
"""The AppImage keeps its bundle for itself and gives children the caller's path.

Runs the real AppRun (tool/linux_packaging/package.py) and the real restore
(linux/runner/appimage_environment.cc) with the system C++ compiler. No FUSE,
no container and no Flutter build.
"""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
RUNNER = ROOT / 'linux/runner'
sys.path.insert(0, str(ROOT / 'tool/linux_packaging'))
import package  # noqa: E402  (needs the path above)

PRIVATE = ('UNBOUNDCHAT_APPIMAGE_ENV', 'UNBOUNDCHAT_HOST_LD_LIBRARY_PATH')

# Restore, load a bundled module by bare name, then start a child with this
# process's environment: the way GIO launches the default browser.
DRIVER = r'''
#include <dlfcn.h>
#include <spawn.h>
#include <stdio.h>
#include <sys/wait.h>

#include "appimage_environment.h"

extern "C" int fixture_early();
extern char** environ;

int main() {
  restore_appimage_host_environment();
  if (fixture_early() != 1) return 10;
  void* late = dlopen("libfixture_late.so", RTLD_NOW);
  if (late == nullptr) {
    fprintf(stderr, "late dlopen: %s\n", dlerror());
    return 11;
  }
  auto value = reinterpret_cast<int (*)()>(dlsym(late, "fixture_late"));
  if (value == nullptr || value() != 2) return 12;
  char env[] = "/usr/bin/env";
  char* arguments[] = {env, nullptr};
  pid_t child;
  if (posix_spawn(&child, env, nullptr, nullptr, arguments, environ) != 0) return 13;
  int status;
  if (waitpid(child, &status, 0) != child || !WIFEXITED(status)) return 14;
  return WEXITSTATUS(status);
}
'''


def compiler():
    found = shutil.which('c++')
    if not found:
        raise AssertionError('test_appimage_environment requires c++ (the system C++ compiler).')
    return found


class AppImageEnvironmentTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        (ROOT / 'build').mkdir(exist_ok=True)
        cls.folder = Path(tempfile.mkdtemp(dir=ROOT / 'build', prefix='appimage env '))
        # Runs even when a compile below fails.
        cls.addClassCleanup(shutil.rmtree, cls.folder, ignore_errors=True)
        cls.appdir = cls.folder / 'UnboundChat.AppDir'
        usr_lib = cls.appdir / 'usr/lib'
        app_lib = cls.appdir / 'opt/unboundchat/lib'
        usr_lib.mkdir(parents=True)
        app_lib.mkdir(parents=True)
        cxx = compiler()
        flags = ['-std=c++17', '-Wall', '-Wextra', '-Werror']

        def build(arguments):
            result = subprocess.run([cxx, *flags, *arguments], capture_output=True, text=True)
            if result.returncode:
                raise AssertionError(f'c++ failed:\n{result.stderr}')

        early = cls.folder / 'early.cc'
        early.write_text('extern "C" int fixture_early() { return 1; }\n')
        late = cls.folder / 'late.cc'
        late.write_text('extern "C" int fixture_late() { return 2; }\n')
        build(['-shared', '-fPIC', str(early), '-o', str(usr_lib / 'libfixture_early.so')])
        build(['-shared', '-fPIC', str(late), '-o', str(app_lib / 'libfixture_late.so')])
        driver = cls.folder / 'driver.cc'
        driver.write_text(DRIVER)
        cls.binary = cls.appdir / 'opt/unboundchat/unboundchat'
        # No RUNPATH: the bundle is found only through AppRun's library path.
        build(['-I', str(RUNNER), str(driver), str(RUNNER / 'appimage_environment.cc'),
               '-L', str(usr_lib), '-lfixture_early', '-ldl', '-o', str(cls.binary)])
        package.write_file(cls.appdir / 'AppRun', package.app_run(), 0o755)

    def child_environment(self, command, environment):
        result = subprocess.run(command, env=environment, capture_output=True,
                                text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        return dict(line.split('=', 1) for line in result.stdout.splitlines())

    def test_children_get_the_callers_environment_while_the_app_keeps_its_bundle(self):
        cases = (
            ({}, None),
            ({'LD_LIBRARY_PATH': ''}, ''),
            ({'LD_LIBRARY_PATH': '/host/lib', 'XDG_DATA_DIRS': '/caller/share'}, '/host/lib'),
            # Stale values from an outer start never reach the child.
            ({'UNBOUNDCHAT_HOST_LD_LIBRARY_PATH': '/stale', 'UNBOUNDCHAT_APPIMAGE_ENV': '1'}, None),
        )
        for caller, expected in cases:
            with self.subTest(caller=caller):
                child = self.child_environment(
                    [str(self.appdir / 'AppRun')], {'PATH': os.environ['PATH'], **caller})
                self.assertEqual(child.get('LD_LIBRARY_PATH'), expected)
                # AppRun appends the system data dirs the caller's value lacks.
                self.assertEqual(child.get('XDG_DATA_DIRS'),
                                 '/caller/share:/usr/local/share:/usr/share'
                                 if 'XDG_DATA_DIRS' in caller else None)
                for name in PRIVATE:
                    self.assertNotIn(name, child)
                self.assertNotIn(str(self.appdir), '\n'.join(child.values()))

    def test_without_the_appimage_marker_the_environment_is_untouched(self):
        # The .deb, .rpm and flutter run start the same binary without AppRun.
        bundle = f'{self.appdir}/opt/unboundchat/lib:{self.appdir}/usr/lib'
        for marker in (None, '', '0', 'true', '1 '):
            with self.subTest(marker=marker):
                environment = {'PATH': os.environ['PATH'], 'LD_LIBRARY_PATH': bundle,
                               'UNBOUNDCHAT_HOST_LD_LIBRARY_PATH': '/host/lib'}
                if marker is not None:
                    environment['UNBOUNDCHAT_APPIMAGE_ENV'] = marker
                child = self.child_environment([str(self.binary)], environment)
                self.assertEqual(child.get('LD_LIBRARY_PATH'), bundle)
                self.assertEqual(child.get('UNBOUNDCHAT_HOST_LD_LIBRARY_PATH'), '/host/lib')
                self.assertEqual(child.get('UNBOUNDCHAT_APPIMAGE_ENV'), marker)


class RunnerSourceTest(unittest.TestCase):
    """The restore only helps if the real runner calls it before anything else."""

    def test_main_restores_the_environment_first(self):
        source = (RUNNER / 'main.cc').read_text()
        self.assertIn('#include "appimage_environment.h"', source)
        body = re.search(r'\bint main\(int argc, char\*\* argv\) \{(.*)\n\}', source, re.S)
        self.assertIsNotNone(body, 'linux/runner/main.cc has no main(argc, argv)')
        lines = [line.strip() for line in body[1].splitlines()
                 if line.strip() and not line.strip().startswith('//')]
        self.assertEqual(lines[0], 'restore_appimage_host_environment();',
                         'The restore must be the first statement of main(), before GTK, '
                         'GLib, Flutter, Sentry or any thread.')

    def test_runner_target_compiles_the_restore(self):
        cmake = (RUNNER / 'CMakeLists.txt').read_text()
        target = re.search(r'add_executable\(\$\{BINARY_NAME\}(.*?)\)', cmake, re.S)
        self.assertIsNotNone(target, 'linux/runner/CMakeLists.txt has no runner target')
        self.assertIn('"appimage_environment.cc"', target[1].split())


if __name__ == '__main__':
    unittest.main()
