# SPDX-License-Identifier: MIT
"""Compile the production runner against Flutter boundary doubles and real GIO."""
import os
from pathlib import Path
import shlex
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[3]
BUILD = ROOT / 'build' / 'linux-tray-test'
BUILD.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(dir=BUILD) as directory:
    flags = shlex.split(subprocess.check_output(
        ['pkg-config', '--cflags', '--libs', 'gio-2.0'], text=True))
    binary = str(Path(directory) / 'tray-test')
    subprocess.run(['g++', '-std=c++14', '-Wall', '-Wextra',
                    '-Wno-unused-parameter', '-Werror',
                    '-Itest/native/linux_tray',
                    'test/native/linux_tray/desktop_integration_test.cc',
                    '-o', binary, *flags], cwd=ROOT, check=True)
    subprocess.run([binary], cwd=ROOT, check=True, timeout=15,
                   env={**os.environ, 'TMPDIR': directory})
