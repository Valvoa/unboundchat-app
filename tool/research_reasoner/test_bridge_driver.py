# SPDX-License-Identifier: MIT
import json
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

from bridge_driver import serve
from codex_reasoner import TRANSPORT_VERSION, ReasonerFailure, private_json


class BridgeBudgetTest(unittest.TestCase):
    def test_early_executor_terminal_cannot_bypass_protocol_validation(self):
        for terminal in (
                {"run_id": "scope-a", "payload": {"status": "passed"}},
                {"version": 1, "operation": "terminal", "run_id": "", "payload": {"status": "passed"}},
                {"version": 1, "operation": "model_response", "run_id": "scope-a", "payload": {"status": "passed"}},
                {"version": 1, "operation": "terminal", "run_id": "scope-a", "payload": {"status": None}}):
            with self.subTest(terminal=terminal), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                private_json(root / "terminal.json", terminal)
                with patch("bridge_driver.reason") as model:
                    with self.assertRaisesRegex(ReasonerFailure, "invalid_executor_terminal"):
                        serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5)
                    model.assert_not_called()
                self.assertTrue(json.loads((root / "reasoner-terminal.json").read_text())["payload"]["fatal"])

    def test_active_executor_stop_retires_reasoner_without_late_model_response(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            private_json(root / "model-000001.request.json", {
                "version": 1, "run_id": "scope-a", "sequence": 1,
                "operation": "model_request", "payload": {"messages": [], "tools": []}})
            def cancelled(*args, **kwargs):
                private_json(root / "terminal.json", {
                    "version": 1, "operation": "terminal", "run_id": "scope-a", "payload": {"status": "cancelled"}})
                self.assertTrue(kwargs["cancellation_check"]())
                raise ReasonerFailure("own_model_cancelled")
            with patch("bridge_driver.reason", side_effect=cancelled):
                result = serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5)
            self.assertEqual(result["executor_status"], "cancelled")
            self.assertTrue(result["owned_reasoner_cancelled"])
            self.assertFalse((root / "model-000001.response.json").exists())
            self.assertEqual(json.loads((root / "reasoner-ledger.json").read_text())["calls"][0][
                "failure"], "own_model_cancelled")

    def test_foreign_terminal_during_reasoning_fails_identity_validation(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            private_json(root / "model-000001.request.json", {
                "version": 1, "run_id": "scope-a", "sequence": 1,
                "operation": "model_request", "payload": {"messages": [], "tools": []}})
            def foreign(*args, **kwargs):
                private_json(root / "terminal.json", {
                    "version": 1, "operation": "terminal", "run_id": "scope-b", "payload": {"status": "passed"}})
                kwargs["cancellation_check"]()
            with patch("bridge_driver.reason", side_effect=foreign):
                result = serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5)
            self.assertEqual(result["failure"], "terminal_run_identity_mismatch")

    def test_rejected_completion_usage_is_not_lost(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            private_json(root / "model-000001.request.json", {
                "version": 1, "run_id": "scope-a", "sequence": 1,
                "operation": "model_request", "payload": {"messages": [], "tools": []}})
            measured = {"input_tokens": 100, "output_tokens": 10}
            with patch("bridge_driver.reason", side_effect=ReasonerFailure(
                    "out_of_band_tool_attempt", usage=measured)):
                result = serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5)
            saved = json.loads((root / "reasoner-ledger.json").read_text())
            self.assertEqual(saved["calls"][0]["usage"], measured)
            self.assertEqual(result["failure"], "out_of_band_tool_attempt")

    def test_restart_cannot_reset_trial_deadline_or_change_budget(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            private_json(root / "reasoner-ledger.json", {
                "calls": [], "limits": {"seconds": 10, "model_calls": 2,
                    "tokens": 100, "per_call_seconds": 5, "request_bytes": 180000, "response_bytes": 80000},
                "deadline_unix": time.time() - 1})
            self.assertEqual(serve(root, seconds=10, calls=2, tokens=100,
                                   per_call_seconds=5)["failure"], "campaign_deadline_exceeded")
            with self.assertRaisesRegex(ReasonerFailure, "resume_budget_mismatch"):
                serve(root, seconds=20, calls=2, tokens=100, per_call_seconds=5)

    def test_exhausted_tokens_prevent_another_model_call(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            private_json(root / "reasoner-ledger.json", {
                "transport": TRANSPORT_VERSION,
                "calls": [{"sequence": 1, "usage": {"input_tokens": 90, "output_tokens": 10}}],
                "limits": {"seconds": 10, "model_calls": 2, "tokens": 100, "per_call_seconds": 5, "request_bytes": 180000, "response_bytes": 80000},
                "deadline_unix": time.time() + 10})
            private_json(root / "model-000002.request.json", {
                "version": 1, "run_id": "test", "sequence": 2,
                "operation": "model_request", "payload": {"messages": [], "tools": []}})
            with patch("bridge_driver.reason") as model:
                result = serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5)
                model.assert_not_called()
            self.assertEqual(result["failure"], "between_call_token_budget_exceeded")
            response = json.loads((root / "model-000002.response.json").read_text())
            self.assertEqual(response["sequence"], 2)
            self.assertEqual(response["payload"]["failure"], result["failure"])

    def test_receipt_is_persisted_before_response_and_matches_identity(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            private_json(root / "model-000001.request.json", {
                "version": 1, "run_id": "scope-a", "sequence": 1,
                "operation": "model_request", "payload": {"messages": [], "tools": []}})
            output = {"reply": {"content": "partial", "tool_calls": [], "complete": True},
                      "usage": {"input_tokens": 10, "output_tokens": 5}, "elapsed_ms": 2}
            real_write = private_json
            def observe(path, data):
                if path.name.endswith(".response.json"):
                    ledger = json.loads((root / "reasoner-ledger.json").read_text())
                    self.assertEqual(ledger["calls"][0]["usage"], output["usage"])
                    self.assertEqual(data["run_id"], "scope-a")
                    real_write(root / "terminal.json", {"version": 1, "operation": "terminal", "run_id": "scope-a", "payload": {"status": "passed"}})
                real_write(path, data)
            with patch("bridge_driver.reason", return_value=output), patch("owned_request_protocol.private_json", side_effect=observe):
                result = serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5)
            self.assertEqual(result["executor_status"], "passed")
            self.assertEqual(result["calls"], 1)

    def test_declared_byte_budgets_reach_model_and_cannot_change_on_resume(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            private_json(root / "model-000001.request.json", {
                "version": 1, "run_id": "scope-a", "sequence": 1,
                "operation": "model_request", "payload": {"messages": [], "tools": []}})
            def complete(*args, **kwargs):
                self.assertEqual(kwargs["max_request_bytes"], 1048576)
                self.assertEqual(kwargs["max_response_bytes"], 80000)
                private_json(root / "terminal.json", {"version": 1, "operation": "terminal",
                    "run_id": "scope-a", "payload": {"status": "passed"}})
                return {"reply": {"content": "done", "tool_calls": [], "complete": True},
                        "usage": {"input_tokens": 10, "output_tokens": 5}, "elapsed_ms": 1}
            with patch("bridge_driver.reason", side_effect=complete):
                serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5,
                      request_bytes=1048576)
            limits = json.loads((root / "reasoner-ledger.json").read_text())["limits"]
            self.assertEqual(limits["request_bytes"], 1048576)
            self.assertEqual(limits["response_bytes"], 80000)
            with patch("bridge_driver.reason") as model:
                with self.assertRaisesRegex(ReasonerFailure, "resume_budget_mismatch"):
                    serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5)
                model.assert_not_called()

    def test_invalid_byte_budgets_reject_before_creating_trial(self):
        for options in ({"request_bytes": True}, {"request_bytes": 1048577},
                        {"response_bytes": 4095}, {"response_bytes": 80001}):
            with self.subTest(options=options), tempfile.TemporaryDirectory() as directory:
                with patch("bridge_driver.reason") as model:
                    with self.assertRaisesRegex(ReasonerFailure, "invalid_transport_byte_budget"):
                        serve(Path(directory), **options)
                    model.assert_not_called()

    def test_receipt_committed_but_response_lost_does_not_repeat_reasoning(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            private_json(root / "reasoner-ledger.json", {
                "transport": TRANSPORT_VERSION,
                "run_id": "scope-a", "calls": [{"sequence": 1, "usage": {
                    "input_tokens": 10, "output_tokens": 1}}],
                "limits": {"seconds": 10, "model_calls": 2, "tokens": 100,
                           "per_call_seconds": 5, "request_bytes": 180000, "response_bytes": 80000}, "deadline_unix": time.time() + 10})
            private_json(root / "model-000001.request.json", {
                "version": 1, "run_id": "scope-a", "sequence": 1,
                "operation": "model_request", "payload": {"messages": [], "tools": []}})
            with patch("bridge_driver.reason") as model:
                with self.assertRaisesRegex(ReasonerFailure, "committed_receipt"):
                    serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5)
                model.assert_not_called()
            terminal = json.loads((root / "reasoner-terminal.json").read_text())
            self.assertEqual(terminal["run_id"], "scope-a")
            self.assertEqual(terminal["payload"]["failure"], "committed_receipt_without_response")

    def test_v5_interrupted_attempt_is_reserved_and_never_replayed(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            private_json(root / "model-000001.request.json", {
                "version": 1, "run_id": "scope-a", "sequence": 1,
                "operation": "model_request", "payload": {"messages": [], "tools": []}})
            with patch("bridge_driver.reason", side_effect=KeyboardInterrupt):
                with self.assertRaises(KeyboardInterrupt):
                    serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5)
            saved = json.loads((root / "reasoner-ledger.json").read_text())
            with patch("bridge_driver.reason", side_effect=AssertionError("automatic_replay")) as model:
                with self.assertRaisesRegex(ReasonerFailure, "unresolved_model_attempt"):
                    serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5)
                model.assert_not_called()
            self.assertEqual(saved["calls"], [{"sequence": 1, "attempt_state": "executing"}])
            self.assertEqual(saved["run_id"], "scope-a")
            terminal = json.loads((root / "reasoner-terminal.json").read_text())
            self.assertEqual(terminal["payload"]["failure"], "unresolved_model_attempt")

    def test_v5_legacy_trace_without_reservation_cannot_replay(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            private_json(root / "model-000001.request.json", {
                "version": 1, "run_id": "scope-a", "sequence": 1,
                "operation": "model_request", "payload": {"messages": [], "tools": []}})
            private_json(root / "model-000001.request-trace" / "execution.json",
                         {"child_started": True})
            with patch("bridge_driver.reason") as model:
                with self.assertRaisesRegex(ReasonerFailure, "unresolved_model_attempt"):
                    serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5)
                model.assert_not_called()

    def test_completed_cohort_cannot_resume_with_different_instruction_transport(self):
        for transport in (None, "structured_argument_fields_v2"):
            with self.subTest(transport=transport), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                private_json(root / "reasoner-ledger.json", {
                    "transport": transport, "calls": [{"sequence": 1, "usage": {
                        "input_tokens": 10, "output_tokens": 1}}],
                    "limits": {"seconds": 10, "model_calls": 2, "tokens": 100,
                               "per_call_seconds": 5, "request_bytes": 180000, "response_bytes": 80000}, "deadline_unix": time.time() + 10})
                with patch("bridge_driver.reason") as model:
                    with self.assertRaisesRegex(ReasonerFailure, "resume_transport_mismatch"):
                        serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5)
                    model.assert_not_called()

    def test_protocol_failure_signals_peer_without_invoking_model(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            private_json(root / "model-000001.request.json", {
                "version": 1, "run_id": "scope-a", "sequence": 2,
                "operation": "model_request", "payload": {}})
            with patch("bridge_driver.reason") as model:
                with self.assertRaisesRegex(ReasonerFailure, "invalid_bridge_sequence"):
                    serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5)
                model.assert_not_called()
            terminal = json.loads((root / "reasoner-terminal.json").read_text())
            self.assertTrue(terminal["payload"]["fatal"])
            self.assertEqual(terminal["run_id"], "scope-a")
            self.assertFalse((root / "model-000001.response.json").exists())

    def test_second_driver_cannot_retire_live_owner(self):
        import fcntl
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with (root / "reasoner.lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                with self.assertRaises(BlockingIOError):
                    serve(root, seconds=10, calls=2, tokens=100, per_call_seconds=5)
            self.assertFalse((root / "reasoner-terminal.json").exists())


if __name__ == "__main__":
    unittest.main()
