# SPDX-License-Identifier: MIT
"""Fast transport contracts; real durable storage is covered in Vitest."""
import contextlib
import io
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import unittest
from unittest.mock import patch
from stock_fault_matrix import stop_owned_proof

fixture = runpy.run_path(str(Path(__file__).with_name("stock-hermes-v2026.8.31.py")))
request = fixture["request_json_result"]
globals_ = request.__globals__


class Response:
    def __init__(self, status=201, body=b'{"saved":true}', headers=None):
        self.status, self.body = status, body
        self.headers = headers or {"Content-Type": "application/json"}

    def read(self):
        return self.body

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False


class MutationContracts(unittest.TestCase):
    def setUp(self):
        globals_["_stock_injected_sites"].clear()
        globals_["_stock_mutation_count"] = 0
        globals_["_stock_fault_enabled"] = True

    def tearDown(self):
        globals_["_stock_fault_enabled"] = False

    def strategy(self):
        strategy = fixture["StockMutationReceipt"]("POST")
        strategy.site = 99
        return strategy

    def test_before_dispatch_requires_fenced_absence_then_replays_frozen_body(self):
        requests = []
        def open_(req, **_kwargs):
            requests.append(req)
            return Response(200, b'{"state":"cancelled"}') if req.method == "GET" else Response()
        with patch.dict(os.environ, UNBOUND_STOCK_LOSS="before:1"), patch("urllib.request.urlopen", open_), contextlib.redirect_stdout(io.StringIO()) as output:
            result = request("http://127.0.0.1", "/__stock/test", method="POST", payload={"id": "frozen"}, reconcile=self.strategy())
        self.assertEqual(result, (201, {"saved": True}))
        self.assertEqual([req.method for req in requests], ["GET", "POST"])
        self.assertEqual(requests[1].data, b'{"id": "frozen"}')
        self.assertEqual(globals_["_stock_injected_sites"], {99})
        self.assertEqual([json.loads(line)["qualification"] for line in output.getvalue().splitlines()], ["stock_loss_injected", "dev_proxy_reconcile"])

    def test_after_dispatch_reads_exact_response_without_replay(self):
        requests = []
        def open_(req, **_kwargs):
            requests.append(req.method)
            receipt = {"state": "completed", "status": 201, "body": '{"saved":true}', "retryAfter": None}
            return Response(200, json.dumps(receipt).encode()) if req.method == "GET" else Response()
        with patch.dict(os.environ, UNBOUND_STOCK_LOSS="after:1"), patch("urllib.request.urlopen", open_), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(request("http://127.0.0.1", "/__stock/test", method="POST", payload={}, reconcile=self.strategy()), (201, {"saved": True}))
        self.assertEqual(requests, ["POST", "GET"])

    def test_started_incomplete_is_precise_unknown_and_never_replayed(self):
        requests = []
        def open_(req, **_kwargs):
            requests.append(req.method)
            return Response(200, b'{"state":"started"}') if req.method == "GET" else Response()
        with patch.dict(os.environ, UNBOUND_STOCK_LOSS="after:1"), patch("urllib.request.urlopen", open_), contextlib.redirect_stdout(io.StringIO()) as output:
            with self.assertRaisesRegex(fixture["StockMutationOutcomeUnknown"], "stock_mutation_outcome_unknown method=POST site=99 reason=receipt_unavailable_or_incomplete"):
                request("http://127.0.0.1", "/__stock/test", method="POST", payload={}, reconcile=self.strategy())
        self.assertEqual(requests, ["POST", "GET"])
        event = json.loads(output.getvalue().splitlines()[-1])
        self.assertEqual(event["verdict"], "unknown")
        self.assertEqual(event["site"], 99)

    def test_raw_media_replay_keeps_bytes_and_headers_with_a_fresh_fenced_identity(self):
        requests = []
        strategy = self.strategy()
        original_id = strategy.request_id
        def open_(req, **_kwargs):
            requests.append(req)
            return Response(200, b'{"state":"cancelled"}') if req.method == "GET" else Response()
        data = bytes([0, 255, 13, 10])
        with patch.dict(os.environ, UNBOUND_STOCK_LOSS="before:1"), patch("urllib.request.urlopen", open_), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(request("http://127.0.0.1", "/__stock/media", method="POST", raw_data=data,
                headers={"Content-Type": "application/octet-stream", "X-Media-Action-Id": "frozen-action"},
                reconcile=strategy), (201, {"saved": True}))
        self.assertIn(original_id, requests[0].full_url)
        self.assertNotEqual(requests[1].get_header("X-stock-mutation-id"), original_id)
        self.assertEqual(requests[1].data, data)
        self.assertEqual(requests[1].get_header("Content-type"), "application/octet-stream")
        self.assertEqual(requests[1].get_header("X-media-action-id"), "frozen-action")

    def test_recovered_quota_refusal_preserves_real_status_body_and_retry_after(self):
        requests = []
        def open_(req, **_kwargs):
            requests.append(req.method)
            receipt = {"state": "completed", "status": 429, "body": '{"error":"rate_limited"}', "retryAfter": "60"}
            return Response(200, json.dumps(receipt).encode()) if req.method == "GET" else Response(429,
                b'{"error":"rate_limited"}', {"Content-Type": "application/json", "Retry-After": "60"})
        metadata = {}
        with patch.dict(os.environ, UNBOUND_STOCK_LOSS="after:1"), patch("urllib.request.urlopen", open_), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(request("http://127.0.0.1", "/__stock/test", method="POST", payload={},
                reconcile=self.strategy(), response_metadata=metadata), (429, {"error": "rate_limited"}))
        self.assertEqual(metadata, {"retryAfter": "60"})
        self.assertEqual(requests, ["POST", "GET"])

    def test_second_transport_loss_is_unknown_without_a_third_mutation(self):
        requests = []
        def open_(req, **_kwargs):
            requests.append(req.method)
            if req.method == "GET":
                return Response(200, b'{"state":"cancelled"}')
            raise fixture["DevProxyTransportLost"]("POST", "/__stock/test", 500)
        with patch.dict(os.environ, UNBOUND_STOCK_LOSS="before:1"), patch("urllib.request.urlopen", open_), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(fixture["StockMutationOutcomeUnknown"], "reason=second_transport_loss"):
                request("http://127.0.0.1", "/__stock/test", method="POST", payload={}, reconcile=self.strategy())
        self.assertEqual(requests, ["GET", "POST"])

    def test_matrix_cancellation_joins_only_its_owned_process_group(self):
        with subprocess.Popen([sys.executable, "-c", "import time; print('ready', flush=True); time.sleep(60)"],
                start_new_session=True, stdout=subprocess.PIPE) as child:
            self.assertEqual(child.stdout.readline(), b"ready\n")
            stop_owned_proof(child)
            self.assertIsNotNone(child.poll())


if __name__ == "__main__":
    unittest.main()
