# SPDX-License-Identifier: MIT
"""Stdlib portable-input controls; external HTTP and Node invocation are mocked."""
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "tool/research_evaluation"))
import prepare_native_test_inputs as inputs


class NativeInputsTest(unittest.TestCase):
    def setUp(self):
        self.owner = tempfile.TemporaryDirectory()
        self.addCleanup(self.owner.cleanup)
        self.root = Path(self.owner.name)
        self.body = b"%PDF-1.7\ncomplete synthetic fixture\n%%EOF\n"
        self.constants = patch.multiple(inputs, PDF_BYTES=len(self.body),
            PDF_SHA256=hashlib.sha256(self.body).hexdigest())
        self.constants.start()
        self.addCleanup(self.constants.stop)
        self.env = self.root / "github-env"
        self.env.write_text("existing=value\n")
        self.node = self.root / "node"
        self.node.write_text("#!/bin/sh\n")
        self.node.chmod(0o700)
        self.browser_root = self.root / "browsers"
        self.browser_root.mkdir()
        self.full_chrome = self.browser_root / "chromium-locked/chrome"
        self.full_chrome.parent.mkdir()
        self.full_chrome.write_text("#!/bin/sh\n")
        self.full_chrome.chmod(0o700)
        self.chrome = self.browser_root / "headless-locked/chrome-headless-shell"
        self.chrome.parent.mkdir()
        self.chrome.write_text("#!/bin/sh\n")
        self.chrome.chmod(0o700)
        self.module = self.root / "linux/browser/node_modules/playwright-core/lib/coreBundle.js"
        self.module.parent.mkdir(parents=True)
        self.module.write_text("// mocked locked resolver\n")
        (self.module.parent.parent / "index.mjs").write_text("// mocked public API\n")

    def test_production_pdf_identity_is_exact(self):
        self.constants.stop()
        self.assertEqual(inputs.PDF_URL, "https://arxiv.org/pdf/1706.03762v7")
        self.assertEqual(inputs.PDF_BYTES, 2215244)
        self.assertEqual(inputs.PDF_SHA256,
            "bdfaa68d8984f0dc02beaca527b76f207d99b666d31d1da728ee0728182df697")

    def test_verified_cache_hit_does_not_fetch_and_has_private_mode(self):
        with patch.object(inputs, "download_pdf", return_value=self.body) as fetch:
            result = inputs.prepare_pdf(self.root)
            self.assertEqual(fetch.call_count, 1)
            self.assertEqual(result.stat().st_mode & 0o777, 0o600)
            self.assertEqual(inputs.prepare_pdf(self.root), result)
            self.assertEqual(fetch.call_count, 1)
        self.assertEqual(result.read_bytes(), self.body)

    def test_corrupt_cache_fails_without_fetch_or_environment_export(self):
        with patch.object(inputs, "download_pdf", return_value=self.body):
            cached = inputs.prepare_pdf(self.root)
        cached.write_bytes(b"bad")
        with patch.object(inputs, "resolve_native_paths", return_value=(self.node, self.chrome)), \
                patch.object(inputs, "download_pdf") as fetch:
            with self.assertRaises(SystemExit):
                inputs.main(["--cache-root", str(self.root), "--github-env", str(self.env)])
            fetch.assert_not_called()
        self.assertEqual(self.env.read_text(), "existing=value\n")
        self.assertEqual(cached.read_bytes(), b"bad")

    def test_symlink_cache_and_environment_targets_are_never_overwritten(self):
        directory = self.root / "unbound-native-test-inputs"
        directory.mkdir()
        victim = self.root / "victim"
        victim.write_bytes(self.body)
        cache = directory / f"arxiv-1706.03762v7-{inputs.PDF_SHA256}.pdf"
        cache.symlink_to(victim)
        with patch.object(inputs, "download_pdf") as fetch, self.assertRaises(OSError):
            inputs.prepare_pdf(self.root)
        fetch.assert_not_called()
        self.assertTrue(cache.is_symlink())
        self.assertEqual(victim.read_bytes(), self.body)
        link = self.root / "env-link"
        link.symlink_to(self.env)
        with self.assertRaises(OSError):
            inputs.export_inputs(link, self.node, self.chrome, victim)
        self.assertEqual(self.env.read_text(), "existing=value\n")

    def test_cache_directory_symlink_is_refused(self):
        other = self.root / "other"
        other.mkdir()
        (self.root / "unbound-native-test-inputs").symlink_to(other)
        with self.assertRaises(inputs.InputError):
            inputs.prepare_pdf(self.root)
        self.assertEqual(list(other.iterdir()), [])

    def test_local_pdf_requires_same_bytes_and_no_download(self):
        source = self.root / "source.pdf"
        source.write_bytes(self.body)
        with patch.object(inputs, "download_pdf") as fetch:
            result = inputs.prepare_pdf(self.root, source)
        fetch.assert_not_called()
        self.assertEqual(result.read_bytes(), self.body)
        fresh = self.root / "fresh"
        fresh.mkdir()
        source.write_bytes(self.body[:-1] + b"X")
        with self.assertRaises(inputs.InputError):
            inputs.prepare_pdf(fresh, source)
        self.assertEqual(list((fresh / "unbound-native-test-inputs").iterdir()), [])

    def test_bad_fetch_never_exports_or_publishes(self):
        for body in [self.body[:-1], b"x" * (inputs.MAX_PDF_BYTES + 1),
                     self.body.replace(b"%PDF-", b"wrong")]:
            with self.subTest(bytes=len(body)), \
                    patch.object(inputs, "resolve_native_paths", return_value=(self.node, self.chrome)), \
                    patch.object(inputs, "download_pdf", return_value=body):
                with self.assertRaises(SystemExit):
                    inputs.main(["--cache-root", str(self.root), "--github-env", str(self.env)])
                self.assertEqual(self.env.read_text(), "existing=value\n")
                self.assertEqual(list((self.root / "unbound-native-test-inputs").iterdir()), [])
        with patch.object(inputs, "resolve_native_paths", return_value=(self.node, self.chrome)), \
                patch.object(inputs, "download_pdf", side_effect=OSError("offline")):
            with self.assertRaises(SystemExit):
                inputs.main(["--cache-root", str(self.root), "--github-env", str(self.env)])
        self.assertEqual(self.env.read_text(), "existing=value\n")

    def registry_result(self, executable=None, **overrides):
        metadata = {"name": "chromium-headless-shell", "revision": "locked-revision",
            "chromiumRevision": "locked-revision", "directory": str(self.chrome.parent),
            "executable": str(executable or self.chrome)}
        metadata.update(overrides)
        return subprocess.CompletedProcess([], 0, json.dumps(metadata) + "\n", "")

    def test_resolution_selects_locked_headless_even_when_full_chrome_is_installed(self):
        def resolve(command, **kwargs):
            # Model the two distinct actual Playwright locator operations.
            if "chromium.executablePath()" in command[3]:
                return subprocess.CompletedProcess([], 0, str(self.full_chrome) + "\n", "")
            self.assertIn("registry.findExecutable('chromium-headless-shell')", command[3])
            self.assertIn("registry.findExecutable('chromium')", command[3])
            return self.registry_result()
        with patch.dict(os.environ, {"PLAYWRIGHT_BROWSERS_PATH": str(self.browser_root)}), \
                patch.object(inputs.shutil, "which", return_value=str(self.node)), \
                patch.object(inputs.subprocess, "run", side_effect=resolve):
            self.assertEqual(inputs.resolve_native_paths(self.root), (self.node, self.chrome))

    def test_resolution_uses_locked_module_and_declared_storage(self):
        result = self.registry_result()
        with patch.dict(os.environ, {"PLAYWRIGHT_BROWSERS_PATH": str(self.browser_root)}), \
                patch.object(inputs.shutil, "which", return_value=str(self.node)), \
                patch.object(inputs.subprocess, "run", return_value=result) as run:
            self.assertEqual(inputs.resolve_native_paths(self.root), (self.node, self.chrome))
        command = run.call_args.args[0]
        self.assertEqual(command[0], str(self.node))
        self.assertEqual(command[-1], self.module.as_uri())
        self.assertEqual(run.call_args.kwargs["timeout"], 15)

    def test_missing_node_chrome_and_snap_have_no_fallback(self):
        with patch.object(inputs.shutil, "which", return_value=None), \
                patch.object(inputs.subprocess, "run") as run:
            with self.assertRaises(inputs.InputError):
                inputs.resolve_native_paths(self.root)
            run.assert_not_called()
        snap = self.root / "snap/chromium"
        snap.parent.mkdir()
        snap.write_text("#!/bin/sh\n")
        snap.chmod(0o700)
        for locator in [self.root / "missing", snap, self.node]:
            with self.subTest(path=locator), \
                    patch.dict(os.environ, {"PLAYWRIGHT_BROWSERS_PATH": str(self.browser_root)}), \
                    patch.object(inputs.shutil, "which", return_value=str(self.node)), \
                    patch.object(inputs.subprocess, "run", return_value=self.registry_result(executable=locator)):
                with self.assertRaises((inputs.InputError, FileNotFoundError)):
                    inputs.resolve_native_paths(self.root)
        with patch.dict(os.environ, {}, clear=True), patch.object(inputs.shutil, "which", return_value=str(self.node)):
            with self.assertRaises(inputs.InputError):
                inputs.resolve_native_paths(self.root)

    def test_missing_headless_is_refused_while_full_chrome_remains_installed(self):
        self.chrome.unlink()
        resolve = inputs.resolve_native_paths
        with patch.dict(os.environ, {"PLAYWRIGHT_BROWSERS_PATH": str(self.browser_root)}), \
                patch.object(inputs.shutil, "which", return_value=str(self.node)), \
                patch.object(inputs.subprocess, "run", return_value=self.registry_result()), \
                patch.object(inputs, "resolve_native_paths", side_effect=lambda: resolve(self.root)), \
                patch.object(inputs, "prepare_pdf") as pdf, \
                contextlib.redirect_stderr(io.StringIO()) as diagnostic:
            with self.assertRaises(SystemExit) as failure:
                inputs.main(["--cache-root", str(self.root), "--github-env", str(self.env)])
            self.assertEqual(failure.exception.code, 1)
            self.assertIn("reason=missing_locked_chromium", diagnostic.getvalue())
            self.assertNotIn(str(self.root), diagnostic.getvalue())
            pdf.assert_not_called()
        self.assertTrue(self.full_chrome.is_file())
        self.assertEqual(self.env.read_text(), "existing=value\n")

    def test_registry_revision_name_directory_and_output_are_required(self):
        cases = [self.registry_result(chromiumRevision="other-revision"),
            self.registry_result(name="chromium"), self.registry_result(revision=""),
            self.registry_result(directory=str(self.root)),
            self.registry_result(executable=self.full_chrome),
            subprocess.CompletedProcess([], 0, str(self.full_chrome), ""),
            subprocess.CompletedProcess([], 1, "", "resolution failure")]
        for result in cases:
            with self.subTest(stdout=result.stdout), \
                    patch.dict(os.environ, {"PLAYWRIGHT_BROWSERS_PATH": str(self.browser_root)}), \
                    patch.object(inputs.shutil, "which", return_value=str(self.node)), \
                    patch.object(inputs.subprocess, "run", return_value=result):
                with self.assertRaises(inputs.InputError):
                    inputs.resolve_native_paths(self.root)

    def test_export_exact_three_paths_only_after_full_success_and_reject_newline(self):
        source = self.root / "local.pdf"
        source.write_bytes(self.body)
        with patch.object(inputs, "resolve_native_paths", return_value=(self.node, self.chrome)):
            self.assertEqual(inputs.main(["--cache-root", str(self.root), "--github-env", str(self.env),
                "--local-pdf", str(source)]), 0)
        lines = self.env.read_text().splitlines()
        self.assertEqual(len(lines), 4)
        self.assertEqual([line.split("=")[0] for line in lines[1:]],
            ["UNBOUND_RESEARCH_TEST_NODE", "UNBOUND_RESEARCH_TEST_CHROMIUM", "UNBOUND_RESEARCH_PDF_FIXTURE"])
        before = self.env.read_bytes()
        with self.assertRaises(inputs.InputError):
            inputs.export_inputs(self.env, Path("/node\nINJECT=x"), self.chrome, source)
        self.assertEqual(self.env.read_bytes(), before)

    def test_research_exports_preserve_reviewed_runtime_bindings(self):
        reviewed = {
            "UNBOUND_TEST_NODE": "/reviewed/runtime/bin/node",
            "UNBOUND_TEST_CHROMIUM": "/reviewed/chromium/chrome-headless-shell",
            "UNBOUND_TEST_DRIVER": "/reviewed/driver.mjs",
            "UNBOUND_TEST_LAUNCHER": "/reviewed/launch.sh",
        }
        original = "".join(f"{key}={value}\n" for key, value in reviewed.items())
        self.env.write_text(original)
        source = self.root / "local.pdf"
        source.write_bytes(self.body)
        with patch.object(inputs, "resolve_native_paths", return_value=(self.node, self.chrome)):
            self.assertEqual(inputs.main(["--cache-root", str(self.root), "--github-env", str(self.env),
                "--local-pdf", str(source)]), 0)
        body = self.env.read_text()
        self.assertTrue(body.startswith(original))
        exported = dict(line.split("=", 1) for line in body.splitlines())
        self.assertEqual({key: exported[key] for key in reviewed}, reviewed)
        self.assertEqual(exported["UNBOUND_RESEARCH_TEST_NODE"], str(self.node))
        self.assertEqual(exported["UNBOUND_RESEARCH_TEST_CHROMIUM"], str(self.chrome))
        self.assertEqual(inputs.read_verified_pdf(Path(exported["UNBOUND_RESEARCH_PDF_FIXTURE"])), self.body)
        self.assertEqual(len(exported), 7)

    def test_raced_publication_never_overwrites_existing_file(self):
        actual_link = os.link
        def raced_link(source, target, **kwargs):
            Path(target).write_bytes(b"foreign cache file")
            return actual_link(source, target, **kwargs)
        with patch.object(inputs, "download_pdf", return_value=self.body), \
                patch.object(inputs.os, "link", side_effect=raced_link), self.assertRaises(FileExistsError):
            inputs.prepare_pdf(self.root)
        files = list((self.root / "unbound-native-test-inputs").iterdir())
        self.assertEqual(len(files), 1)
        self.assertEqual(files[0].read_bytes(), b"foreign cache file")

    def test_native_resolution_failure_never_exports(self):
        with patch.object(inputs, "resolve_native_paths", side_effect=inputs.InputError("missing")), \
                patch.object(inputs, "prepare_pdf") as pdf:
            with self.assertRaises(SystemExit):
                inputs.main(["--cache-root", str(self.root), "--github-env", str(self.env)])
        pdf.assert_not_called()
        self.assertEqual(self.env.read_text(), "existing=value\n")

    def test_resolution_timeout_reports_code_without_subprocess_content(self):
        sentinel = "PRIVATE-COMMAND-STDERR-PATH"
        timeout = subprocess.TimeoutExpired([sentinel], 15, output=sentinel, stderr=sentinel)
        resolve = inputs.resolve_native_paths
        with patch.dict(os.environ, {"PLAYWRIGHT_BROWSERS_PATH": str(self.browser_root)}), \
                patch.object(inputs.shutil, "which", return_value=str(self.node)), \
                patch.object(inputs.subprocess, "run", side_effect=timeout) as run, \
                patch.object(inputs, "resolve_native_paths", side_effect=lambda: resolve(self.root)), \
                patch.object(inputs, "prepare_pdf") as pdf, \
                contextlib.redirect_stderr(io.StringIO()) as diagnostic:
            with self.assertRaises(SystemExit) as failure:
                inputs.main(["--cache-root", str(self.root), "--github-env", str(self.env)])
        self.assertEqual(failure.exception.code, 1)
        self.assertEqual(diagnostic.getvalue(),
            "Native test input preparation failed; exports are not qualified. "
            "stage=native_resolution reason=locked_chromium_resolution_timeout\n")
        self.assertNotIn(sentinel, diagnostic.getvalue())
        self.assertEqual(run.call_args.kwargs["timeout"], 15)
        pdf.assert_not_called()
        self.assertEqual(self.env.read_text(), "existing=value\n")

    def test_failure_diagnostics_identify_stage_without_exception_content(self):
        cases = [
            ("resolve_native_paths", PermissionError("PRIVATE"), "native_resolution", "permission_denied"),
            ("prepare_pdf", OSError("PRIVATE"), "pdf_preparation", "io_failure"),
            ("prepare_pdf", inputs.InputError("PRIVATE", reason="pdf_identity_mismatch"),
             "pdf_preparation", "pdf_identity_mismatch"),
            ("export_inputs", FileNotFoundError("PRIVATE"), "environment_export", "file_missing"),
            ("prepare_pdf", TimeoutError("PRIVATE"), "pdf_preparation", "operation_timeout"),
            ("prepare_pdf", inputs.http.client.HTTPException("PRIVATE"), "pdf_preparation", "http_failure"),
            ("resolve_native_paths", subprocess.SubprocessError("PRIVATE"),
             "native_resolution", "subprocess_failure"),
        ]
        for operation, error, stage, reason in cases:
            with self.subTest(operation=operation, reason=reason), \
                    patch.object(inputs, "resolve_native_paths", return_value=(self.node, self.chrome)), \
                    patch.object(inputs, "prepare_pdf", return_value=self.root / "fixture.pdf"), \
                    patch.object(inputs, "export_inputs"), \
                    patch.object(inputs, operation, side_effect=error), \
                    contextlib.redirect_stderr(io.StringIO()) as diagnostic:
                with self.assertRaises(SystemExit) as failure:
                    inputs.main(["--cache-root", str(self.root), "--github-env", str(self.env)])
                self.assertEqual(failure.exception.code, 1)
                self.assertIn(f"stage={stage} reason={reason}\n", diagnostic.getvalue())
                self.assertNotIn("PRIVATE", diagnostic.getvalue())
                self.assertEqual(self.env.read_text(), "existing=value\n")

    def test_network_bounds_status_deadline_and_single_request(self):
        response = Mock()
        response.status = 200
        response.getheader.return_value = None
        response.read1.side_effect = [self.body, b""]
        connection = Mock()
        connection.getresponse.return_value = response
        with patch.object(inputs.http.client, "HTTPSConnection", return_value=connection):
            self.assertEqual(inputs.download_pdf(), self.body)
        connection.request.assert_called_once()
        self.assertEqual(connection.request.call_args.args[:2], ("GET", "/pdf/1706.03762v7"))
        connection.close.assert_called_once()
        for status in [302, 403, 500]:
            response.status = status
            with patch.object(inputs.http.client, "HTTPSConnection", return_value=connection), self.assertRaises(inputs.InputError):
                inputs.download_pdf()
        response.status = 200
        response.getheader.return_value = str(inputs.MAX_PDF_BYTES + 1)
        with patch.object(inputs.http.client, "HTTPSConnection", return_value=connection), self.assertRaises(inputs.InputError):
            inputs.download_pdf()
        response.getheader.return_value = None
        response.read1.side_effect = [b"x" * (inputs.MAX_PDF_BYTES + 1)]
        with patch.object(inputs.http.client, "HTTPSConnection", return_value=connection), self.assertRaises(inputs.InputError):
            inputs.download_pdf()
        with patch.object(inputs.http.client, "HTTPSConnection", return_value=connection), \
                patch.object(inputs.time, "monotonic", side_effect=[0, 31]), self.assertRaises(inputs.InputError):
            inputs.download_pdf()


if __name__ == "__main__":
    unittest.main()
