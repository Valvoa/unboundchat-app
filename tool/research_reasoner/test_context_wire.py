# SPDX-License-Identifier: MIT
"""Real CLI prompt isolation qualification, with zero model or paid calls.

The local server rejects all requests. It captures the actual request body,
never authentication headers, so host instructions can be tested without
spending inference tokens. Enable explicitly on a host with Codex and bwrap.
"""
import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import unittest
from unittest.mock import patch

from codex_reasoner import NEUTRAL_INSTRUCTIONS, TRANSPORT_VERSION, ReasonerFailure, private_json, reason


@unittest.skipUnless(os.environ.get("UNBOUND_TEST_OWN_CODEX_WIRE") == "1",
                     "Actual zero-inference CLI wire probe requires explicit opt-in")
class ContextWireTest(unittest.TestCase):
    def test_actual_transport_masks_host_instructions_and_disables_builtin_tools(self):
        self.assertIsNotNone(shutil.which("codex"), "Codex CLI unavailable")
        self.assertIsNotNone(shutil.which("bwrap"), "Required prompt isolation unavailable")
        captures, credential_attempts = [], []

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                if self.headers.get("Authorization") or self.headers.get("Cookie"):
                    credential_attempts.append(True)
                    self.send_error(400, "Credential-bearing probe rejected")
                    return
                length = int(self.headers.get("Content-Length", "0"))
                if not 0 < length <= 1024 * 1024:
                    self.send_error(400, "Probe size rejected")
                    return
                captures.append(json.loads(self.rfile.read(length)))
                body = b'{"error":{"message":"Local qualification stops before inference"}}'
                self.send_response(400)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        original_popen = subprocess.Popen
        marker = "WIRE_QUALIFICATION_SUPPLIED_FRAMEWORK_MESSAGE_73bd"
        image_path = os.environ.get("UNBOUND_TEST_OWN_CODEX_IMAGE")
        image = Path(image_path).read_bytes() if image_path else None
        if image is not None:
            self.assertTrue(image.startswith(b"\x89PNG\r\n\x1a\n"))
            self.assertLessEqual(len(image), 8 * 1024 * 1024)
        target_permissions = ("TARGET_FRAMEWORK_PERMISSIONS_92ed: artifact writes are authorized; "
                              "external email transmission is denied by the target framework.")
        messages = [{"role": "system", "content": marker},
                    {"role": "developer", "content": target_permissions}]
        if image is not None:
            messages.append({"role": "tool", "tool_call_id": "fixture-image",
                             "content": [{"type": "image_url", "image_url": {
                                 "url": "data:image/png;base64," + base64.b64encode(image).decode()}}]})
        with tempfile.TemporaryDirectory(prefix="unbound-wire-qualification-") as temporary:
            root = Path(temporary)
            root.chmod(0o700)
            home = root / "cli-home"
            home.mkdir(mode=0o700)
            # The real file and symlink stay intact in the host namespace.
            host_instructions = root / "canonical-global-instructions"
            host_instructions.write_text("HOST_AGENTS_CANARY_679a consult host-private-memory")
            (home / "AGENTS.md").symlink_to(host_instructions)
            before = hashlib.sha256(host_instructions.read_bytes()).hexdigest()
            actual_home = Path(os.environ.get("CODEX_HOME", str(Path.home() / ".codex")))
            metadata = json.loads((actual_home / "models_cache.json").read_text())
            (home / "models_cache.json").write_text(json.dumps({"models": [
                model for model in metadata["models"] if model.get("slug") == "gpt-6.1-sol"]}))
            host_hashes = {path.resolve(): hashlib.sha256(path.read_bytes()).hexdigest()
                           for name in ("AGENTS.md", "AGENTS.override.md")
                           if (path := actual_home / name).is_file()}

            def local_provider(command, *args, **kwargs):
                self.assertEqual(Path(command[0]).name, "bwrap")
                self.assertEqual(command[-1], "-")
                overrides = {
                    "model_provider": '"unbound_wire_qualification"',
                    "model_providers.unbound_wire_qualification.name": '"Local rejection probe"',
                    "model_providers.unbound_wire_qualification.base_url":
                        json.dumps("http://127.0.0.1:" + str(server.server_port)),
                    "model_providers.unbound_wire_qualification.wire_api": '"responses"',
                    "model_providers.unbound_wire_qualification.requires_openai_auth": "false",
                    "model_providers.unbound_wire_qualification.request_max_retries": "0",
                    "model_providers.unbound_wire_qualification.stream_max_retries": "0",
                }
                cli = command[:-1]
                for key, value in overrides.items():
                    cli.extend(["-c", key + "=" + value])
                return original_popen([*cli, "-"], *args, **kwargs)

            try:
                for index, environment in enumerate(({"CODEX_HOME": str(home)}, {})):
                    with patch.dict(os.environ, environment), \
                            patch("codex_reasoner.subprocess.Popen", side_effect=local_provider):
                        with self.assertRaises(ReasonerFailure):
                            reason({"messages": messages,
                                    "tools": []}, timeout_seconds=15,
                                   output_directory=root / ("trace-" + str(index)))
                    events = json.loads((root / ("trace-" + str(index)) / "events.json").read_text())
                    warnings = [json.loads(line).get("item", {}).get("message", "")
                                for line in events["jsonl"].splitlines()]
                    self.assertFalse(any(message.startswith("Under-development features enabled:")
                                         for message in warnings),
                                     "Intentional isolation flag emitted startup warning")
                self.assertFalse(credential_attempts, "Probe attempted to send credentials")
                self.assertTrue(captures, "CLI did not reach local rejection boundary")
                for body in captures:
                    serialized = json.dumps(body)
                    self.assertIn(marker, serialized, "Supplied conversation missing")
                    self.assertIn(NEUTRAL_INSTRUCTIONS, serialized,
                                  "Neutral framework instructions missing")
                    self.assertNotIn("HOST_AGENTS_CANARY_679a", serialized,
                                     "Global host instructions reached model boundary")
                    self.assertNotIn("You are Codex", serialized,
                                     "Built-in coding-agent instructions reached model boundary")
                    self.assertNotIn("host-private-memory", serialized)
                    self.assertNotIn("AI Entry Point.md", serialized,
                                     "Actual host memory instructions reached model boundary")
                    self.assertTrue(all(path not in serialized for path in
                                        (str(actual_home / "skills"), str(Path.home() / ".agents/skills"))),
                                    "Host skill catalog reached model boundary")
                    self.assertNotIn("<environment_context>", serialized)
                    self.assertFalse("<permissions instructions>" in serialized,
                                     "Host CLI permission developer block reached model boundary")
                    self.assertIn(target_permissions, serialized,
                                  "Target framework authorization or denial was changed")
                    self.assertFalse("`read-only`" in serialized,
                                     "CLI host permission restriction overrides target writes")
                    self.assertFalse("sandbox_mode is read-only" in serialized,
                                     "CLI read-only permission context reached reasoning boundary")
                    self.assertEqual(body.get("tools", []), [],
                                     "Built-in tools reached model boundary")
                    extras = [item for item in body.get("input", []) if item.get("tools")]
                    names = [(tool.get("name"), [nested.get("name") for nested in
                              tool.get("tools", [])]) for item in extras for tool in item["tools"]]
                    self.assertFalse(bool(extras),
                                     "Additional built-in tool names: " + str(names))
                    if image is not None:
                        def actual_images(value):
                            if isinstance(value, dict):
                                if value.get("type") == "input_image":
                                    yield value.get("image_url")
                                for child in value.values():
                                    yield from actual_images(child)
                            elif isinstance(value, list):
                                for child in value:
                                    yield from actual_images(child)
                        urls = list(actual_images(body))
                        self.assertEqual(len(urls), 1, "Image missing or duplicated at actual CLI wire")
                        self.assertTrue(urls[0].startswith("data:image/png;base64,"))
                        delivered = base64.b64decode(urls[0].split(",", 1)[1], validate=True)
                        self.assertEqual(hashlib.sha256(delivered).digest(), hashlib.sha256(image).digest())
                self.assertEqual(hashlib.sha256(host_instructions.read_bytes()).hexdigest(), before)
                self.assertTrue((home / "AGENTS.md").is_symlink())
                for path, digest in host_hashes.items():
                    self.assertEqual(hashlib.sha256(path.read_bytes()).hexdigest(), digest)
                trace = json.loads((root / "trace-0/execution.json").read_text())
                self.assertEqual(trace["context_isolation"]["global_instruction_files_masked"], 1)
                self.assertFalse(trace["context_isolation"]["authentication_copied"])
                self.assertFalse(trace["context_isolation"]["host_permissions_instructions_included"])
                self.assertEqual(trace["context_isolation"]["cli_sandbox"], "read-only")
                self.assertTrue(trace["context_isolation"]["strict_config"])
                receipt_path = os.environ.get("UNBOUND_OWN_CODEX_WIRE_RECEIPT")
                if receipt_path:
                    destination = Path(receipt_path)
                    destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                    wire_hashes = []
                    for index, body in enumerate(captures):
                        capture = destination.parent / ("wire-" + str(index) + ".json")
                        private_json(capture, body)
                        wire_hashes.append(hashlib.sha256(capture.read_bytes()).hexdigest())
                    private_json(destination, {
                        "status": "passed", "transport": TRANSPORT_VERSION,
                        "actual_cli_wire_requests": len(captures), "model_inference_calls": 0,
                        "credential_headers_attempted": len(credential_attempts),
                        "cli_sandbox": "read-only", "strict_config": True,
                        "host_permission_blocks": 0, "builtin_tool_counts": [
                            len(body.get("tools", [])) for body in captures],
                        "target_authorization_and_denial_preserved": True,
                        "actual_image_sha256": hashlib.sha256(image).hexdigest() if image else None,
                        "host_instruction_files_unchanged": True,
                        "wire_file_sha256": wire_hashes,
                        "source_sha256": {str(source): hashlib.sha256(source.read_bytes()).hexdigest()
                            for source in (Path(__file__), Path(__file__).with_name("codex_reasoner.py"))}})
            finally:
                server.shutdown()
                server.server_close()
                thread.join(timeout=2)


if __name__ == "__main__":
    unittest.main()
