# SPDX-License-Identifier: MIT
"""Exercise the actual app bundle policy with the pinned Linux CMake toolchain."""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
POLICY = ROOT / 'linux/cmake/bundle_prefix.cmake'
IMAGE = os.environ.get('UNBOUND_LINUX_TOOLCHAIN_IMAGE',
                       'localhost/unboundchat-linux-toolchain:24.04')
PODMAN = os.environ.get('PODMAN', 'podman')


class BundlePrefixTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='bundle-prefix-')
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.source = self.root / 'source'
        self.source.mkdir()
        (self.source / 'CMakeLists.txt').write_text('''
cmake_minimum_required(VERSION 3.13)
project(bundle_probe NONE)
if(ABORT_BEFORE_POLICY)
  message(FATAL_ERROR "synthetic interruption before bundle policy")
endif()
include("/bundle-policy.cmake")
file(WRITE "${CMAKE_BINARY_DIR}/observed.txt" "${CMAKE_INSTALL_PREFIX}")
file(WRITE "${CMAKE_BINARY_DIR}/payload" "synthetic")
install(FILES "${CMAKE_BINARY_DIR}/payload" DESTINATION "${CMAKE_INSTALL_PREFIX}")
''')

    def configure(self, *extra, success=True):
        result = subprocess.run([
            PODMAN, 'run', '--rm', '--userns=keep-id',
            '-v', f'{self.root}:{self.root}',
            '-v', f'{POLICY}:/bundle-policy.cmake:ro', IMAGE,
            'cmake', '-G', 'Ninja', '-S', str(self.source),
            '-B', str(self.root / 'build'), *extra,
        ], capture_output=True, text=True, timeout=60)
        if success:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual((self.root / 'build/observed.txt').read_text(),
                             str(self.root / 'build/bundle'))
        else:
            self.assertNotEqual(result.returncode, 0)
        return result

    def test_fresh_and_repeated_configuration_install_inside_bundle(self):
        self.configure()
        self.configure()
        subprocess.run([
            PODMAN, 'run', '--rm', '--userns=keep-id',
            '-v', f'{self.root}:{self.root}', IMAGE,
            'cmake', '--install', str(self.root / 'build'),
        ], check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual((self.root / 'build/bundle/payload').read_text(), 'synthetic')

    def test_cached_system_default_is_repaired(self):
        self.configure('-DCMAKE_INSTALL_PREFIX=/usr/local')

    def test_cached_other_workspace_is_repaired(self):
        self.configure('-DCMAKE_INSTALL_PREFIX=/old-workspace/build/bundle')

    def test_retry_after_interrupted_configuration_repairs_cached_default(self):
        self.configure('-DABORT_BEFORE_POLICY=ON', success=False)
        cache = (self.root / 'build/CMakeCache.txt').read_text()
        self.assertIn('CMAKE_INSTALL_PREFIX:PATH=/usr/local', cache)
        self.configure('-DABORT_BEFORE_POLICY=OFF')

    def test_app_establishes_policy_before_configuring_plugins(self):
        source = (ROOT / 'linux/CMakeLists.txt').read_text()
        self.assertLess(source.index('include(cmake/bundle_prefix.cmake)'),
                        source.index('add_subdirectory('))
        self.assertNotIn('CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT', source)


if __name__ == '__main__':
    unittest.main()
