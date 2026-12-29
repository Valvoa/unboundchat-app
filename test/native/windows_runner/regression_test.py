# SPDX-License-Identifier: MIT
"""Execute production native control flow with deterministic Win32 substitutes.

This does not qualify User32 behavior or a Windows build. No source assertions:
C++ bodies are compiled and executed, including two concurrent wWinMain calls.
"""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
HERE = Path(__file__).resolve().parent


class RunnerRegression(unittest.TestCase):
    def compile_run(self, name, production):
        with tempfile.TemporaryDirectory(dir=HERE) as directory:
            directory = Path(directory)
            (directory / 'production.inc').write_text(production)
            executable = directory / 'fixture'
            subprocess.run(['g++', '-std=c++17', '-pthread', '-Wall', '-Wextra',
                            '-Wno-unused-parameter', '-I', str(directory),
                            str(HERE / (name + '.cpp')), '-o', str(executable)],
                           check=True, capture_output=True, text=True)
            result = subprocess.run([str(executable)], capture_output=True,
                                    text=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            if name == 'admission':
                for event in ('started', 'admitted_ok', 'receiver_ok', 'handoff_ok',
                              'test_bypass_observed', 'open_failed',
                              'handoff_timedOut', 'handoff_unknown', 'receiver_timedOut'):
                    self.assertIn('windows.instance.' + event, result.stderr)
            print(result.stdout.strip())

    def test_partial_publication(self):
        source = (ROOT / 'windows/runner/recovery_clipboard.cpp').read_text()
        start = source.index('  transaction_ = true;', source.index(
            'std::string RecoveryClipboard::WriteRecovery'))
        end = source.index('\nbool RecoveryClipboard::StopTimer', start)
        self.compile_run('clipboard', source[start:end])

    def test_concurrent_cold_launch(self):
        source = (ROOT / 'windows/runner/main.cpp').read_text()
        source = '\n'.join(line for line in source.splitlines()
                           if not line.startswith('#include'))
        self.compile_run('admission', source)


if __name__ == '__main__':
    unittest.main(verbosity=2)
