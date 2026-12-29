# SPDX-License-Identifier: MIT
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from contextlib import redirect_stdout
from unittest.mock import patch

ROOT = Path(__file__).parent
SPEC = importlib.util.spec_from_file_location("bootstrap", ROOT / "hermes-entrypoint.py")
bootstrap = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(bootstrap)


class BootstrapTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(dir=ROOT, prefix=".test-")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.pending = self.root / "pending"
        self.environment = patch.dict(os.environ, {"OPENROUTER_API_KEY": "private-model-canary"})
        self.environment.start()
        self.addCleanup(self.environment.stop)

    def prepare(self):
        bootstrap.prepare(self.root, self.pending)

    def test_enroll_once_passes_exact_argv_and_private_env_without_output(self):
        created = {"hermesEnrollArgs": ["--profile", "default", "gateway", "enroll", "--token", "private-token-canary"],
                   "hermesEnrollEnv": {"GATEWAY_RELAY_IDP_TOKEN_URL": "http://127.0.0.1/private-idp-canary"}}
        calls = []

        def run(argv, **kwargs):
            calls.append((argv, kwargs))
            if argv[0] == "hermes":
                (self.root / ".env").write_text("GATEWAY_RELAY_SECRET=private-saved-canary\nGATEWAY_RELAY_ID=gw-test\n")
            return json.dumps(created).encode()

        output = io.StringIO()
        with patch.object(bootstrap, "status", return_value={"bindings": []}), patch.object(bootstrap, "command", side_effect=run), redirect_stdout(output):
            self.prepare()
        self.assertEqual(calls[0][0][1:5], ["bindings", "add", "default", "--json"])
        self.assertEqual(calls[1][0], ["hermes", *created["hermesEnrollArgs"]])
        self.assertEqual(calls[1][1]["env"]["GATEWAY_RELAY_IDP_TOKEN_URL"], created["hermesEnrollEnv"]["GATEWAY_RELAY_IDP_TOKEN_URL"])
        self.assertEqual(output.getvalue(), "")
        self.assertFalse(self.pending.exists())

    def test_restart_preserves_enrollment(self):
        (self.root / ".env").write_text("GATEWAY_RELAY_SECRET='private-saved-canary'\nGATEWAY_RELAY_ID=gw-test\n")
        with patch.object(bootstrap, "status", return_value={"bindings": [{"id": "gw-test", "profile": "default"}]}), patch.object(bootstrap, "command") as run:
            self.prepare()
        run.assert_not_called()

    def test_pending_enrollment_never_retries_mutation(self):
        self.pending.write_text("pending")
        with patch.object(bootstrap, "command") as run, self.assertRaisesRegex(bootstrap.SetupError, "dev_enrollment_outcome_unknown"):
            self.prepare()
        run.assert_not_called()

    def test_unknown_enrollment_keeps_marker(self):
        with patch.object(bootstrap, "status", return_value={"bindings": []}), patch.object(bootstrap, "command", side_effect=subprocess.TimeoutExpired(["private-canary"], 60)), self.assertRaises(subprocess.TimeoutExpired):
            self.prepare()
        self.assertTrue(self.pending.exists())

    def test_existing_binding_without_credentials_requires_recovery(self):
        with patch.object(bootstrap, "status", return_value={"bindings": [{"id": "gw-test"}]}), self.assertRaisesRegex(bootstrap.SetupError, "dev_existing_binding_requires_recovery"):
            self.prepare()
        self.assertFalse(self.pending.exists())

    def test_saved_binding_must_exist_on_connector(self):
        (self.root / ".env").write_text("GATEWAY_RELAY_SECRET=private-canary\nGATEWAY_RELAY_ID=gw-stale\n")
        with patch.object(bootstrap, "status", return_value={"bindings": []}), self.assertRaisesRegex(bootstrap.SetupError, "dev_binding_mismatch"):
            self.prepare()

    def test_missing_model_key_fails_before_mutation(self):
        with patch.dict(os.environ, {"OPENROUTER_API_KEY": ""}), patch.object(bootstrap, "command") as run, self.assertRaisesRegex(bootstrap.SetupError, "dev_model_key_required"):
            self.prepare()
        run.assert_not_called()

    def test_child_failure_hides_stdout_stderr_and_command(self):
        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess(["private-canary"], 1, b"private-out", b"private-err")), self.assertRaisesRegex(bootstrap.SetupError, "^dev_child_failed$"):
            bootstrap.command(["private-canary"])

    def test_failed_and_unknown_startup_emit_sanitized_events(self):
        for error, code, outcome in [
            (bootstrap.SetupError("dev_model_key_required"), "dev_model_key_required", "failed"),
            (bootstrap.SetupError("dev_enrollment_outcome_unknown"), "dev_enrollment_outcome_unknown", "failed"),
            (bootstrap.SetupError("dev_binding_mismatch"), "dev_binding_mismatch", "failed"),
            (bootstrap.SetupError("dev_existing_binding_requires_recovery"), "dev_existing_binding_requires_recovery", "failed"),
            (bootstrap.SetupError("dev_enrollment_credentials_missing"), "dev_enrollment_credentials_missing", "failed"),
            (bootstrap.SetupError("dev_child_failed"), "dev_child_failed", "failed"),
            (subprocess.TimeoutExpired(["private-command-canary"], 60, output="private-output-canary"), "dev_enrollment_outcome_unknown", "timedOut"),
            (OSError("private-path-canary"), "dev_setup_failed", "failed"),
            (ValueError("private-content-canary"), "dev_setup_failed", "failed"),
        ]:
            with self.subTest(code=code, outcome=outcome):
                output = io.StringIO()
                with patch.object(bootstrap, "prepare", side_effect=error), redirect_stdout(output):
                    self.assertEqual(bootstrap.run(), 1)
                events = [json.loads(line) for line in output.getvalue().splitlines()]
                self.assertEqual(events[0]["code"], "dev.enroll.started")
                self.assertEqual(events[-1]["code"], "dev.enroll." + outcome)
                self.assertEqual(events[-1]["errorCode"], code)
                self.assertEqual(events[-1]["errorRuntimeType"], type(error).__name__)
                self.assertNotIn("canary", output.getvalue())

    def run_tls_entrypoint(self):
        tls = self.root / "tls"
        script = self.root / "entrypoint.sh"
        # Substitute the volume mount path; execute the shipped shell logic.
        script.write_text((ROOT / "connector-entrypoint.sh").read_text().replace("/data/tls", str(tls)))
        openssl = self.root / "openssl"
        openssl.write_text("#!/bin/sh\necho private-openssl-canary >&2\nexit 1\n")
        openssl.chmod(0o700)
        return subprocess.run(["sh", str(script)], env={**os.environ, "PATH": str(self.root) + ":/usr/bin:/bin"}, capture_output=True, text=True)

    def test_tls_generation_failure_reports_code_without_child_output(self):
        result = self.run_tls_entrypoint()
        self.assertEqual(result.returncode, 1)
        self.assertIn('"code":"dev.tls.started"', result.stdout)
        failure = json.loads(result.stderr)
        self.assertEqual(failure["errorCode"], "dev_tls_generation_failed")
        self.assertEqual(failure["errorRuntimeType"], "OpenSSLError")
        self.assertNotIn("canary", result.stdout + result.stderr)

    def test_partial_tls_state_fails_without_replacing_key(self):
        tls = self.root / "tls"
        tls.mkdir()
        key = tls / "mailbox.key"
        key.write_text("private-existing-key-canary")
        result = self.run_tls_entrypoint()
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("started", result.stdout)
        self.assertEqual(json.loads(result.stderr)["errorCode"], "dev_tls_incomplete")
        self.assertEqual(key.read_text(), "private-existing-key-canary")
        self.assertNotIn("canary", result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
