# SPDX-License-Identifier: MIT
"""Sentry Native pin verification against local Git fixtures."""

from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parent))
import verify_sentry_native as verifier


class VerifySentryNativeTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        upstream = root / "upstream"
        nested = root / "nested"
        leaf = root / "leaf"
        self.source = root / "source"
        self.pin_path = root / "pin.json"
        url = "https://github.com/fixture/sentry-native.git"
        self.git_environment = {
            "GIT_ALLOW_PROTOCOL": "file",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_COUNT": "1",
            "GIT_CONFIG_KEY_0": f"url.{upstream.as_uri()}.insteadOf",
            "GIT_CONFIG_VALUE_0": url,
        }

        for repository in (upstream, nested, leaf):
            repository.mkdir()
            self.git(repository, "init", "--quiet")
            self.git(repository, "config", "user.name", "Fixture")
            self.git(repository, "config", "user.email", "fixture@example.invalid")
        self.git(leaf, "commit", "--quiet", "--allow-empty", "-m", "Leaf")
        leaf_commit = self.git(leaf, "rev-parse", "HEAD")
        self.git(nested, "submodule", "add", "--quiet", leaf.as_uri(), "leaf")
        self.git(nested, "commit", "--quiet", "-m", "Nested module")
        self.git(upstream, "submodule", "add", "--quiet", nested.as_uri(), "nested")
        submodules = {
            "nested": self.git(nested, "rev-parse", "HEAD"),
            "nested/leaf": leaf_commit,
        }
        for index in range(6):
            name = f"module-{index}"
            self.git(upstream, "submodule", "add", "--quiet", leaf.as_uri(), name)
            submodules[name] = leaf_commit
        self.git(upstream, "commit", "--quiet", "-m", "Pinned sources")
        self.pin = {
            "repository": url,
            "tag": "0.15.4",
            "commit": self.git(upstream, "rev-parse", "HEAD"),
            "submodules": submodules,
        }
        self.git(upstream, "commit", "--quiet", "--allow-empty", "-m", "Other revision")
        self.other_commit = self.git(upstream, "rev-parse", "HEAD")

    def git(self, repository, *arguments):
        return subprocess.check_output(
            ["git", "-C", str(repository), *arguments],
            env=self.git_environment,
            text=True,
        ).strip()

    def verify(self, *, fetch_commit=None):
        self.pin_path.write_text(json.dumps(self.pin), encoding="utf-8")
        run = subprocess.run

        def run_local_git(args, **kwargs):
            if fetch_commit and args[3] == "fetch":
                args = [*args[:-1], fetch_commit]
            return run(args, env=self.git_environment, **kwargs)

        output = StringIO()
        with patch.object(subprocess, "run", side_effect=run_local_git), redirect_stdout(output):
            verifier.verify(self.pin_path, self.source)
        return output.getvalue().splitlines()

    def test_verifies_recursive_pin_and_recreates_checkout_on_retry(self):
        expected = [f"sentry-native tag 0.15.4 commit {self.pin['commit']}"]
        expected.extend(
            f"submodule {path} commit {commit}"
            for path, commit in sorted(self.pin["submodules"].items())
        )
        self.assertEqual(self.verify(), expected)
        partial = self.source / "partial-fetch"
        partial.touch()
        self.assertEqual(self.verify(), expected)
        self.assertFalse(partial.exists())

    def test_rejects_main_repository_mismatch(self):
        with self.assertRaisesRegex(SystemExit, r"main repository"):
            self.verify(fetch_commit=self.other_commit)

    def test_rejects_submodule_commit_mismatch(self):
        self.pin["submodules"]["nested/leaf"] = self.other_commit
        with self.assertRaisesRegex(SystemExit, r"submodule commits"):
            self.verify()

    def test_rejects_malformed_pin_before_creating_checkout(self):
        for override in ({"commit": "not-a-sha"}, {"submodules": {}}):
            with self.subTest(override=override), patch.dict(self.pin, override):
                with self.assertRaisesRegex(SystemExit, r"Invalid Sentry Native pin\."):
                    self.verify()
                self.assertFalse(self.source.exists())


if __name__ == "__main__":
    unittest.main()
