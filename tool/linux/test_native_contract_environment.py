# SPDX-License-Identifier: MIT
"""Portable checks that native prerequisites fail loudly instead of skipping."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
CONTRACT = ROOT / "tool/linux/native_tests/test_secure_storage_async.py"


class NativeContractEnvironmentTest(unittest.TestCase):
    def run_without(self, tools, message):
        # Keep discovery independent of GTK/libsecret and the host's tool PATH.
        (ROOT / "build").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=ROOT / "build") as temporary:
            folder = Path(temporary)
            for name in tools:
                command = folder / name
                command.write_text("#!/bin/sh\nexit 1\n")
                command.chmod(0o700)
            result = subprocess.run(
                [sys.executable, str(CONTRACT)],
                env={**os.environ, "PATH": str(folder)},
                capture_output=True, text=True, timeout=10,
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(message, result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertNotIn("contracts passed", result.stdout)

    def test_missing_flutter_reports_the_entrypoint(self):
        self.run_without([], "run it through tool/build_linux.dart")

    def test_missing_pkg_config_reports_the_toolchain(self):
        self.run_without(["flutter"], "requires pkg-config")

    def test_missing_clang_reports_the_toolchain(self):
        self.run_without(["flutter", "pkg-config"], "requires clang++")

    def test_missing_headers_reports_the_toolchain(self):
        self.run_without(
            ["flutter", "pkg-config", "clang++"],
            "requires GTK 3 and libsecret development files",
        )


if __name__ == "__main__":
    unittest.main()
