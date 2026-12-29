# SPDX-License-Identifier: MIT
"""Transport conformance checks; these do not execute a research workload."""

import json
import codex_reasoner
import base64
import os
from pathlib import Path
import tempfile
import subprocess
import sys
import time
import unittest
from unittest.mock import Mock, patch

from codex_reasoner import ReasonerFailure, attach_request_images, completed_usage, parse_events, private_json, reason


def events(reply=None, usage=None, extra=()):
    reply = reply or {"content": "Sources disagree.", "tool_calls": [], "complete": True}
    usage = usage or {"input_tokens": 100, "cached_input_tokens": 20, "output_tokens": 15}
    return "\n".join(json.dumps(e) for e in [*extra,
        {"type": "item.completed", "item": {"type": "agent_message", "text": json.dumps(reply)}},
        {"type": "turn.completed", "usage": usage}])


class ReasonerTransportTest(unittest.TestCase):
    def setUp(self):
        # Unit/synthetic-process cases never load an account's model catalog.
        # The opt-in wire qualification separately exercises the real catalog.
        catalog = patch("codex_reasoner.isolated_model_catalog", side_effect=
                        lambda work, environment: (work / "synthetic-model-catalog.json", {}))
        catalog.start()
        self.addCleanup(catalog.stop)

        bounded_streams = getattr(codex_reasoner, "BoundedProcessIO", None)
        def streams(process, limit):
            if not isinstance(process, Mock):
                return bounded_streams(process, limit)
            output, diagnostic = process.communicate()
            return Mock(stdout=output, stderr=diagnostic, metadata={
                "stdout_truncated": False, "stderr_truncated": False})
        pipes = patch("codex_reasoner.BoundedProcessIO", side_effect=streams, create=True)
        pipes.start()
        self.addCleanup(pipes.stop)

    def test_cancellation_reaps_real_owned_cli_and_child_without_touching_foreign_process(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cli = root / "synthetic-cli"
            printed = root / "first-line-printed"
            cli.write_text("#!" + sys.executable + "\n" +
                "import json,pathlib,signal,subprocess,sys,time\n"
                "data=sys.stdin.read()\n"
                "child=subprocess.Popen([sys.executable,'-c','import time;time.sleep(30)'])\n"
                "def retire(*args):\n child.wait(timeout=2);sys.exit(0)\n"
                "signal.signal(signal.SIGTERM,retire)\n"
                "print(json.dumps({'child_pid':child.pid,'input_bytes':len(data)}),flush=True)\n"
                "pathlib.Path(" + repr(str(printed)) + ").touch()\n"
                "time.sleep(30)\n")
            cli.chmod(0o700)
            foreign = subprocess.Popen([sys.executable, "-c", "import time;time.sleep(30)"],
                                       start_new_session=True)
            deadline = time.monotonic() + 30
            cancelled_at = []

            def cancel_after_first_line():
                # Cancel only once the CLI has printed, so the trace holds the line.
                if printed.exists():
                    cancelled_at.append(time.monotonic())
                    return True
                if time.monotonic() > deadline:
                    raise AssertionError("synthetic CLI never printed its first line")
                return False

            try:
                with self.assertRaisesRegex(ReasonerFailure, "own_model_cancelled") as failure:
                    reason({"messages": [], "tools": []}, executable=str(cli),
                           timeout_seconds=60, output_directory=root / "trace",
                           cancellation_check=cancel_after_first_line)
                self.assertLess(time.monotonic() - cancelled_at[0], 4)
                self.assertIsNone(failure.exception.usage)
                trace = json.loads((root / "trace/events.json").read_text())
                event = json.loads(trace["jsonl"])
                self.assertGreater(event["input_bytes"], 0)
                self.assertFalse(Path(f"/proc/{event['child_pid']}").exists())
                self.assertIsNone(foreign.poll())
                receipt = json.loads((root / "trace/execution.json").read_text())
                self.assertFalse(receipt["timed_out"])
                self.assertEqual(receipt["usage_status"], "unknown_after_cancellation")
            finally:
                foreign.terminate()
                foreign.wait(timeout=3)

    def test_stream_overflow_is_bounded_and_preserves_available_usage(self):
        for stream in ("stdout", "stderr"):
            with self.subTest(stream=stream), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                cli = root / "synthetic-cli"
                cli.write_text("#!" + sys.executable + "\n" +
                    "import os,sys,time\nsys.stdin.read()\n" +
                    "os.write(1," + repr((events() + "\n").encode()) + ")\n" +
                    "time.sleep(0.05)\n" +
                    "os.write(" + ("1" if stream == "stdout" else "2") + ",b'x'*200000)\n" +
                    "time.sleep(2)\n")
                cli.chmod(0o700)
                started = time.monotonic()
                with self.assertRaisesRegex(ReasonerFailure,
                        "response_byte_budget_exceeded" if stream == "stdout" else
                        "diagnostic_byte_budget_exceeded") as failure:
                    reason({"messages": [], "tools": []}, executable=str(cli),
                           max_response_bytes=4096, timeout_seconds=10,
                           output_directory=root / "trace")
                self.assertLess(time.monotonic() - started, 2)
                self.assertEqual(failure.exception.usage["input_tokens"], 100)
                receipt = json.loads((root / "trace/execution.json").read_text())
                self.assertTrue(receipt[stream + "_truncated"])
                self.assertTrue(receipt["direct_child_reaped"])
                for filename in ("events.json", "diagnostic.json"):
                    self.assertLess((root / "trace" / filename).stat().st_size, 26000)

    def test_real_stream_exchange_preserves_valid_reply_and_timeout_usage(self):
        for timed_out in (False, True):
            with self.subTest(timed_out=timed_out), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                cli = root / "synthetic-cli"
                cli.write_text("#!" + sys.executable + "\n" +
                    "import os,sys,time\n" +
                    "os.write(1," + repr((events() + "\n").encode()) + ")\n" +
                    "sys.stdin.read()\n" + ("time.sleep(30)\n" if timed_out else ""))
                cli.chmod(0o700)
                request = {"messages": [{"content": "x" * 100000}], "tools": []}
                options = dict(executable=str(cli), timeout_seconds=0.5 if timed_out else 5,
                               output_directory=root / "trace")
                if timed_out:
                    with self.assertRaisesRegex(ReasonerFailure, "reasoner_deadline_exceeded") as failure:
                        reason(request, **options)
                    self.assertEqual(failure.exception.usage["output_tokens"], 15)
                    receipt = json.loads((root / "trace/execution.json").read_text())
                    self.assertTrue(receipt["timed_out"])
                    self.assertFalse(receipt["stdout_truncated"])
                else:
                    result = reason(request, **options)
                    self.assertEqual(result["reply"]["content"], "Sources disagree.")
                    self.assertEqual(result["usage"]["input_tokens"], 100)

    def test_does_not_invent_optional_reasoning_breakdown(self):
        _, usage = parse_events(events())
        self.assertNotIn("reasoning_output_tokens", usage)

    def test_failed_completed_reply_keeps_actual_token_usage(self):
        process = unittest.mock.Mock()
        process.returncode = 0
        process.communicate.return_value = (events(extra=[{
            "type": "item.started", "item": {"type": "command_execution"}}]), "")
        with patch("codex_reasoner.subprocess.Popen", return_value=process):
            with self.assertRaisesRegex(ReasonerFailure, "out_of_band") as failure:
                reason({"messages": [], "tools": []})
        self.assertEqual(failure.exception.usage["input_tokens"], 100)
        self.assertIsNone(completed_usage('{"type":"turn.failed"}'))

    def test_rejects_out_of_band_execution_even_with_valid_final_answer(self):
        for kind in ("command_execution", "web_search", "mcp_tool_call", "file_change", "new_unknown_tool"):
            with self.subTest(kind=kind), self.assertRaisesRegex(ReasonerFailure, "out_of_band"):
                parse_events(events(extra=[{"type": "item.started", "item": {"type": kind}}]))

    def test_isolation_config_warning_fails_closed(self):
        with self.assertRaisesRegex(ReasonerFailure, "setup_error"):
            parse_events(events(extra=[{"type": "item.completed", "item": {
                "type": "error", "message": "Codex is ignoring 1 unrecognized configuration setting."}}]))

    def test_startup_banner_setting_is_local_to_each_child(self):
        process = unittest.mock.Mock()
        process.returncode = 0
        process.communicate.return_value = (events(), "")
        with patch("codex_reasoner.subprocess.Popen", return_value=process) as launch:
            reason({"messages": [], "tools": []})
        command = launch.call_args.args[0]
        index = command.index("suppress_unstable_features_warning=true")
        self.assertEqual(command[index - 1], "-c")

    def test_declared_context_budget_is_enforced_before_cli_admission(self):
        request = {"messages": [{"role": "tool", "content": "A" * 240000}], "tools": []}
        process = unittest.mock.Mock()
        process.returncode = 0
        process.communicate.return_value = (events(), "")
        with patch("codex_reasoner.subprocess.Popen", return_value=process) as launch:
            with self.assertRaisesRegex(ReasonerFailure, "context_byte_budget_exceeded"):
                reason(request, max_request_bytes=180000)
            launch.assert_not_called()
            result = reason(request, max_request_bytes=1048576)
            self.assertTrue(result["reply"]["complete"])
            self.assertEqual(launch.call_count, 1)

    def test_declared_skill_catalog_warning_is_not_tool_execution(self):
        reply, _ = parse_events(events(extra=[{"type": "item.completed", "item": {
            "type": "error", "message": "Exceeded skills context budget. All skill descriptions were removed."}}]))
        self.assertTrue(reply["complete"])

    def test_partial_turn_cannot_be_reported_completed(self):
        with self.assertRaisesRegex(ReasonerFailure, "incomplete"):
            parse_events(json.dumps({"type": "item.completed", "item": {
                "type": "agent_message", "text": '{"content":"done","tool_calls":[],"complete":true}'}}))

    def test_completion_cannot_have_pending_mutations(self):
        with self.assertRaisesRegex(ReasonerFailure, "pending_tools"):
            parse_events(events({"content": "Saved.", "complete": True, "tool_calls": [
                {"name": "write_file", "arguments_json": '{"path":"/chat/report.md"}'}]}))

    def test_boolean_and_negative_token_counts_are_invalid(self):
        for value in (True, -1, 1.5):
            with self.subTest(value=value), self.assertRaisesRegex(ReasonerFailure, "token_usage"):
                parse_events(events(usage={"input_tokens": value, "cached_input_tokens": 0, "output_tokens": 1}))

    def test_structured_fields_preserve_code_objects_arrays_null_and_omission(self):
        code = 'const report = "quoted";\nconsole.log(`line\\n`);'
        fields = [{"name": "code", "value": code}, {"name": "options", "value": {
            "object_fields": [{"name": "null", "value": None}, {"name": "rows", "value": [
                {"object_fields": [{"name": "value", "value": 41.8}]}, 84, True]}]}}]
        reply, _ = parse_events(events({"content": "", "complete": False, "tool_calls": [
            {"name": "execute_code", "argument_fields": fields}]}))
        arguments = json.loads(reply["tool_calls"][0]["arguments_json"])
        self.assertEqual(arguments, {"code": code, "options": {"null": None, "rows": [
            {"value": 41.8}, 84, True]}})
        self.assertNotIn("omitted", arguments)

    def test_structured_duplicate_fields_are_not_silently_collapsed(self):
        with self.assertRaisesRegex(ReasonerFailure, "duplicate_argument"):
            parse_events(events({"content": "", "complete": False, "tool_calls": [
                {"name": "write_file", "argument_fields": [
                    {"name": "path", "value": "a"}, {"name": "path", "value": "b"}]}]}))

    def test_malformed_arguments_reach_production_validator_verbatim(self):
        for arguments in ('{"program":"unfinished', '[]', 'null'):
            with self.subTest(arguments=arguments):
                reply, usage = parse_events(events({"content": "", "complete": False,
                    "tool_calls": [{"name": "execute_code", "arguments_json": arguments}]}))
                self.assertEqual(reply["tool_calls"][0]["arguments_json"], arguments)
                self.assertEqual(usage["output_tokens"], 15)

    def test_private_protocol_files_are_atomic_and_protected(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "response.json"
            private_json(path, {"sequence": 1})
            self.assertEqual(json.loads(path.read_text()), {"sequence": 1})
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertFalse(path.with_suffix(".json.tmp").exists())

    def test_app_inline_image_attachment_preserves_binding_bytes_and_private_mode(self):
        data = b"\x89PNG\r\n\x1a\nfixture"
        original = {"messages": [{"role": "tool", "content": [{"type": "image_url", "image_url": {
            "url": "data:image/png;base64," + base64.b64encode(data).decode(), "detail": "high"}}]}], "tools": []}
        with tempfile.TemporaryDirectory() as directory:
            prepared, images, receipts = attach_request_images(original, Path(directory))
            self.assertEqual(images[0].read_bytes(), data)
            self.assertEqual(images[0].stat().st_mode & 0o777, 0o600)
            self.assertEqual(receipts[0]["detail"], "high")
            self.assertEqual(receipts[0]["role"], "tool")
            self.assertEqual(prepared["messages"][0]["content"][0]["type"], "text")
            self.assertEqual(original["messages"][0]["content"][0]["type"], "image_url")

    def test_external_image_urls_are_never_fetched_or_replaced_with_fake_evidence(self):
        request = {"messages": [{"content": [{"type": "input_image", "image_url": "https://example.test/secret"}]}]}
        with tempfile.TemporaryDirectory() as directory, self.assertRaisesRegex(ReasonerFailure, "non_inline"):
            attach_request_images(request, Path(directory))

    def test_context_rejected_before_starting_reasoner(self):
        with patch("codex_reasoner.subprocess.Popen") as start:
            with self.assertRaisesRegex(ReasonerFailure, "context_byte_budget"):
                reason({"messages": [{"content": "x" * 200}], "tools": []}, max_request_bytes=10)
            start.assert_not_called()

    def test_api_keys_not_inherited_and_only_advertised_calls_allowed(self):
        process = unittest.mock.Mock()
        process.returncode = 0
        process.communicate.return_value = (events({"content": "", "complete": False, "tool_calls": [
            {"name": "hidden_tool", "arguments_json": "{}"}]}), "")
        with patch.dict(os.environ, {"OPENROUTER_API_KEY": "test-value", "CODEX_API_KEY": "test-value"}):
            with patch("codex_reasoner.subprocess.Popen", return_value=process) as start:
                with self.assertRaisesRegex(ReasonerFailure, "unadvertised"):
                    reason({"messages": [], "tools": []})
                passed = start.call_args.kwargs["env"]
                self.assertNotIn("OPENROUTER_API_KEY", passed)
                self.assertNotIn("CODEX_API_KEY", passed)


class OwnedGroupSignalTest(unittest.TestCase):
    def test_retirement_signals_only_a_real_process_group(self):
        from unittest.mock import MagicMock, call
        import signal

        def retire(pid):
            streams = object.__new__(codex_reasoner.BoundedProcessIO)
            streams.process = Mock(pid=pid)
            streams.process.stdin.closed = True
            streams.process.poll.return_value = 0
            streams.selector = Mock()
            streams.selector.get_map.return_value = {}
            streams.selector.select.return_value = []
            with patch("codex_reasoner.os.killpg") as kill:
                streams.retire()
            streams.process.wait.assert_called_once_with(timeout=3)
            return kill

        for pid in (MagicMock(), None, True, False, 0, 1, -1):
            with self.subTest(pid=pid):
                retire(pid).assert_not_called()
        self.assertEqual(retire(4242).call_args_list,
                         [call(4242, signal.SIGTERM), call(4242, signal.SIGKILL)])


if __name__ == "__main__":
    unittest.main()
