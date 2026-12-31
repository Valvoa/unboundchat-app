# SPDX-License-Identifier: MIT
"""Exercise the relay with an unmodified, commit-pinned stock Hermes client."""

from __future__ import annotations

import argparse
import asyncio
import contextlib
import contextvars
import inspect
import functools
import base64
import hashlib
import http.client
import json
import math
import os
import runpy
import subprocess
import sys
import tempfile
import time
import threading
from email.utils import parsedate_to_datetime
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path
from typing import Any, Callable


EXPECTED_HERMES_COMMIT = os.environ.get("HERMES_STOCK_EXPECTED_COMMIT", "d923a5eb487a17c0a68801bba9ef0f56c81040a8")
# Exact reviewed releases only: a new tag/commit needs a source review of the
# waiter's default and an explicit entry here, never a guessed fallback.
CLARIFY_TIMEOUT_DEFAULTS = {
    "d923a5eb487a17c0a68801bba9ef0f56c81040a8": ("v0.22.2", 3600),
    "bf0203a794a07aac3ff764972ab9087baa4e4f4e": ("v0.22.5", 3600),
    "ae2a81ccc00e9b7c06301523e5bb09608397149c": ("v0.23.2", 90),
    "caafe5389ae585ef77387a962aee05b1bcf17029": ("v0.23.3", 90),
    "8fc0374447313e276f6b9a2764bfc750190c966a": ("v0.23.4", 90),
    "a428f5344f777ccafe389c79d5b09384abef1437": ("v0.23.5", 90),
    "a6d60eda2aa6d0bf59189a79647ca8e35600a141": ("v0.23.6", 90),
    "364f6582025d4c9c85690e1030924699f175b02d": ("v1.0.7", 90),
    "a6a705983d77be85fa50121eb5f7768f4f6c321d": ("v1.0.8", 90),
    "064c0c9df2d1df27a813b5978bcd11fd757dcb2d": ("v1.1.0", 90),
    "4f19896848cf7d09d934ec99c12f1c2e6c7de6ec": ("v1.1.1", 90),
    "d8778557d325ba4ad5c7da02ec9717c7e7b72e66": ("v1.1.2", 90),
}
# Reviewed releases that keep a typed number as the answer after "Other".
# Every release above without an entry here resolves it to an option label.
CLARIFY_LITERAL_NUMBERS = {
    "d8778557d325ba4ad5c7da02ec9717c7e7b72e66",
}
STOCK_CLARIFY_TIMEOUT = 0
GATEWAY_PREFIX = "gw-stock-hermes-v2026-8-31-"
STOCK_BEARER = "stock-hermes-test-identity"
EXPECTED_DEFAULT_PROFILE = "linked"
RICH_CAPABILITY_OFFER = (
    "typed_text_actions,typed_text_events,history_gaps,long_text,"
    "reaction_snapshots,reply_references,rich_text_events,transient_status"
)
RICH_OPTIONAL_CAPABILITIES = [
    "long_text",
    "reaction_snapshots",
    "reply_references",
    "rich_text_events",
    "transient_status",
]
LINKED_CAPABILITY_OFFER = (
    RICH_CAPABILITY_OFFER
    + ",conversation_threads,interactive_prompts,linked_threads,live_stop"
)
LINKED_OPTIONAL_CAPABILITIES = [
    "conversation_threads",
    "interactive_prompts",
    "linked_threads",
    "live_stop",
    *RICH_OPTIONAL_CAPABILITIES,
]
sys.dont_write_bytecode = True


def fixed_long_text(label: str, fill: str) -> str:
    prefix = f"{label}\n"
    suffix = "\nEND"
    value = prefix + fill * (9000 - len(prefix) - len(suffix)) + suffix
    assert len(value) == 9000
    return value


class NonJsonRelayResponse(RuntimeError):
    """Response metadata only; never retain a server stack or response content."""

    def __init__(self, method: str, path: str, status: int):
        self.method, self.path, self.status = method, path, status
        self.code = status
        super().__init__(f"{type(self).__name__}: {method} HTTP {status}; invalid_object_body")


class DevProxyTransportLost(NonJsonRelayResponse):
    """The local dev proxy lost the response; mutation outcome is unknown."""


class StockRequestTimeout(TimeoutError):
    """Keep the original across Python 3.12's executor exception conversion.

    asyncio._convert_future_exc recreates exact TimeoutError instances because
    concurrent.futures.TimeoutError aliases the builtin. A subtype crosses that
    boundary unchanged, retaining the genuine HTTP exception as the cause.
    """

    def __init__(self, original: TimeoutError):
        self.original = original
        super().__init__(*original.args)


class _StockReadTimeout:
    def __init__(self, error: StockRequestTimeout):
        self.error = error


async def _stock_read_outcome(read_page: Callable[..., Any], *args, **kwargs):
    try:
        return await read_page(*args, **kwargs)
    except StockRequestTimeout as error:
        # A detached shield reports task exceptions to the loop. The original
        # timeout still belongs to the read's caller and settlement diagnostics.
        return _StockReadTimeout(error)


def _stock_task_error(task: asyncio.Task[Any]) -> BaseException | None:
    error = task.exception()
    if error is not None:
        return error
    result = task.result()
    return result.error if isinstance(result, _StockReadTimeout) else None


def relay_response_object(raw: bytes, method: str, path: str, status: int,
                          content_type: str) -> dict[str, Any]:
    # ProxyWorker rejects its deferred response with the original fetch error.
    # Miniflare's core entry.worker.js catch returns e.stack as plain-text 500;
    # handlePrettyErrorRequest also returns the stack for Accept: application/json.
    # Match the exact first line, never a substring in HTML or a JSON error.
    lines = raw.splitlines()
    if (status == 500 and content_type.split(";", 1)[0] == "text/plain"
            and lines and lines[0] == b"Error: Network connection lost."
            and all(line.startswith(b"    at ") for line in lines[1:])):
        raise DevProxyTransportLost(method, path, status)
    try:
        value = json.loads(raw.decode("utf-8"))
    except (ValueError, UnicodeError, RecursionError):
        raise NonJsonRelayResponse(method, path, status) from None
    if not isinstance(value, dict):
        raise NonJsonRelayResponse(method, path, status)
    return value


RelayResult = tuple[int, dict[str, Any]]
ReconcileRead = Callable[[str], RelayResult]


class StockReconcile:
    """Explicit opt-in for an owned fixture with no concurrent lifecycle writer."""

    def __init__(self, method: str, route: str,
                 check: Callable[[ReconcileRead], tuple[str, RelayResult | None]]):
        self.method, self.route, self.check = method, route, check


class StockMutationReceipt(StockReconcile):
    """Read the exact response witnessed by the stock-only durable journal.

    This adds no product idempotency. Only a fenced, never-started request may
    be sent again (under a fresh transport ID and the original frozen bytes).
    Started without a completed receipt remains an explicit unknown outcome.
    """

    def __init__(self, method: str):
        self.request_id = str(uuid.uuid4())
        super().__init__(method, "stock_owned_mutation", self.observe)

    def observe(self, read: ReconcileRead) -> tuple[str, RelayResult | None]:
        status, receipt = read("/__stock/mutation-receipt?id=" + self.request_id)
        if status != 200:
            return "unknown", None
        if receipt == {"state": "cancelled"}:
            return "not_applied", None
        if (receipt.get("state") != "completed" or type(receipt.get("status")) is not int
                or not 200 <= receipt["status"] <= 599 or not isinstance(receipt.get("body"), str)):
            return "unknown", None
        code, raw = receipt["status"], receipt["body"].encode("utf-8")
        value = {} if not raw and code < 400 else relay_response_object(raw, self.method, self.route, code, "application/json")
        self.retry_after = receipt.get("retryAfter")
        return "applied", (code, value)


class StockMutationOutcomeUnknown(RuntimeError):
    def __init__(self, method: str, site: int, reason: str):
        super().__init__(f"stock_mutation_outcome_unknown method={method} site={site} reason={reason}")


_stock_mutation_lock = threading.Lock()
_stock_mutation_count = 0
_stock_injected_sites: set[int] = set()
_stock_fault_enabled = False
_stock_reached_sites: set[int] = set()


@functools.cache
def stock_mutation_sites():
    from stock_mutation_inventory import inventory
    return inventory(Path(__file__).read_text())


def stock_mutation_site() -> int:
    # Match the actual AST call, including to_thread wrappers, without retaining
    # frames (which may hold content). Ordinals are stable until a site is added.
    rows = stock_mutation_sites()
    frame = inspect.currentframe()
    try:
        while frame is not None:
            if frame.f_code.co_filename == __file__:
                for index, row in enumerate(rows, 1):
                    if row["line"] <= frame.f_lineno <= row["end"]:
                        return index
            frame = frame.f_back
    finally:
        del frame
    # asyncio.to_thread executes outside the caller's frame. The caller passes
    # its source site through the reconcile object instead (see factory below).
    return 0


def stock_mutation_receipt(method: str, *, legacy: StockReconcile | None = None) -> StockReconcile:
    # Existing low-level fixture contracts still exercise their route-specific
    # strategies. The real proof always owns a durable transport witness.
    if not _stock_fault_enabled and legacy is not None:
        return legacy
    receipt = StockMutationReceipt(method)
    receipt.site = stock_mutation_site()
    return receipt


def stock_inject_loss(method: str, path: str, phase: str, site: int, ordinal: int) -> None:
    """before:N / after:N loses one logical mutation; all visits each site once."""
    setting = os.environ.get("UNBOUND_STOCK_LOSS", "")
    if not setting or not _stock_fault_enabled:
        return
    parts = setting.split(":")
    if len(parts) != 2 or parts[0] not in {"before", "after"} or not (
            parts[1] == "all" or parts[1].isdecimal() and int(parts[1]) > 0):
        raise AssertionError("stock_loss_setting_invalid")
    target = site if parts[1] == "all" else int(parts[1])
    actual = site if parts[1] == "all" else ordinal
    with _stock_mutation_lock:
        if parts[0] != phase or actual != target or site in _stock_injected_sites:
            return
        _stock_injected_sites.add(site)
    print(json.dumps({"qualification": "stock_loss_injected", "phase": phase,
                      "site": site, "mutation": ordinal}), flush=True)
    relay_response_object(b"Error: Network connection lost.", method, path, 500, "text/plain")


def reconcile_channel_delete(channels_path: str, channel_id: str) -> StockReconcile:
    def check(read: ReconcileRead) -> tuple[str, RelayResult | None]:
        status, value = read(channels_path)
        rows = value.get("channels")
        # This route returns the complete topology, not a paginated subset.
        if (status != 200 or not isinstance(rows, list)
                or any(not isinstance(row, dict) or not isinstance(row.get("channelId"), str)
                       for row in rows)):
            return "unknown", None
        if not any(row["channelId"] == channel_id for row in rows):
            return "applied", (204, {})
        # A parent with children is still present too. Replay once to observe
        # the real 409; do not manufacture the rejection that the proof tests.
        return "not_applied", None
    return StockReconcile("DELETE", "/v1/relay/gateways/{gateway}/channels/{channel}", check)


def reconcile_device_registration(gateway_path: str, device_id: str, *,
                                  state_only: bool = False) -> StockReconcile:
    def check(read: ReconcileRead) -> tuple[str, RelayResult | None]:
        query = urllib.parse.urlencode({"deviceId": device_id, "after": 0, "limit": 1})
        status, page = read(f"{gateway_path}/events?{query}")
        if (status == 200 and isinstance(page.get("events"), list)
                and type(page.get("nextCursor")) is int and page["nextCursor"] >= 0):
            # Legacy setup/rotation only needs an active registration. The API
            # has no GET for createdAt or a newly allocated deviceGeneration.
            # Rich callers must stop rather than invent those fields or replay
            # an applied POST (which would refresh expiry and increment revision).
            return ("applied", (201, {})) if state_only else ("unknown", None)
        if status == 404 and page == {"error": "not_found"}:
            # 404 also hides denied/missing gateway access. A successful gateway
            # read is required before absence means this device did not apply.
            access_status, gateway = read(gateway_path)
            if access_status == 200 and gateway.get("gatewayId") == gateway_path.rsplit("/", 1)[1]:
                return "not_applied", None
        return "unknown", None
    return StockReconcile("POST", "/v1/relay/gateways/{gateway}/devices", check)


def reconcile_device_delete(gateway_path: str, device_id: str) -> StockReconcile:
    # These freshly registered devices have one lifecycle writer. Reuse the
    # access-checked presence proof; an unqualified 404 cannot prove deletion.
    presence = reconcile_device_registration(gateway_path, device_id, state_only=True)

    def check(read: ReconcileRead) -> tuple[str, RelayResult | None]:
        verdict, _ = presence.check(read)
        if verdict == "not_applied":  # Absent, with gateway access confirmed.
            return "applied", (204, {})
        if verdict == "applied":  # Still active: replay the original DELETE once.
            return "not_applied", None
        return "unknown", None
    return StockReconcile("DELETE", "/v1/relay/gateways/{gateway}/devices/{device}", check)


def reconcile_capability_profile(profile_path: str, device_id: str,
                                 generation: str, expected_revision: int,
                                 capabilities: list[str]) -> StockReconcile:
    # These callers change an owned profile and offer every requested capability.
    # A matching revision AND value proves the CAS (compare-and-set) committed.
    read_path = profile_path + "&" + urllib.parse.urlencode({"deviceGeneration": generation})
    expected_capabilities = list(capabilities)

    def check(read: ReconcileRead) -> tuple[str, RelayResult | None]:
        status, profile = read(read_path)
        revision = profile.get("capabilityRevision")
        if (status != 200 or profile.get("protocolVersion") != 2
                or profile.get("deviceId") != device_id
                or profile.get("deviceGeneration") != generation
                or type(revision) is not int or not isinstance(profile.get("capabilities"), list)):
            return "unknown", None
        if revision == expected_revision + 1 and profile["capabilities"] == expected_capabilities:
            return "applied", (200, {**profile, "changed": True})
        if revision == expected_revision and profile["capabilities"] != expected_capabilities:
            return "not_applied", None
        return "unknown", None
    return StockReconcile("PUT", "/v1/relay/gateways/{gateway}/devices/{device}/capability-profile", check)


# Distinct short waits share one client pace. Otherwise each new wait can
# spend a fresh burst from the same real pre-auth bucket (writes count too).
_stock_request_lock = threading.Lock()
_stock_next_request: dict[str, float] = {}


def stock_backoff_seconds(attempt: int, retry_after: str | None = None) -> float:
    delay = min(2.0, .25 * 2 ** min(attempt, 3))
    if retry_after is not None:
        try:
            if retry_after.isascii() and retry_after.isdecimal():
                server_delay = float(retry_after)
            else:
                server_delay = parsedate_to_datetime(retry_after).timestamp() - time.time()
            if math.isfinite(server_delay):
                delay = max(delay, server_delay)
            elif server_delay > 0:
                return math.inf
        except (ValueError, TypeError, OverflowError):
            # An unusable header still requires client backoff, never a spin.
            return delay
    return delay


def stock_request_slot(base_url: str, path: str, deadline: float) -> None:
    if not path.startswith("/v1/relay/"):
        return
    with _stock_request_lock:
        now = time.monotonic()
        slot = max(now, _stock_next_request.get(base_url, now))
        if slot >= deadline:
            raise TimeoutError("stock_client_pacing_deadline")
        # Stay below the shared 120/minute pre-auth limit, with room for
        # setup and stock SDK traffic outside this helper. No server override.
        _stock_next_request[base_url] = slot + .6
    if slot > now:
        time.sleep(slot - now)


def request_json(
    base_url: str,
    path: str,
    *,
    method: str = "GET",
    payload: dict[str, Any] | None = None,
    bearer: str | None = None,
    timeout_seconds: float = 15,
    reconcile: StockReconcile | None = None,
    monotonic_deadline: float | None = None,
) -> dict[str, Any]:
    metadata: dict[str, str | None] = {}
    status, value = request_json_result(
        base_url, path, method=method, payload=payload, bearer=bearer,
        timeout_seconds=timeout_seconds, reconcile=reconcile, response_metadata=metadata,
        monotonic_deadline=monotonic_deadline)
    if status >= 400:
        headers = {"Retry-After": metadata["retryAfter"]} if metadata.get("retryAfter") is not None else {}
        raise urllib.error.HTTPError(path, status, "relay_http_error", headers, None)
    return value


def request_json_result(
    base_url: str,
    path: str,
    *,
    method: str = "GET",
    payload: dict[str, Any] | None = None,
    bearer: str | None = None,
    response_metadata: dict[str, str | None] | None = None,
    timeout_seconds: float = 15,
    reconcile: StockReconcile | None = None,
    raw_data: bytes | None = None,
    headers: dict[str, str] | None = None,
    monotonic_deadline: float | None = None,
) -> RelayResult:
    if not math.isfinite(timeout_seconds) or not 0 < timeout_seconds <= 15:
        raise AssertionError("stock request timeout outside bounded contract")
    deadline = time.monotonic() + timeout_seconds
    if monotonic_deadline is not None:
        deadline = min(deadline, monotonic_deadline)
    # Freeze the original bytes, including every client-supplied ID, for replay.
    data = raw_data if raw_data is not None else None if payload is None else json.dumps(payload).encode("utf-8")
    journal = reconcile if isinstance(reconcile, StockMutationReceipt) else None
    mutating = method in {"POST", "PUT", "PATCH", "DELETE"}
    global _stock_mutation_count
    with _stock_mutation_lock:
        if mutating:
            _stock_mutation_count += 1
        ordinal = _stock_mutation_count
    site = getattr(reconcile, "site", 0)
    if mutating and _stock_fault_enabled:
        if reconcile is None:
            raise AssertionError("stock_mutation_settlement_missing")
        _stock_reached_sites.add(site)
    request = urllib.request.Request(
        f"{base_url.rstrip('/')}{path}", data=data, method=method,
        headers={"Accept": "application/json", "Content-Type": "application/json",
                 **(headers or {}),
                 **({"Authorization": f"Bearer {bearer or STOCK_BEARER}"} if bearer or journal else {}),
                 **({"X-Stock-Mutation-Id": journal.request_id} if journal else {})},
    )

    def remaining() -> float:
        budget = deadline - time.monotonic()
        if budget <= 0:
            raise TimeoutError("stock_transport_recovery_deadline")
        return budget

    last_retry_after: str | None = None

    def once() -> RelayResult:
        nonlocal last_retry_after
        diagnostic = _stock_diagnostic.get()
        request_row = diagnostic.request_start() if diagnostic is not None else None
        status = None
        error = None
        try:
            if monotonic_deadline is not None:
                # A queued worker or retry may have expired before pacing.
                remaining()
            stock_request_slot(base_url, path, deadline)
            if mutating:
                stock_inject_loss(method, path, "before", site, ordinal)
            try:
                response = urllib.request.urlopen(request, timeout=remaining())
            except urllib.error.HTTPError as http_error:
                response = http_error
            with response:
                status = response.status
                last_retry_after = response.headers.get("Retry-After")
                if response_metadata is not None:
                    response_metadata["retryAfter"] = last_retry_after
                raw = response.read()
                if mutating:
                    stock_inject_loss(method, path, "after", site, ordinal)
                # Preserve the original contract: any empty success body is {}.
                if not raw and response.status < 400:
                    return response.status, {}
                return response.status, relay_response_object(
                    raw, method, path, response.status, response.headers.get("Content-Type", ""))
        except BaseException as caught:
            error = caught
            if type(caught) is TimeoutError:
                raise StockRequestTimeout(caught) from caught
            raise
        finally:
            if diagnostic is not None:
                diagnostic.request_end(request_row, status=status, error=error)

    def admitted(first: RelayResult | None = None) -> RelayResult:
        attempt = 0
        while True:
            result = once() if first is None else first
            first = None
            remaining()  # A late response cannot satisfy the original budget.
            if result[0] != 429:
                return result
            delay = stock_backoff_seconds(attempt, last_retry_after)
            if delay >= deadline - time.monotonic():
                # Preserve a real refusal, including its header, for callers
                # with a larger outer budget. It is never a successful read.
                return result
            time.sleep(delay)
            attempt += 1
            if journal is not None:
                journal.request_id = str(uuid.uuid4())
                request.add_header("X-Stock-Mutation-Id", journal.request_id)

    try:
        return admitted()
    except DevProxyTransportLost as lost:
        if (reconcile is None or method not in {"POST", "PUT", "PATCH", "DELETE"}
                or reconcile.method != method):
            raise
        def observe() -> tuple[str, RelayResult | None]:
            try:
                def read(read_path: str) -> RelayResult:
                    return request_json_result(base_url, read_path, bearer=bearer or (STOCK_BEARER if journal else None),
                                               timeout_seconds=remaining())
                verdict, result = reconcile.check(read)
                remaining()
            except (OSError, http.client.HTTPException, NonJsonRelayResponse):
                # A failed read is UNKNOWN, never proof that the write did not run.
                verdict, result = "unknown", None
            print(json.dumps({"qualification": "dev_proxy_reconcile", "method": method,
                              "route": reconcile.route, "verdict": verdict,
                              **({"site": site} if journal is not None else {})}), flush=True)
            return verdict, result

        verdict, result = observe()
        if verdict == "applied" and result is not None:
            if journal is not None:
                last_retry_after = journal.retry_after
                if response_metadata is not None:
                    response_metadata["retryAfter"] = last_retry_after
                try:
                    return admitted(result)
                except DevProxyTransportLost:
                    raise StockMutationOutcomeUnknown(method, site, "second_transport_loss") from None
            return result
        if verdict == "not_applied":
            if journal is not None:
                journal.request_id = str(uuid.uuid4())
                request.add_header("X-Stock-Mutation-Id", journal.request_id)
            # No recursive recovery: a second loss is surfaced immediately.
            try:
                replayed = admitted()
            except DevProxyTransportLost:
                if journal is None:
                    raise
                raise StockMutationOutcomeUnknown(method, site, "second_transport_loss") from None
            if journal is None and method == "DELETE" and replayed == (404, {"error": "not_found"}):
                # The original may commit after our first presence read. Its
                # replay is idempotent, but 404 can also hide denied access.
                # Reconcile once more within the ORIGINAL request deadline.
                verdict, result = observe()
                if verdict == "applied" and result is not None:
                    return result
                raise lost from None
            return replayed
        if journal is not None:
            raise StockMutationOutcomeUnknown(method, site, "receipt_unavailable_or_incomplete") from None
        raise lost from None


def stock_app_action(base_url: str, action_path: str,
                     payload: dict[str, Any]) -> RelayResult:
    gateway_id = urllib.parse.urlsplit(action_path).path.split("/")[4]
    id_key = {"send_text": "clientMessageId", "answer_prompt": "answerId",
              "stop_run": "clientActionId"}.get(payload.get("type"))
    strategy = None
    if id_key is not None:
        # This owned fixture has one action writer and does not recycle IDs.
        # Read the complete receipt, not absence in one paginated event page.
        expected = json.loads(json.dumps(payload))
        query = urllib.parse.urlencode({"gatewayId": gateway_id,
            "channelId": expected["channelId"], "type": expected["type"], "id": expected[id_key]})

        def check(read: ReconcileRead) -> tuple[str, RelayResult | None]:
            status, proof = read("/__stock/action-receipt?" + query)
            if status != 200 or set(proof) != {"action", "result"}:
                return "unknown", None
            if proof == {"action": None, "result": None}:
                return "not_applied", None
            saved = proof["result"]
            code = 201 if expected["type"] == "send_text" else 202
            if (proof["action"] != expected or not isinstance(saved, list) or len(saved) != 2
                    or type(saved[0]) is not int or saved[0] != code or not isinstance(saved[1], dict)):
                return "unknown", None
            result = saved[1]
            identity = {"protocolVersion": 2, "gatewayId": gateway_id, "channelId": expected["channelId"]}
            if expected["type"] == "send_text":
                identity.update(type="message_accepted", messageId=expected[id_key])
            else:
                identity.update({key: value for key, value in expected.items() if key != "type"})
                identity.update(type="prompt_answer_accepted" if code == 202 and id_key == "answerId"
                                else "stop_requested", state="submitted" if id_key == "answerId" else "requested")
            if any(result.get(key) != value for key, value in identity.items()):
                return "unknown", None
            if expected["type"] != "stop_run" and (
                    any(not isinstance(result.get(key), str) or not result[key] for key in ("bufferId", "eventId"))
                    or type(result.get("sequence")) is not int or result["sequence"] < 1):
                return "unknown", None
            return "applied", (code, result)

        strategy = StockReconcile("POST", "/v1/relay/gateways/{gateway}/actions", check)
    return request_json_result(base_url, action_path, method="POST",
                               payload=payload, bearer=STOCK_BEARER, reconcile=stock_mutation_receipt("POST", legacy=strategy))


def stock_retry_after_seconds(raw: str | None, remaining: float) -> int:
    # This endpoint returns whole seconds from its real fixed60s quota window.
    if (raw is None or not raw.isascii() or not raw.isdecimal()
            or len(raw) > 2 or not math.isfinite(remaining) or remaining <= 0):
        raise AssertionError("stock quota Retry-After missing or invalid")
    delay = int(raw)
    if not 1 <= delay <= 60:
        raise AssertionError("stock quota Retry-After outside server window")
    if delay > remaining:
        raise AssertionError("stock quota Retry-After exceeds remaining admission budget")
    return delay


def verify_stock_retry_after_refusals() -> None:
    # Malformed provider headers and a valid delay beyond our remaining budget
    # must refuse before a sleep/publication; these do not simulate a server.
    for raw, remaining in [(None, 65), ("invalid", 65), ("0", 65), ("61", 65), ("5", 4)]:
        try:
            stock_retry_after_seconds(raw, remaining)
        except AssertionError:
            pass
        else:
            raise AssertionError("unsafe stock quota wait admitted")


async def wait_stock_setup_admission(base_url: str, gateway_id: str) -> None:
    # One shared actual client/bucket throughout the admission wait.
    # Pace the independently enrolled default fixture before its positive setup.
    deadline = asyncio.get_running_loop().time() + 65
    waits = 0
    paced = False
    while True:
        remaining = deadline - asyncio.get_running_loop().time()
        if remaining <= 0:
            raise AssertionError("stock setup admission budget exhausted")
        metadata: dict[str, str | None] = {}
        status, current = await asyncio.to_thread(
            request_json_result, base_url,
            f"/v1/relay/gateways/{gateway_id}/channels", bearer=STOCK_BEARER,
            response_metadata=metadata, timeout_seconds=min(15, remaining),
        )
        remaining = deadline - asyncio.get_running_loop().time()
        if remaining <= 0:
            raise AssertionError("stock setup admission outcome outside budget")
        if status == 429:
            delay = stock_backoff_seconds(waits, metadata.get("retryAfter"))
            if delay >= remaining:
                raise AssertionError("stock setup Retry-After exceeds remaining admission budget")
            waits += 1
            print(json.dumps({"qualification": "default_setup_quota_wait",
                              "status": 429, "retryAfterSeconds": delay, "wait": waits}))
            await asyncio.sleep(delay)
            paced = True
        elif status == 200:
            if paced:
                return
            # One admitted read cannot reserve quota for the independent setup.
            # Conservative pacing covers a complete configured fixed60s window;
            # it is not observed server reset proof. Confirm the same read after.
            delay = 60
            if delay > remaining:
                raise AssertionError("conservative stock setup pause exceeds remaining budget")
            print(json.dumps({"qualification": "default_setup_conservative_pacing",
                              "pauseSeconds": delay, "observedServerReset": False}))
            await asyncio.sleep(delay)
            paced = True
        else:
            raise AssertionError(f"stock setup admission refused status {status}")


def rich_query(**values: str | int) -> str:
    return urllib.parse.urlencode(
        {
            "protocolVersion": 2,
            "accept": RICH_CAPABILITY_OFFER,
            **values,
        }
    )


def linked_query(**values: str | int) -> str:
    return urllib.parse.urlencode(
        {
            "protocolVersion": 3,
            "accept": LINKED_CAPABILITY_OFFER,
            **values,
        }
    )


async def wait_for(
    predicate: Callable[[], bool],
    *,
    message: str,
    timeout: float = 5,
) -> None:
    deadline = asyncio.get_running_loop().time() + timeout
    diagnostic = _stock_diagnostic.get()
    if diagnostic is not None:
        diagnostic.wait_clock = asyncio.get_running_loop().time
        diagnostic.wait_started = deadline - timeout
        diagnostic.deadline_seconds = timeout
    while not predicate():
        if asyncio.get_running_loop().time() >= deadline:
            raise AssertionError(message)
        await asyncio.sleep(0.01)


def safe_error_type(error: BaseException) -> str:
    if isinstance(error, StockRequestTimeout):
        error = error.original
    name = type(error).__name__
    return name if name.isascii() and name.isidentifier() and len(name) <= 80 else "OtherError"


def configure_stock_clarify_timeout(gateway: Any) -> None:
    """Record the release default, then configure the real waiter explicitly."""
    expectation = CLARIFY_TIMEOUT_DEFAULTS.get(EXPECTED_HERMES_COMMIT)
    contract = (
        "get_clarify_timeout()/resolve_clarify_timeout default: "
        "v0.22.5=3600 seconds; v0.23.2=90 seconds"
    )
    assert expectation is not None, (
        f"{contract}; unreviewed tag/commit {EXPECTED_HERMES_COMMIT}; "
        "review the new tag and add its exact commit/tag/default to CLARIFY_TIMEOUT_DEFAULTS"
    )
    tag, expected = expectation
    # isolated_stock_home starts with {}, so neither call has a user override.
    for function, actual in (
        ("resolve_clarify_timeout({})", gateway.resolve_clarify_timeout({})),
        ("get_clarify_timeout()", gateway.get_clarify_timeout()),
    ):
        assert actual == expected, (
            f"{contract}; {function} on tag {tag}: expected {expected}, got {actual}"
        )
    Path(os.environ["HERMES_HOME"], "config.yaml").write_text(
        f"agent:\n  clarify_timeout: {STOCK_CLARIFY_TIMEOUT}\n"
    )
    assert gateway.get_clarify_timeout() == STOCK_CLARIFY_TIMEOUT, (
        f"get_clarify_timeout() on {tag} did not honor agent.clarify_timeout=0"
    )
    print(json.dumps({"qualification": "stock_clarify_timeout", "tag": tag,
                      "defaultSeconds": expected, "agent.clarify_timeout": STOCK_CLARIFY_TIMEOUT}), flush=True)


def attempt_stock_clarify_text(gateway: Any, entry: Any, response: str) -> str:
    """Use the registered question's own ID on ID-bound upstream releases."""
    has_id_bound_text_attempt = hasattr(gateway, "attempt_text_response")
    if has_id_bound_text_attempt:
        return gateway.attempt_text_response(entry.clarify_id, response)
    return gateway.attempt_text_response_for_session(entry.session_key, response)


def start_owned_clarify_waiter(gateway: Any, clarify_id: str) -> asyncio.Task[Any]:
    """Hold a fixture prompt until its answer or the owning finally clears it.

    Stock's zero timeout disables prompt age expiry. These scenarios exercise
    explicit answers/clear, not user inactivity: several individually bounded
    relay operations can legitimately outlast a five-second prompt lease.
    The linked proof retains every session and original waiter, clears sessions
    in finally, then joins each waiter within the existing two-second bound.
    Projection and response deadlines, and the separate expiry control, stay
    unchanged.
    """
    return asyncio.create_task(
        asyncio.to_thread(gateway.wait_for_response, clarify_id, gateway.get_clarify_timeout())
    )


def safe_request_error(error: BaseException) -> dict[str, Any]:
    metadata: dict[str, Any] = {"errorType": safe_error_type(error)}
    if isinstance(error, (urllib.error.HTTPError, NonJsonRelayResponse)) and type(error.code) is int and 100 <= error.code <= 599:
        metadata["status"] = error.code
    return metadata


class StockTaskOwner:
    """Retain actual tasks from this fixture's private asyncio.run loop."""

    def __init__(self) -> None:
        self.tasks: dict[asyncio.Task[Any], dict[str, Any]] = {}
        self.unknown = False
        self.failures: dict[asyncio.Task[Any], BaseException] = {}

    def refresh(self, task: asyncio.Task[Any]) -> None:
        if not task.done():
            return
        outcome = self.tasks[task]
        if task.cancelled():
            outcome["outcome"] = "cancelled"
            return
        error = _stock_task_error(task)
        outcome["outcome"] = "failed" if error is not None else "returned"
        if error is not None:
            outcome["errorType"] = safe_error_type(error)
            self.failures[task] = error

    def retain(self, task: asyncio.Task[Any]) -> None:
        if task in self.tasks:
            return
        outcome: dict[str, Any] = {"ordinal": len(self.tasks) + 1, "outcome": "pending"}
        self.tasks[task] = outcome

        task.add_done_callback(self.refresh)

    async def run(self, selected: Callable[..., Any], *args: Any) -> None:
        loop = asyncio.get_running_loop()
        original_create = loop.create_task

        def create(*args: Any, **kwargs: Any) -> asyncio.Task[Any]:
            task = original_create(*args, **kwargs)
            self.retain(task)
            return task

        primary: BaseException | None = None
        cleanup: list[BaseException] = []
        loop.create_task = create
        try:
            await selected(*args)
        except BaseException as error:
            primary = error
        finally:
            # A distinct finite 5s runner drain after unchanged SDK/transport cleanup.
            # Capture remains active for tasks created by these original cancellations.
            deadline = loop.time() + 5
            try:
                for _ in range(5):
                    pending = [task for task in self.tasks if not task.done()]
                    if not pending:
                        break
                    for task in pending:
                        task.cancel()
                    _, remaining = await asyncio.wait(pending, timeout=max(0, deadline - loop.time()))
                    if remaining:
                        break
                if any(not task.done() for task in self.tasks):
                    self.unknown = True
                    raise RuntimeError("stock_original_task_join_unknown")
            except BaseException as error:
                self.unknown = True
                cleanup.append(error)
            finally:
                loop.create_task = original_create
        for task in self.tasks:
            self.refresh(task)
        # Original task failures remain failures even after immediate observation.
        cleanup.extend(error for error in self.failures.values() if error is not primary)
        if primary is not None or cleanup:
            print(json.dumps({"qualification": "stock_original_task_settlement", "count": len(self.tasks),
                              "pending": sum(not task.done() for task in self.tasks), "unknown": self.unknown,
                              "outcomes": {name: sum(value["outcome"] == name for value in self.tasks.values())
                                           for name in ("pending", "returned", "failed", "cancelled")},
                              "executorJoin": "asyncio_run_before_home_cleanup"}), flush=True)
        if cleanup:
            raise BaseExceptionGroup("stock original task cleanup failed", ([primary] if primary is not None else []) + cleanup)
        if primary is not None:
            raise primary.with_traceback(primary.__traceback__)


# A ContextVar follows asyncio.to_thread without retaining request bodies/paths.
_stock_diagnostic = contextvars.ContextVar("stock_diagnostic", default=None)


def stock_id_ref(value: Any) -> str | None:
    # Hash even IDs: a malformed page must not smuggle content into an ID field.
    return hashlib.sha256(value.encode()).hexdigest()[:20] if isinstance(value, str) else None


class StockProofDiagnostic:
    """One failure artifact per exception, with bounded allowlisted metadata."""

    def __init__(self, phase: str, *, cell: str = "none", expected_ids=None):
        self.started = time.monotonic()
        self.cpu_started = time.process_time()
        self.phase = phase
        self.cell = cell if cell in {"dm", "group", "child", "long_child"} else "none"
        self.deadline_seconds = None
        self.wait_started = self.started
        self.wait_clock = time.monotonic
        self.checkpoint = phase
        self.expected = {"matched": True, **{key: stock_id_ref(value) for key, value in
            (expected_ids or {}).items() if key in {"messageId", "conversationId", "triggerId"}}}
        self.observed = {"matched": False}
        self.polls = []
        self.requests = []
        self.dropped = {"polls": 0, "requests": 0, "ids": 0}
        self.final_trace = None
        self.lock = threading.Lock()

    def request_start(self):
        row = {"startSeconds": round(time.monotonic() - self.started, 6),
               "endSeconds": None, "latencySeconds": None, "status": None,
               "outcome": "pending"}
        with self.lock:
            if len(self.requests) < 128:
                self.requests.append(row)
            else:
                self.dropped["requests"] += 1
        return row

    def request_end(self, row, *, status=None, error=None):
        with self.lock:
            row.update(endSeconds=round(time.monotonic() - self.started, 6),
                       status=status, outcome="returned" if error is None else "error")
            row["latencySeconds"] = round(row["endSeconds"] - row["startSeconds"], 6)
            if error is not None:
                row.update(safe_request_error(error))

    def poll_start(self, cursor):
        row = {"startSeconds": round(time.monotonic() - self.started, 6),
               "endSeconds": None, "latencySeconds": None, "outcome": "pending",
               "afterCursor": cursor if type(cursor) is int else None}
        if len(self.polls) < 16:
            self.polls.append(row)
        else:
            self.dropped["polls"] += 1
        return row

    def poll_end(self, row, page=None, error=None):
        row.update(endSeconds=round(time.monotonic() - self.started, 6),
                   outcome="returned" if error is None else "error")
        row["latencySeconds"] = round(row["endSeconds"] - row["startSeconds"], 6)
        if error is not None:
            row.update(safe_request_error(error))
        if isinstance(page, dict):
            events = page.get("events")
            events = events if isinstance(events, list) else []
            row.update(nextCursor=page.get("nextCursor") if type(page.get("nextCursor")) is int else None,
                       eventCount=len(events), kind=page.get("kind") if page.get("kind") in ("events", "gap", "empty") else "other",
                       ids=[{key: stock_id_ref(event[key]) for key in
                             ("eventId", "messageId", "bufferId", "conversationId") if key in event}
                            for event in events[:8] if isinstance(event, dict)],
                       sequences=[event["sequence"] for event in events[:8]
                                  if isinstance(event, dict) and type(event.get("sequence")) is int])
            self.dropped["ids"] += max(0, len(events) - 8)
            self.observed.update(eventCount=len(events), nextCursor=row["nextCursor"])

    def failure(self, error):
        if getattr(error, "stock_diagnostic_path", None) is not None:
            return
        # Use the existing private retention policy, outside the disposable home.
        try:
            helper = runpy.run_path(str(Path(__file__).resolve().parents[2] / "tool/ci/failure_artifacts.py"))
            parent = Path(os.environ.get("TMPDIR", tempfile.gettempdir())).resolve()
            if parent.name.startswith("unboundchat-hermes-stock."):
                parent = parent.parent
            artifact = helper["private_failure_directory"](parent, Path(os.environ.get("HERMES_HOME", __file__)).resolve(), "unboundchat-hermes-stock-diagnostic.")
            relay_pid = os.environ.get("HERMES_STOCK_RELAY_PID", "")
            relay = {"pid": int(relay_pid) if relay_pid.isdecimal() else None, "alive": None}
            if relay["pid"] is not None:
                try:
                    os.kill(relay["pid"], 0)
                    relay["alive"] = True
                except ProcessLookupError:
                    relay["alive"] = False
                except PermissionError:
                    relay["alive"] = None  # Liveness cannot be certified.
            try:
                load = list(os.getloadavg())
            except OSError:
                load = None  # Optional host hint; not a proof outcome.
            with self.lock:
                value = {"qualification": "stock_proof_failure", "phase": self.phase, "cell": self.cell,
                         "errorType": safe_error_type(error), "deadlineSeconds": self.deadline_seconds,
                         "elapsedSeconds": round(self.wait_clock() - self.wait_started, 6),
                         "checkpoint": self.checkpoint,
                         "totalElapsedSeconds": round(time.monotonic() - self.started, 6),
                         "cpuSeconds": round(time.process_time() - self.cpu_started, 6),
                         "cpuCount": os.cpu_count(), "loadAverage": load,
                         "processes": {"hermes": {"pid": os.getpid(), "alive": True, "inProcess": True}, "relay": relay},
                         "expected": self.expected, "observed": self.observed,
                         "polls": self.polls, "requests": self.requests, "dropped": self.dropped,
                         "finalTrace": self.final_trace}
                raw = json.dumps(value, separators=(",", ":")).encode()
                # Defensive byte cap even for malformed integer/ID-heavy pages.
                if len(raw) >= 65536:
                    value.update(polls=[], requests=[], finalTrace=None, truncated=True)
                    raw = json.dumps(value, separators=(",", ":")).encode()
            path = artifact / "diagnostics.json"
            descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            with os.fdopen(descriptor, "wb") as stream:
                stream.write(raw + b"\n")
            pointer = f"stock proof diagnostics: {path}"
            error.stock_diagnostic_path = str(path)
            error.add_note(pointer)
            print(pointer, file=sys.stderr, flush=True)
        except (OSError, ValueError) as diagnostic_error:
            # Preserve the original failure, and make retention failure visible.
            pointer = f"stock proof diagnostics unavailable: {safe_error_type(diagnostic_error)}"
            error.add_note(pointer)
            print(pointer, file=sys.stderr, flush=True)


@contextlib.contextmanager
def stock_diagnostic_scope(phase, *, cell="none", expected_ids=None):
    diagnostic = StockProofDiagnostic(phase, cell=cell, expected_ids=expected_ids)
    token = _stock_diagnostic.set(diagnostic)
    try:
        yield diagnostic
    except BaseException as error:
        diagnostic.failure(error)
        raise
    finally:
        _stock_diagnostic.reset(token)


class StockFinalTrace:
    """Failure-only bounded metadata; never record fixture payloads or arguments."""

    def __init__(self) -> None:
        self.started = 0.0
        self.trigger: str | None = None
        self.reply: str | None = None
        self.cell = "none"
        self.events: list[dict[str, Any]] = []
        self.dropped = 0
        self.admitted_task: int | None = None

    def begin(self, cell: str, trigger: str, reply: str) -> None:
        self.started = asyncio.get_running_loop().time()
        self.trigger, self.reply, self.cell = trigger, reply, cell
        self.events.clear()
        self.dropped = 0
        self.admitted_task = None

    def record(self, stage: str, **metadata: Any) -> None:
        if self.trigger is None:
            return
        if len(self.events) == 128:
            self.dropped += 1
            return
        self.events.append({"stage": stage, "elapsedMs": round((asyncio.get_running_loop().time() - self.started) * 1000, 3), **metadata})

    def failure(self, reason: str) -> None:
        if self.trigger is None:
            return
        # Capture before the caller's transport/SDK cleanup changes the stack.
        owner = current_stock_owner
        tasks: list[dict[str, Any]] = []
        if owner is not None:
            for task, outcome in owner.tasks.items():
                owner.refresh(task)
                frames: list[dict[str, Any]] = []
                cursor: Any = task.get_coro()
                for _ in range(32):
                    frame = getattr(cursor, "cr_frame", None) or getattr(cursor, "gi_frame", None)
                    if frame is not None and Path(frame.f_code.co_filename).name in {"base.py", "adapter.py", "ws_transport.py", "delivery_ledger.py"}:
                        entry = {"sourceBasename": Path(frame.f_code.co_filename).name, "line": frame.f_lineno}
                        if entry not in frames and len(frames) < 12:
                            frames.append(entry)
                    cursor = getattr(cursor, "cr_await", None) or getattr(cursor, "gi_yieldfrom", None)
                    if cursor is None:
                        break
                if frames or outcome["ordinal"] == self.admitted_task or outcome["outcome"] == "failed":
                    tasks.append({**outcome, "stack": frames})
                if len(tasks) == 16:
                    break
        value = {"qualification": "stock_final_failure_diagnostic", "cell": self.cell,
                          "reason": reason, "events": self.events, "dropped": self.dropped,
                          "originalTasks": tasks, "executorJoin": "asyncio_run_before_home_cleanup"}
        diagnostic = _stock_diagnostic.get()
        if diagnostic is not None:
            diagnostic.final_trace = value
        print(json.dumps(value), flush=True)


current_stock_owner: StockTaskOwner | None = None


async def stock_cursor_before_action(read_page, *, after_cursor):
    # Drain setup history BEFORE the action can produce the event under test.
    # The existing 15s request bound also bounds the entire setup drain; it
    # grants no extra time to the subsequent five-second projection oracle.
    with stock_diagnostic_scope("projection_cursor"):
        _, page = await _wait_stock_projected(
            read_page, lambda _event: False, "stock pre-action cursor missing",
            after_cursor=after_cursor, timeout_seconds=15, until_empty=True,
        )
        return page["nextCursor"]


async def wait_stock_projected(read_page, predicate, message, trace=None, *,
                               after_cursor=None, timeout_seconds=5, expected_ids=None,
                               pass_transport_deadline=False):
    diagnostic = _stock_diagnostic.get()
    if diagnostic is None:
        with stock_diagnostic_scope("projection", expected_ids=expected_ids) as diagnostic:
            if trace is not None:
                trace.diagnostic = diagnostic
            return await _wait_stock_projected(read_page, predicate, message, trace,
                after_cursor=after_cursor, timeout_seconds=timeout_seconds,
                pass_transport_deadline=pass_transport_deadline)
    if expected_ids:
        diagnostic.expected.update({key: stock_id_ref(value) for key, value in expected_ids.items()
            if key in {"messageId", "conversationId", "triggerId"}})
    if trace is not None:
        trace.diagnostic = diagnostic
    return await _wait_stock_projected(read_page, predicate, message, trace,
        after_cursor=after_cursor, timeout_seconds=timeout_seconds,
        pass_transport_deadline=pass_transport_deadline)


async def _wait_stock_projected(
    read_page: Callable[..., Any],
    predicate: Callable[[dict[str, Any]], bool],
    message: str,
    trace: StockFinalTrace | None = None,
    *, after_cursor: int | None = None, timeout_seconds: float = 5,
    until_empty: bool = False,
    pass_transport_deadline: bool = False,
) -> tuple[dict[str, Any], dict[str, Any]]:
    loop = asyncio.get_running_loop()
    # The loop clock can have a different epoch. Anchor the same budget in
    # the worker's clock before sampling the loop clock, so it cannot gain time.
    read_kwargs = ({"monotonic_deadline": time.monotonic() + timeout_seconds}
                   if pass_transport_deadline else {})
    deadline = loop.time() + timeout_seconds
    diagnostic = _stock_diagnostic.get()
    diagnostic.wait_clock = loop.time
    diagnostic.wait_started = loop.time()
    diagnostic.deadline_seconds = timeout_seconds
    polls = 0
    final_poll = False
    assert after_cursor is None or (type(after_cursor) is int and 0 <= after_cursor <= 2**53 - 1), "stock initial cursor invalid"
    while True:
        diagnostic.checkpoint = "before_read"
        remaining = deadline - loop.time()
        if remaining <= 0:
            break
        # Shield retains the genuine executor request. Timing out this await
        # does not certify its thread joined; asyncio.run joins it before home cleanup.
        diagnostic.checkpoint = "read"
        poll = diagnostic.poll_start(after_cursor)
        args = (remaining,) if after_cursor is None else (remaining, after_cursor)
        reading = asyncio.create_task(_stock_read_outcome(read_page, *args, **read_kwargs))
        def read_settled(original: asyncio.Task[Any]) -> None:
            if original.cancelled():
                return
            error = _stock_task_error(original)
            if error is not None and trace is not None:
                trace.record("request_outcome", **safe_request_error(error))
        reading.add_done_callback(read_settled)
        try:
            page = await asyncio.wait_for(asyncio.shield(reading), timeout=remaining)
            if isinstance(page, _StockReadTimeout):
                raise page.error
        except TimeoutError as error:
            if isinstance(error, StockRequestTimeout):
                error = error.original
            diagnostic.poll_end(poll, error=error)
            if trace is not None:
                trace.failure("deadline_during_read")
            raise AssertionError(message) from error
        except BaseException as error:
            diagnostic.poll_end(poll, error=error)
            if trace is not None:
                trace.record("page_error", **safe_request_error(error))
                trace.failure("unexpected_page_error")
            raise
        diagnostic.poll_end(poll, page=page)
        if trace is not None and trace.trigger is not None:
            trace.record("page", count=len(page.get("events")) if isinstance(page.get("events"), list) else -1, responseBytes=len(json.dumps(page).encode("utf-8")),
                         kind=page.get("kind") if page.get("kind") in {"events", "empty", "gap"} else "other",
                         nextCursor=page.get("nextCursor") if type(page.get("nextCursor")) is int else None)
        # Reject even a matching response that arrives after the absolute deadline.
        if loop.time() >= deadline:
            if trace is not None:
                trace.failure("late_page")
            raise AssertionError(message)
        diagnostic.checkpoint = "page_validation"
        events = page.get("events")
        next_cursor = page.get("nextCursor")
        if after_cursor is not None:
            assert type(next_cursor) is int and after_cursor <= next_cursor <= 2**53 - 1, "stock page cursor invalid"
            assert isinstance(events, list), "stock page events invalid"
            kind = page.get("kind")
            if kind == "events":
                assert events, "stock event page empty"
                previous = after_cursor
                for event in events:
                    assert isinstance(event, dict) and type(event.get("sequence")) is int and previous < event["sequence"] <= next_cursor, "stock event sequence invalid"
                    previous = event["sequence"]
                assert previous == next_cursor, "stock page cursor skips events"
            elif kind == "empty":
                assert events == [] and next_cursor == after_cursor, "stock empty cursor invalid"
            elif kind == "gap":
                gap = page.get("gap")
                assert events == [] and next_cursor > after_cursor and isinstance(gap, dict) and type(gap.get("fromExclusive")) is int and type(gap.get("throughCursor")) is int and gap.get("fromExclusive") == after_cursor and gap.get("throughCursor") == next_cursor and gap.get("reason") == "history_unavailable", "stock gap cursor invalid"
            else:
                raise AssertionError("stock page kind invalid")
        if loop.time() >= deadline:
            if trace is not None:
                trace.failure("deadline_after_validation")
            raise AssertionError(message)
        if until_empty and page.get("kind") == "empty":
            diagnostic.observed["matched"] = True
            return {}, page
        if isinstance(events, list):
            for event in events:
                if not isinstance(event, dict):
                    continue
                if loop.time() >= deadline:
                    if trace is not None:
                        trace.failure("deadline_before_predicate")
                    raise AssertionError(message)
                diagnostic.checkpoint = "predicate"
                matched = predicate(event)
                if loop.time() >= deadline:
                    if trace is not None:
                        trace.failure("deadline_during_predicate")
                    raise AssertionError(message)
                if matched:
                    diagnostic.observed.update(matched=True, **{key: stock_id_ref(event[key])
                        for key in ("messageId", "conversationId") if key in event})
                    return event, page
        # Only a completely examined nonmatching page advances this wait.
        # Each independent caller retains its own pre-action lookback floor.
        if after_cursor is not None:
            after_cursor = next_cursor
        diagnostic.checkpoint = "poll_backoff"
        if not until_empty and pass_transport_deadline:
            remaining = max(0, deadline - loop.time())
            if final_poll:
                # Timer wakes may be early. Wait out the budget without
                # re-entering the read loop after the final logical poll.
                while remaining > 0:
                    await asyncio.sleep(remaining)
                    remaining = deadline - loop.time()
                break
            delay = stock_backoff_seconds(polls)
            if delay >= remaining:
                # Reserve time for one more observation when the normal delay
                # would use the entire window. The request still uses its
                # shared pace and the time left on the original deadline.
                delay = remaining / 2
                final_poll = True
            await asyncio.sleep(delay)
        elif not until_empty:
            await asyncio.sleep(min(stock_backoff_seconds(polls), max(0, deadline - loop.time())))
        polls += 1
    diagnostic.checkpoint = "before_read"
    if trace is not None:
        trace.failure("deadline_before_read")
    raise AssertionError(message)


# The ACK step is bounded on its own. Stock's send tasks and the last read share
# one wider bound: the 15 s per-request limit used by stock_cursor_before_action.
STOCK_STOP_ACK_SECONDS = 4
STOCK_STOP_TAIL_SECONDS = 15
# A real stock projection waits for a whole round trip through stock Hermes
# (inbound, agent turn, outbound send). On a shared gate runner the send alone
# took 1.8 s and the reply missed a 5 s bound (seen in two
# runs); it gets the same 15 s request limit.
STOCK_PROJECTION_SECONDS = 15


async def wait_stock_prompt_ack(read_page, message_id, *, after_cursor,
                                lifecycle_tasks=tuple):
    with stock_diagnostic_scope("prompt_ack", expected_ids={"messageId": message_id}):
        return await _wait_stock_prompt_ack(read_page, message_id,
            after_cursor=after_cursor, lifecycle_tasks=lifecycle_tasks)


async def _wait_stock_prompt_ack(
    read_page: Callable[..., Any], message_id: str, *, after_cursor: int,
    lifecycle_tasks: Callable[[], Any] = tuple,
) -> tuple[dict[str, Any], dict[str, Any]]:
    """Drain the final control and its original sends, then snapshot the tail.

    Strict order: this prompt's ACK, then every original send task, then the
    last read from the ACK's position. The ACK keeps its own bound; the tasks
    and the last read share one wider bound (the 15 s request limit). No retry.
    """
    loop = asyncio.get_running_loop()
    started = loop.time()
    diagnostic = {"qualification": "stock_stop_ack_fence"}
    print(json.dumps({**diagnostic, "outcome": "started"}), flush=True)
    error_code = "stock_stop_prompt_ack_missing"
    deadline = started + STOCK_STOP_ACK_SECONDS
    steps: dict[str, int] = {}
    originals: tuple[Any, ...] = ()

    def elapsed_ms(since: float) -> int:
        return round((loop.time() - since) * 1000)

    try:
        result = await wait_stock_projected(
            read_page,
            lambda event: event.get("messageId") == message_id
            and event.get("metadata", {}).get("prompt", {}).get("state") == "acknowledged",
            "stock_stop_prompt_ack_missing", after_cursor=after_cursor,
            timeout_seconds=STOCK_STOP_ACK_SECONDS,
        )
        steps["ackMs"] = elapsed_ms(started)
        # Stock schedules the visible reply off its socket read loop. The relay
        # ACK proves every earlier child handler ran; join their original sends
        # too, before comparing Stop's before/after pages.
        error_code = "stock_stop_lifecycle_ack_unknown"
        tail_started = loop.time()
        deadline = tail_started + STOCK_STOP_TAIL_SECONDS
        originals = tuple(lifecycle_tasks())
        if originals:
            done, pending = await asyncio.wait(originals, timeout=deadline - loop.time())
            if pending:
                raise TimeoutError(error_code)
            for task in done:
                task.result()
        steps["tasksMs"] = elapsed_ms(tail_started)
        if loop.time() >= deadline:
            raise TimeoutError(error_code)
        error_code = "stock_stop_snapshot_unknown"
        cursor = result[0]["sequence"]
        read_started = loop.time()
        remaining = deadline - read_started
        reading = asyncio.create_task(_stock_read_outcome(read_page, remaining, cursor))
        # The task owner retains this real read if the shared bound expires;
        # asyncio.run joins its executor before the stock home can be removed.
        snapshot = await asyncio.wait_for(asyncio.shield(reading), timeout=remaining)
        if isinstance(snapshot, _StockReadTimeout):
            raise snapshot.error
        steps["lastReadMs"] = elapsed_ms(read_started)
        if loop.time() >= deadline:
            raise TimeoutError(error_code)
        assert snapshot.get("kind") in {"events", "empty"}, "stock_stop_snapshot_gap"
    except BaseException as error:
        timed_out = (isinstance(error, TimeoutError) or isinstance(error.__cause__, TimeoutError)
                     or loop.time() >= deadline)
        outcome = "cancelled" if isinstance(error, asyncio.CancelledError) else "timed_out" if timed_out else "failed"
        print(json.dumps({**diagnostic, "outcome": outcome,
                          "errorCode": error_code, "errorType": safe_error_type(error),
                          **steps, "elapsedMs": elapsed_ms(started)}), flush=True)
        raise
    print(json.dumps({**diagnostic, "outcome": "ok", "count": len(originals),
                      **steps, "elapsedMs": elapsed_ms(started)}), flush=True)
    return result[0], snapshot


CleanupAction = tuple[str, Callable[[], Any]]


async def finish_owned_cleanup(
    primary_error: BaseException | None,
    actions: list[CleanupAction],
) -> None:
    cleanup_failures: list[BaseException] = []
    for name, action in actions:
        try:
            result = action()
            if inspect.isawaitable(result):
                await result
        except BaseException as error:
            cleanup_failures.append(
                BaseExceptionGroup(f"cleanup {name} failed", [error])
            )

    if primary_error is not None:
        if cleanup_failures:
            raise BaseExceptionGroup(
                "stock proof failed; cleanup also failed",
                [primary_error, *cleanup_failures],
            )
        raise primary_error.with_traceback(primary_error.__traceback__)
    if cleanup_failures:
        raise BaseExceptionGroup("stock cleanup failed", cleanup_failures)


async def verify_owned_cleanup_contract() -> None:
    primary_error = ValueError("cleanup-self-check-primary")
    early_error = RuntimeError("cleanup-self-check-early")
    primary_calls: list[str] = []

    def fail_early() -> None:
        primary_calls.append("early")
        raise early_error

    def run_later() -> None:
        primary_calls.append("later")

    try:
        await finish_owned_cleanup(
            primary_error,
            [("early", fail_early), ("later", run_later)],
        )
    except BaseExceptionGroup as error:
        assert error.message == "stock proof failed; cleanup also failed"
        assert error.exceptions[0] is primary_error
        early_group = error.exceptions[1]
        assert isinstance(early_group, BaseExceptionGroup)
        assert early_group.message == "cleanup early failed"
        assert early_group.exceptions == (early_error,)
    else:
        raise AssertionError("primary and cleanup failure reported success")
    assert primary_calls == ["early", "later"]

    cleanup_only_error = OSError("cleanup-self-check-only")

    def fail_cleanup_only() -> None:
        raise cleanup_only_error

    try:
        await finish_owned_cleanup(
            None,
            [("only", fail_cleanup_only)],
        )
    except BaseExceptionGroup as error:
        assert error.message == "stock cleanup failed"
        only_group = error.exceptions[0]
        assert isinstance(only_group, BaseExceptionGroup)
        assert only_group.message == "cleanup only failed"
        assert only_group.exceptions == (cleanup_only_error,)
    else:
        raise AssertionError("cleanup-only failure reported success")

    successful_calls: list[str] = []
    await finish_owned_cleanup(
        None,
        [
            ("first", lambda: successful_calls.append("first")),
            ("second", lambda: successful_calls.append("second")),
        ],
    )
    assert successful_calls == ["first", "second"]


async def await_cancelled_task(task: asyncio.Task[Any]) -> None:
    with contextlib.suppress(asyncio.CancelledError):
        await asyncio.wait_for(task, timeout=2)


def verify_stock_checkout(source: Path) -> None:
    result = subprocess.run(
        ["git", "-C", str(source), "rev-parse", "HEAD"],
        check=True,
        capture_output=True,
        text=True,
        env={**os.environ, "GIT_OPTIONAL_LOCKS": "0"},
    )
    actual = result.stdout.strip()
    if actual != EXPECTED_HERMES_COMMIT:
        raise AssertionError(
            "Hermes checkout is not the pinned stock release: "
            f"expected {EXPECTED_HERMES_COMMIT}, got {actual}"
        )
    status = subprocess.run(
        [
            "git",
            "-C",
            str(source),
            "status",
            "--porcelain=v1",
            "--untracked-files=all",
        ],
        check=True,
        capture_output=True,
        text=True,
        env={**os.environ, "GIT_OPTIONAL_LOCKS": "0"},
    ).stdout
    if status:
        raise AssertionError("Hermes checkout has local changes; stock proof refused")


async def run(base_url: str, source: Path, cohort: str = "all") -> None:
    global _stock_fault_enabled
    _stock_fault_enabled = True
    print(json.dumps({"qualification": "stock_transport_mode", "durableWitness": True,
                      "faultInjection": bool(os.environ.get("UNBOUND_STOCK_LOSS"))}), flush=True)
    verify_stock_retry_after_refusals()
    await verify_owned_cleanup_contract()
    verify_stock_checkout(source)
    sys.path.insert(0, str(source))

    from tools import clarify_gateway
    configure_stock_clarify_timeout(clarify_gateway)

    from gateway.relay.ws_transport import WebSocketRelayTransport
    from gateway.config import GatewayConfig, Platform, PlatformConfig
    from gateway.delivery import DeliveryRouter, DeliveryTarget
    from gateway.platforms.base import BasePlatformAdapter, _mark_notify_metadata
    from gateway.relay.adapter import RelayAdapter
    from gateway.relay.media import RelayMediaClient
    from tools import slash_confirm as slash_confirm_gateway
    from gateway.stream_consumer import (
        GatewayStreamConsumer,
        StreamConsumerConfig,
    )
    from hermes_cli.gateway_enroll import _post_enroll
    from websockets.asyncio.client import connect as connect_websocket

    class ForwardingResultRecorder(WebSocketRelayTransport):
        """Record real stock frames without changing the wire data."""

        def __init__(self, *args: Any, **kwargs: Any) -> None:
            super().__init__(*args, **kwargs)
            self.results: list[tuple[dict[str, Any], dict[str, Any]]] = []
            self.final_trace: StockFinalTrace | None = None
            self.capacity_retry_release: asyncio.Event | None = None
            self.outbound_frames: list[dict[str, Any]] = []
            self._trace_requests: dict[str, tuple[int, str, int]] = {}
            self._trace_request_count = 0
            self._trace_socket_generation = 0
            self._trace_original_socket: Any | None = None
            self.forwarded_hellos: list[dict[str, Any]] = []
            self.forwarded_acks: list[str] = []

        async def _send(self, frame: dict[str, Any]) -> None:
            if frame.get("type") == "hello":
                assert "transferPolicy" not in frame
                self.forwarded_hellos.append(json.loads(json.dumps(frame)))
            if frame.get("type") == "outbound":
                self.outbound_frames.append(json.loads(json.dumps(frame)))
            trace = self.final_trace
            if self._ws is not None and self._ws is not self._trace_original_socket:
                self._trace_original_socket = self._ws
                self._trace_socket_generation += 1
            identity = None
            if trace is not None and trace.trigger is not None and frame.get("type") == "outbound":
                request_id = frame.get("requestId")
                action = frame.get("action")
                operation = action.get("op") if isinstance(action, dict) else None
                if isinstance(request_id, str) and operation in {"react", "typing", "send", "edit", "prompt", "thread_create", "thread_rename"}:
                    self._trace_request_count += 1
                    identity = (self._trace_request_count, operation, self._trace_socket_generation)
                    if len(self._trace_requests) < 128:
                        self._trace_requests[request_id] = identity
                    trace.record("request_begin", requestOrdinal=identity[0], operation=identity[1], socketGeneration=identity[2])
            try:
                await super()._send(frame)
                if frame.get("type") == "inbound_ack":
                    self.forwarded_acks.append(str(frame["bufferId"]))
            except BaseException as error:
                if identity is not None:
                    trace.record("request_send_error", requestOrdinal=identity[0], errorType=safe_error_type(error))
                raise
            if identity is not None:
                trace.record("request_sent", requestOrdinal=identity[0], operation=identity[1], socketGeneration=identity[2])

        async def _handle_frame(self, line: str) -> None:
            identity = None
            matched = False
            result_category = "other"
            try:
                observed = json.loads(line)
            except json.JSONDecodeError:
                observed = None  # Original SDK parser still owns malformed input.
            if isinstance(observed, dict) and observed.get("type") == "outbound_result":
                request_id = observed.get("requestId")
                if isinstance(request_id, str):
                    identity = self._trace_requests.pop(request_id, None)
                    original = self._pending.get(request_id)
                    matched = original is not None and not original.done()
                    result = observed.get("result")
                    if isinstance(result, dict):
                        result_category = "success" if result.get("success") is True else "refused"
            if isinstance(observed, dict) and observed.get("type") == "inbound":
                event = observed.get("event", {})
                urls = event.get("media_urls", [])
                if urls:
                    assert "transferAuthority" not in observed
                    # The production HTTPS origin is a fixture name. Map only
                    # that host to this run's loopback listener for real SDK I/O.
                    assert all(url.startswith("https://relay.test/relay/media/") for url in urls)
                    local_urls = {url: base_url + urllib.parse.urlsplit(url).path for url in urls}
                    event["media_urls"] = [local_urls[url] for url in urls]
                    # Stock joins MIME by URL, so both wire fields must use
                    # the same local address; keep the real MIME untouched.
                    for media in event.get("media", []):
                        media["url"] = local_urls.get(media["url"], media["url"])
                    line = json.dumps(observed)
            await super()._handle_frame(line)
            trace = self.final_trace
            if identity is not None and trace is not None:
                trace.record("request_result", requestOrdinal=identity[0], operation=identity[1], socketGeneration=identity[2], matchedOriginal=matched, resultCategory=result_category)

        async def send_outbound(
            self,
            action: dict[str, Any],
            *,
            platform: str | None = None,
        ) -> dict[str, Any]:
            trace = self.final_trace
            watching = trace is not None and trace.reply == action.get("content")
            if watching:
                trace.record("outbound_begin")
            try:
                result = await super().send_outbound(action, platform=platform)
            except BaseException as error:
                if watching:
                    trace.record("outbound_error", errorType=safe_error_type(error))
                raise
            if watching:
                code = result.get("code")
                trace.record("outbound_end", success=result.get("success") is True,
                             resultCategory=code if code in {"capacity_unavailable", "rate_limited", "send_path_degraded", "channel_archived", "channel_not_found"} else "other")
            self.results.append((dict(action), dict(result)))
            # Record the real refusal, then hold its delivery while the capacity
            # scenario restores the server. The stock retry loop stays unmodified.
            release = self.capacity_retry_release
            if release is not None and result.get("code") == "capacity_unavailable":
                await asyncio.wait_for(release.wait(), timeout=10)
            return result

        async def replay_outbound_frame(
            self,
            frame: dict[str, Any],
        ) -> dict[str, Any]:
            request_id = str(frame["requestId"])
            loop = asyncio.get_running_loop()
            future: asyncio.Future[dict[str, Any]] = loop.create_future()
            self._pending[request_id] = future
            try:
                await super()._send(frame)
                return await asyncio.wait_for(future, timeout=5)
            finally:
                self._pending.pop(request_id, None)

    async def prove_linked_controls(
        enrolled_gateway: dict[str, Any],
        legacy_channel_ids: list[str],
        rich_transport: ForwardingResultRecorder,
        rich_descriptor: Any,
    ) -> dict[str, int]:
        from tools import clarify_gateway

        gateway_id = str(enrolled_gateway["gatewayId"])
        secret = str(enrolled_gateway["secret"])
        device_root = f"/v1/relay/gateways/{gateway_id}/devices"
        linked_device_id = str(uuid.uuid4())
        registration_status, registration = await asyncio.to_thread(
            request_json_result,
            base_url,
            f"{device_root}?{linked_query()}",
            method="POST",
            payload={"deviceId": linked_device_id},
            reconcile=stock_mutation_receipt("POST", legacy=reconcile_device_registration(f"/v1/relay/gateways/{gateway_id}", linked_device_id)),
            bearer=STOCK_BEARER,
        )
        assert registration_status == 201
        device_generation = str(registration["deviceGeneration"])
        profile_root = f"{device_root}/{linked_device_id}/capability-profile"
        profile_status, profile = await asyncio.to_thread(
            request_json_result,
            base_url,
            f"{profile_root}?{linked_query()}",
            method="PUT",
            payload={
                "deviceGeneration": device_generation,
                "expectedRevision": 0,
                "capabilities": LINKED_OPTIONAL_CAPABILITIES,
            },
            bearer=STOCK_BEARER,
            reconcile=stock_mutation_receipt("PUT", legacy=reconcile_capability_profile(f"{profile_root}?{linked_query()}",
                linked_device_id, device_generation, 0, LINKED_OPTIONAL_CAPABILITIES)),
        )
        assert profile_status == 200
        assert profile["deviceGeneration"] == device_generation
        assert profile["capabilityRevision"] == 1
        assert profile["capabilities"] == LINKED_OPTIONAL_CAPABILITIES
        capability_revision = int(profile["capabilityRevision"])

        read_profile = await asyncio.to_thread(
            request_json,
            base_url,
            f"{profile_root}?{linked_query(deviceGeneration=device_generation)}",
            bearer=STOCK_BEARER,
        )
        assert read_profile == {
            "protocolVersion": 3,
            "deviceId": linked_device_id,
            "deviceGeneration": device_generation,
            "capabilityRevision": capability_revision,
            "capabilities": LINKED_OPTIONAL_CAPABILITIES,
        }

        rich_gate_status, rich_gate = await asyncio.to_thread(
            request_json_result,
            base_url,
            "/__stock/profile",
            method="POST", reconcile=stock_mutation_receipt("POST"),
            payload={"gatewayId": gateway_id, "profile": "rich"},
            bearer=STOCK_BEARER,
        )
        assert rich_gate_status == 200
        assert rich_gate == {"gatewayId": gateway_id, "profile": "rich"}

        topology_path = (
            f"/v1/relay/gateways/{gateway_id}/conversations?"
            + linked_query(
                deviceId=linked_device_id,
                deviceGeneration=device_generation,
                capabilityRevision=capability_revision,after=0,limit=100,
            )
        )
        dormant_status, dormant = await asyncio.to_thread(
            request_json_result,
            base_url,
            topology_path,
            bearer=STOCK_BEARER,
        )
        assert dormant_status == 200
        assert dormant["conversations"]  # V3 topology is independent of an attached stock socket.
        conversation_roots = {
            str(row["conversationId"]): str(row["channelId"])
            for row in dormant["conversations"]
        }

        event_root = f"/v1/relay/gateways/{gateway_id}/events"

        def event_path(after: int) -> str:
            return (
                f"{event_root}?"
                + linked_query(
                    deviceId=linked_device_id,
                    deviceGeneration=device_generation,
                    capabilityRevision=capability_revision,
                    after=after,
                    limit=100,
                )
            )

        registration_floor = 0
        for _ in range(10):
            floor_page = await asyncio.to_thread(
                request_json,
                base_url,
                event_path(registration_floor),
                bearer=STOCK_BEARER,
            )
            assert floor_page["events"] == []
            next_cursor = int(floor_page["nextCursor"])
            if floor_page["kind"] == "empty":
                assert next_cursor == registration_floor
                break
            assert floor_page["kind"] == "gap"
            assert next_cursor > registration_floor
            registration_floor = next_cursor
            await asyncio.sleep(.25)
        else:
            raise AssertionError("linked registration cursor did not reach its floor")

        selected_linked = await asyncio.to_thread(
            request_json,
            base_url,
            "/__stock/profile",
            method="POST", reconcile=stock_mutation_receipt("POST"),
            payload={"gatewayId": gateway_id, "profile": "linked"},
            bearer=STOCK_BEARER,
        )
        assert selected_linked == {
            "gatewayId": gateway_id,
            "profile": "linked",
        }

        await asyncio.wait_for(rich_transport.disconnect(), timeout=8)
        linked_transport = ForwardingResultRecorder(
            base_url,
            "relay",
            "",
            gateway_id=gateway_id,
            upgrade_secret=secret,
            reconnect=True,
            reconnect_backoff_s=0.05,
            reconnect_max_backoff_s=0.1,
        )
        linked_adapter = RelayAdapter(
            PlatformConfig(enabled=True),
            rich_descriptor,
            linked_transport,
        )
        final_trace = StockFinalTrace()
        linked_transport.final_trace = final_trace
        original_admit = linked_adapter._start_session_processing

        def observe_admission(event: Any, session_key: str, **kwargs: Any) -> bool:
            watching = final_trace.trigger == str(getattr(event, "message_id", ""))
            result = original_admit(event, session_key, **kwargs)
            if watching:
                task = linked_adapter._session_tasks.get(session_key)
                ordinal = None if current_stock_owner is None or task not in current_stock_owner.tasks else current_stock_owner.tasks[task]["ordinal"]
                final_trace.admitted_task = ordinal
                final_trace.record("admission", admitted=result is True, originalTaskOrdinal=ordinal)
            return result

        linked_adapter._start_session_processing = observe_admission
        ordinary_events: list[Any] = []
        observed_events: list[Any] = []
        base_final_responses: dict[str, str] = {}
        prompt_sessions: list[str] = []
        slash_sessions: list[str] = []
        prompt_waiters: list[asyncio.Task[Any]] = []
        stream_task: asyncio.Task[Any] | None = None
        live_socket: Any | None = None

        async def ordinary_handler(event: Any) -> str | None:
            ordinary_events.append(event)
            response = base_final_responses.get(str(getattr(event, "message_id", "")))
            if final_trace.trigger == str(getattr(event, "message_id", "")):
                final_trace.record("handler", responsePresent=bool(response))
            return response

        async def observe_and_forward(event: Any) -> None:
            observed_events.append(event)
            watching = final_trace.trigger == str(getattr(event, "message_id", ""))
            if watching:
                final_trace.record("inbound_begin")
            try:
                await linked_adapter._on_inbound(event)
            except BaseException as error:
                if watching:
                    final_trace.record("inbound_error", errorType=safe_error_type(error))
                raise
            if watching:
                final_trace.record("inbound_end")

        def source_identity(event: Any) -> tuple[str, str, str | None, str]:
            return (
                str(event.source.chat_id),
                str(event.source.chat_type),
                None
                if event.source.thread_id is None
                else str(event.source.thread_id),
                str(event.source.user_id),
            )

        async def wait_observed(message_id: str) -> Any:
            await wait_for(
                lambda: any(
                    str(getattr(event, "message_id", "")) == message_id
                    for event in observed_events
                ),
                message=f"stock adapter did not observe {message_id}",
            )
            return next(
                event
                for event in observed_events
                if str(getattr(event, "message_id", "")) == message_id
            )

        projection_cursor = registration_floor

        async def before_projection_action() -> int:
            return await stock_cursor_before_action(
                lambda remaining, cursor: asyncio.to_thread(
                    request_json, base_url, event_path(cursor),
                    bearer=STOCK_BEARER, timeout_seconds=min(15, remaining),
                ),
                after_cursor=projection_cursor,
            )

        async def wait_projected(
            predicate: Callable[[dict[str, Any]], bool],
            message: str,
            *, expected_ids=None,
        ) -> tuple[dict[str, Any], dict[str, Any]]:
            return await wait_stock_projected(
                lambda remaining, cursor, *, monotonic_deadline: asyncio.to_thread(
                    request_json, base_url, event_path(cursor),
                    bearer=STOCK_BEARER, timeout_seconds=min(15, remaining),
                    monotonic_deadline=monotonic_deadline,
                ),
                predicate, message,
                final_trace,
                after_cursor=projection_cursor, expected_ids=expected_ids,
                pass_transport_deadline=True,
                timeout_seconds=STOCK_PROJECTION_SECONDS,
            )

        action_path = (
            f"/v1/relay/gateways/{gateway_id}/actions?"
            + linked_query(
                deviceId=linked_device_id,
                deviceGeneration=device_generation,
                capabilityRevision=capability_revision,
            )
        )

        async def app_action(payload: dict[str, Any]) -> tuple[int, dict[str, Any]]:
            payload = dict(payload)
            conversation_id = str(payload["channelId"])
            payload["conversationId"] = conversation_id
            # Addresses are stable. Re-reading all topology before every action
            # spent the real pre-auth IP window on redundant v3 fixture reads.
            payload["channelId"] = conversation_roots.get(conversation_id, conversation_id)
            # Preserve the actual v3 response through the test-only witness;
            # a partial public event page cannot reconstruct that receipt.
            return await asyncio.to_thread(request_json_result, base_url, action_path,
                method="POST", reconcile=stock_mutation_receipt("POST"), payload=payload, bearer=STOCK_BEARER)

        async def send_app_text(
            channel_id: str,
            message_id: str,
            text: str,
        ) -> Any:
            status, accepted = await app_action(
                {
                    "type": "send_text",
                    "channelId": channel_id,
                    "clientMessageId": message_id,
                    "text": text,
                }
            )
            assert status == 201
            assert accepted["type"] == "message_accepted"
            return await wait_observed(message_id)

        async def patch_channel(
            channel_id: str,
            payload: dict[str, Any],
        ) -> tuple[int, dict[str, Any]]:
            if "displayName" in payload:
                row = next(row for row in (await topology())["conversations"] if row["conversationId"] == channel_id)
                return await asyncio.to_thread(request_json_result, base_url,
                    f"/v1/relay/gateways/{gateway_id}/conversations/{channel_id}?" + linked_query(
                        deviceId=linked_device_id, deviceGeneration=device_generation, capabilityRevision=capability_revision),
                    method="PATCH", reconcile=stock_mutation_receipt("PATCH"), payload={"channelId":row["channelId"],"clientActionId":str(uuid.uuid4()),
                        "expectedRevision":row["revision"],"title":payload["displayName"]}, bearer=STOCK_BEARER)
            return await asyncio.to_thread(
                request_json_result,
                base_url,
                f"/v1/relay/gateways/{gateway_id}/channels/{channel_id}",
                method="PATCH", reconcile=stock_mutation_receipt("PATCH"),
                payload=payload,
                bearer=STOCK_BEARER,
            )

        async def delete_channel(channel_id: str) -> tuple[int, dict[str, Any]]:
            row = next(row for row in (await topology())["conversations"] if row["conversationId"] == channel_id)
            if row["legacyChannelId"] is None:
                return await asyncio.to_thread(request_json_result, base_url,
                    f"/v1/relay/gateways/{gateway_id}/conversations/{channel_id}?" + linked_query(
                        deviceId=linked_device_id,deviceGeneration=device_generation,capabilityRevision=capability_revision),
                    method="DELETE", reconcile=stock_mutation_receipt("DELETE"),payload={"channelId":row["channelId"],"clientActionId":str(uuid.uuid4()),"expectedRevision":row["revision"]},bearer=STOCK_BEARER)
            return await asyncio.to_thread(request_json_result,base_url,
                f"/v1/relay/gateways/{gateway_id}/channels/{channel_id}",method="DELETE", reconcile=stock_mutation_receipt("DELETE"),bearer=STOCK_BEARER)

        async def topology() -> dict[str, Any]:
            page = await asyncio.to_thread(
                request_json,
                base_url,
                topology_path,
                bearer=STOCK_BEARER,
            )
            conversation_roots.update({str(row["conversationId"]): str(row["channelId"])
                                       for row in page["conversations"]})
            return page

        proof_error: BaseException | None = None
        legacy_roots_verified = 0
        try:
            linked_adapter.set_message_handler(ordinary_handler)
            assert await linked_adapter.connect() is True
            assert linked_transport.forwarded_hellos
            assert linked_adapter.descriptor.supports_threads is True
            assert linked_adapter.descriptor.markdown_dialect == "markdown"
            for operation in (
                "prompt",
                "thread_create",
                "thread_rename",
                "react",
            ):
                assert linked_adapter.descriptor.supports_op(operation)
            linked_transport.set_inbound_handler(observe_and_forward)

            original_socket = linked_transport._ws
            assert original_socket is not None
            adapter_identity = id(linked_adapter)
            await asyncio.wait_for(original_socket.close(), timeout=12)
            reconnect_profile_status, reconnect_profile = await asyncio.to_thread(
                request_json_result,
                base_url,
                "/__stock/profile",
                method="POST", reconcile=stock_mutation_receipt("POST"),
                payload={"gatewayId": gateway_id, "profile": "linked"},
                bearer=STOCK_BEARER,
            )
            assert reconnect_profile_status == 200
            assert reconnect_profile == {
                "gatewayId": gateway_id,
                "profile": "linked",
            }
            await wait_for(
                lambda: linked_transport._ws is not None
                and linked_transport._ws is not original_socket
                and linked_transport._descriptor is not None
                and linked_transport._descriptor.supports_threads is True,
                message="stock transport did not reconnect",
                timeout=8,
            )
            reconnected_descriptor = await linked_transport.handshake()
            assert len(linked_transport.forwarded_hellos) >= 2
            assert all("transferPolicy" not in hello for hello in linked_transport.forwarded_hellos)
            assert reconnected_descriptor.supports_threads is True
            assert reconnected_descriptor.supports_op("prompt")
            assert id(linked_adapter) == adapter_identity

            legacy_events: list[Any] = []
            for index, legacy_channel_id in enumerate(
                legacy_channel_ids,
                start=1,
            ):
                legacy_event = await send_app_text(
                    legacy_channel_id,
                    str(uuid.uuid5(uuid.NAMESPACE_URL, f"linked-profile-legacy-root-{index}")),
                    f"legacy root {index} after linked selection",
                )
                assert source_identity(legacy_event)[0:3] == (
                    legacy_channel_id,
                    "dm",
                    None,
                )
                legacy_events.append(legacy_event)
                legacy_roots_verified += 1
            assert legacy_roots_verified == len(legacy_channel_ids) == 3
            legacy_event = legacy_events[0]

            parsed_base = urllib.parse.urlsplit(base_url)
            live_path = (
                f"/v1/relay/gateways/{gateway_id}/live?"
                + linked_query(
                    deviceId=linked_device_id,
                    deviceGeneration=device_generation,
                    capabilityRevision=capability_revision,
                )
            )
            live_url = urllib.parse.urlunsplit(
                (
                    "wss" if parsed_base.scheme == "https" else "ws",
                    parsed_base.netloc,
                    live_path,
                    "",
                    "",
                )
            )

            async def receive_topology_hint(socket: Any) -> dict[str, Any]:
                deadline = asyncio.get_running_loop().time() + 5
                while True:
                    remaining = deadline - asyncio.get_running_loop().time()
                    if remaining <= 0:
                        raise AssertionError("stock topology hint was not delivered")
                    frame = json.loads(
                        await asyncio.wait_for(socket.recv(), timeout=remaining)
                    )
                    event = frame.get("event")
                    if (
                        isinstance(event, dict)
                        and event.get("type") == "topology_changed"
                    ):
                        return frame
                    assert frame.get("type") == "event" or (
                        frame.get("type") == "live"
                        and isinstance(event, dict)
                        and event.get("type") == "transient_status"
                    ), frame

            live_socket = await connect_websocket(
                live_url,
                additional_headers={"Authorization": f"Bearer {STOCK_BEARER}"},
            )
            assert json.loads(
                await asyncio.wait_for(live_socket.recv(), timeout=5)
            ) == {
                "type": "live",
                "event": {"version": 2, "type": "transient_status_reset"},
            }

            root_status, linked_root = await asyncio.to_thread(
                request_json_result,
                base_url,
                f"/v1/relay/gateways/{gateway_id}/channels",
                method="POST", reconcile=stock_mutation_receipt("POST"),
                payload={"displayName": "Linked stock root"},
                bearer=STOCK_BEARER,
            )
            assert root_status == 201
            root_id = str(linked_root["channelId"])
            topology_hint = await receive_topology_hint(live_socket)
            assert topology_hint["type"] == "live"
            assert topology_hint["event"]["version"] == 2
            assert topology_hint["event"]["type"] == "topology_changed"
            assert type(topology_hint["event"]["topologyRevision"]) is int
            assert not {
                "sequence",
                "cursor",
                "eventId",
                "bufferId",
            }.intersection(topology_hint.keys() | topology_hint["event"].keys())
            await asyncio.wait_for(live_socket.close(), timeout=12)
            live_socket = None

            root_event = await send_app_text(
                root_id,
                str(uuid.uuid5(uuid.NAMESPACE_URL, "linked-root-user")),
                "linked root user message",
            )
            root_identity = source_identity(root_event)
            assert root_identity[0:3] == (root_id, "group", None)

            live_socket = await connect_websocket(
                live_url,
                additional_headers={"Authorization": f"Bearer {STOCK_BEARER}"},
            )
            assert json.loads(
                await asyncio.wait_for(live_socket.recv(), timeout=5)
            ) == {
                "type": "live",
                "event": {"version": 2, "type": "transient_status_reset"},
            }

            physical_before = await asyncio.to_thread(request_json,base_url,f"/v1/relay/gateways/{gateway_id}/channels",bearer=STOCK_BEARER)
            create_index = len(linked_transport.outbound_frames)
            child_id = await linked_adapter.create_handoff_thread(
                root_event.source.chat_id,
                "Linked stock child",
            )
            assert child_id
            created_frames = [
                frame
                for frame in linked_transport.outbound_frames[create_index:]
                if frame.get("action", {}).get("op") == "thread_create"
            ]
            assert len(created_frames) == 1
            child_create_frame = created_frames[0]
            assert child_create_frame["action"] == {
                "op": "thread_create",
                "chat_id": root_id,
                "thread_name": "Linked stock child",
                "metadata": {"user_id": root_identity[3]},
            }
            thread_hint = await receive_topology_hint(live_socket)
            assert thread_hint["event"]["version"] == 2
            assert thread_hint["event"]["type"] == "topology_changed"
            assert type(thread_hint["event"]["topologyRevision"]) is int

            physical_after = await asyncio.to_thread(request_json,base_url,f"/v1/relay/gateways/{gateway_id}/channels",bearer=STOCK_BEARER)
            assert physical_after == physical_before
            topology_after_create = await topology()
            assert topology_after_create["protocolVersion"] == 3
            assert topology_after_create["deviceGeneration"] == device_generation
            assert (
                topology_after_create["capabilityRevision"]
                == capability_revision
            )
            topology_rows = topology_after_create["conversations"]
            assert isinstance(topology_rows, list)
            for row in topology_rows:
                assert set(row) == {"gatewayId","channelId","conversationId","threadId","legacyChannelId",
                    "parentConversationId","title","origin","jobId","lifecycle","createdAt","updatedAt","revision"}
                assert isinstance(row["createdAt"], int)
            row_by_id = {str(row["conversationId"]): row for row in topology_rows}
            assert row_by_id[root_id]["parentConversationId"] is None
            assert row_by_id[str(child_id)]["parentConversationId"] == root_id

            await asyncio.wait_for(live_socket.close(), timeout=12)
            live_socket = None

            child_event = await send_app_text(
                str(child_id),
                str(uuid.uuid5(uuid.NAMESPACE_URL, "linked-child-user")),
                "linked child user message",
            )
            child_identity = source_identity(child_event)
            assert child_identity == (
                root_id,
                "thread",
                str(child_id),
                root_identity[3],
            )
            cron_job_id = "stock-cron-boundary-job"
            cron_router = DeliveryRouter(
                GatewayConfig(
                    platforms={Platform.RELAY: PlatformConfig(enabled=True)}
                ),
                {Platform.RELAY: linked_adapter},
            )
            assert (
                cron_router._deliver_to_platform.__func__
                is DeliveryRouter._deliver_to_platform
            )
            cron_cases = [
                (
                    DeliveryTarget(
                        platform=Platform.RELAY,
                        chat_id=root_id,
                        is_explicit=True,
                    ),
                    "stock cron root delivery",
                    {"job_id": cron_job_id},
                    root_id,
                    {
                        "job_id": cron_job_id,
                        "user_id": root_identity[3],
                    },
                ),
                (
                    DeliveryTarget(
                        platform=Platform.RELAY,
                        chat_id=root_id,
                        thread_id=str(child_id),
                        is_explicit=True,
                    ),
                    "stock cron child delivery",
                    {"job_id": cron_job_id, "thread_id": str(child_id)},
                    str(child_id),
                    {
                        "job_id": cron_job_id,
                        "thread_id": str(child_id),
                        "user_id": child_identity[3],
                    },
                ),
            ]
            for (
                delivery_target,
                delivery_text,
                route_metadata,
                projected_channel,
                expected_metadata,
            ) in cron_cases:
                frame_index = len(linked_transport.outbound_frames)
                projection_cursor = await before_projection_action()
                delivery_result = await cron_router._deliver_to_platform(
                    delivery_target,
                    delivery_text,
                    route_metadata,
                )
                assert delivery_result.success is True
                assert delivery_result.message_id
                delivery_frames = [
                    frame
                    for frame in linked_transport.outbound_frames[frame_index:]
                    if frame.get("action", {}).get("op") == "send"
                    and frame.get("action", {}).get("content") == delivery_text
                ]
                assert len(delivery_frames) == 1
                assert delivery_frames[0]["action"]["chat_id"] == root_id
                assert (
                    delivery_frames[0]["action"]["metadata"]
                    == expected_metadata
                )
                projected_delivery, _ = await wait_projected(
                    lambda event, message_id=delivery_result.message_id: (
                        event.get("messageId") == message_id
                    ),
                    f"stock cron delivery was not projected to {projected_channel}",
                )
                assert projected_delivery["conversationId"] == projected_channel
                assert projected_delivery["content"] == delivery_text
            projection_cursor = await before_projection_action()
            child_reply = await linked_adapter.send(
                child_event.source.chat_id,
                "linked child Hermes reply",
                metadata={
                    "thread_id": child_event.source.thread_id,
                    "user_id": child_event.source.user_id,
                },
            )
            assert child_reply.success is True
            assert child_reply.message_id
            projected_child_reply, _ = await wait_projected(
                lambda event: event.get("messageId") == child_reply.message_id,
                "linked child reply was not projected",
            )
            assert projected_child_reply["conversationId"] == child_id
            assert projected_child_reply["content"] == "linked child Hermes reply"
            assert projected_child_reply["metadata"]["textFormat"] == "markdown"
            assert not any(
                event.get("messageId") == child_reply.message_id
                and event.get("conversationId") != child_id
                for event in (
                    await asyncio.to_thread(
                        request_json,
                        base_url,
                        event_path(registration_floor),
                        bearer=STOCK_BEARER,
                    )
                )["events"]
            )

            direct_long_send = fixed_long_text(
                "stock RelayAdapter long send",
                "S",
            )
            direct_long_edit = fixed_long_text(
                "stock RelayAdapter long edit",
                "E",
            )
            direct_frame_index = len(linked_transport.outbound_frames)
            direct_long_result = await linked_adapter.send(
                root_id,
                direct_long_send,
                metadata={
                    "thread_id": str(child_id),
                    "user_id": child_identity[3],
                },
            )
            assert direct_long_result.success is True
            assert direct_long_result.message_id
            projection_cursor = await before_projection_action()
            direct_long_edit_result = await linked_adapter.edit_message(
                root_id,
                str(direct_long_result.message_id),
                direct_long_edit,
                metadata={
                    "thread_id": str(child_id),
                    "user_id": child_identity[3],
                },
            )
            assert direct_long_edit_result.success is True
            assert (
                direct_long_edit_result.message_id
                == direct_long_result.message_id
            )
            direct_long_frames = linked_transport.outbound_frames[
                direct_frame_index:
            ]
            assert [
                frame.get("action", {}).get("op")
                for frame in direct_long_frames
            ] == ["send", "edit"]
            assert direct_long_frames[0]["action"]["content"] == direct_long_send
            assert direct_long_frames[1]["action"]["content"] == direct_long_edit
            await wait_projected(
                lambda event: event.get("messageId")
                == direct_long_result.message_id
                and event.get("type") == "message_edited"
                and event.get("conversationId") == child_id
                and event.get("content") == direct_long_edit,
                "real stock RelayAdapter long send/edit was not projected",
            )

            next_child_event = await send_app_text(
                str(child_id),
                str(uuid.uuid5(uuid.NAMESPACE_URL, "linked-child-next")),
                "linked child next reply",
            )
            assert source_identity(next_child_event) == child_identity

            projection_cursor = await before_projection_action()
            legacy_reply = await linked_adapter.send(
                legacy_event.source.chat_id,
                "legacy DM Hermes reply",
                metadata={"user_id": legacy_event.source.user_id},
            )
            assert legacy_reply.success is True
            projected_legacy, _ = await wait_projected(
                lambda event: event.get("messageId") == legacy_reply.message_id,
                "legacy DM reply was not projected",
                expected_ids={"messageId": legacy_reply.message_id},
            )
            assert projected_legacy["conversationId"] == legacy_channel_ids[0]

            assert (
                linked_adapter._send_with_retry.__func__
                is BasePlatformAdapter._send_with_retry
            )
            await wait_for(
                lambda: not linked_adapter._active_sessions,
                message="stock background handlers did not settle",
            )
            base_final_cases = [
                (
                    legacy_channel_ids[0],
                    str(uuid.uuid5(uuid.NAMESPACE_URL, "stock-base-final-dm-user")),
                    "stock Base final DM reply",
                    legacy_channel_ids[0],
                    {
                        "user_id": str(legacy_event.source.user_id),
                        "notify": True,
                    },
                ),
                (
                    root_id,
                    str(uuid.uuid5(uuid.NAMESPACE_URL, "stock-base-final-group-user")),
                    "stock Base final group reply",
                    root_id,
                    {"user_id": root_identity[3], "notify": True},
                ),
                (
                    str(child_id),
                    str(uuid.uuid5(uuid.NAMESPACE_URL, "stock-base-final-child-user")),
                    "stock Base final child reply",
                    str(child_id),
                    {
                        "thread_id": str(child_id),
                        "user_id": child_identity[3],
                        "notify": True,
                    },
                ),
                (
                    str(child_id),
                    str(uuid.uuid5(uuid.NAMESPACE_URL, "stock-base-long-final-child-user")),
                    fixed_long_text("stock Base long final child reply", "B"),
                    str(child_id),
                    {
                        "thread_id": str(child_id),
                        "user_id": child_identity[3],
                        "notify": True,
                    },
                ),
            ]
            for cell, (
                target_channel,
                trigger_id,
                reply_text,
                projected_channel,
                expected_metadata,
            ) in zip(("dm", "group", "child", "long_child"), base_final_cases, strict=True):
                with stock_diagnostic_scope("final_delivery", cell=cell,
                        expected_ids={"triggerId": trigger_id, "conversationId": projected_channel}) as diagnostic:
                    final_trace.diagnostic = diagnostic
                    final_trace.begin(cell, trigger_id, reply_text)
                    base_final_responses[trigger_id] = reply_text
                    frame_index = len(linked_transport.outbound_frames)
                    projection_cursor = await before_projection_action()
                    await send_app_text(
                        target_channel,
                        trigger_id,
                        f"trigger {trigger_id}",
                    )
                    projected_reply, _ = await wait_projected(
                        lambda event, reply_text=reply_text: (
                            event.get("content") == reply_text
                        ),
                        f"real stock final delivery missing for {trigger_id}",
                    )
                    diagnostic.checkpoint = "final_conversation"
                    assert projected_reply["conversationId"] == projected_channel
                    final_frames = [
                        frame
                        for frame in linked_transport.outbound_frames[frame_index:]
                        if frame.get("action", {}).get("op") == "send"
                    ]
                    diagnostic.checkpoint = "final_frames"
                    diagnostic.expected["frameCount"] = 1
                    diagnostic.observed["frameCount"] = len(final_frames)
                    assert len(final_frames) == 1
                    diagnostic.observed["contentMatches"] = final_frames[0]["action"]["content"] == reply_text
                    assert final_frames[0]["action"]["content"] == reply_text
                    diagnostic.observed["metadataMatches"] = final_frames[0]["action"]["metadata"] == expected_metadata
                    assert final_frames[0]["action"]["metadata"] == expected_metadata
                    diagnostic.checkpoint = "final_settlement"
                    diagnostic.observed["activeSessionCount"] = len(linked_adapter._active_sessions)
                    try:
                        await wait_for(
                            lambda: not linked_adapter._active_sessions,
                            message=f"stock final delivery did not settle for {trigger_id}",
                        )
                    finally:
                        diagnostic.observed["activeSessionCount"] = len(linked_adapter._active_sessions)

            final_trace.trigger = None
            stream_consumer = GatewayStreamConsumer(
                linked_adapter,
                root_id,
                StreamConsumerConfig(
                    edit_interval=0.0,
                    buffer_threshold=1,
                    cursor="",
                ),
                metadata={
                    "thread_id": str(child_id),
                    "user_id": child_identity[3],
                },
                initial_reply_to_id=str(child_event.message_id),
            )
            preview_text = "stock stream preview child reply"
            final_text = "stock stream final child reply"
            stream_frame_index = len(linked_transport.outbound_frames)
            projection_cursor = await before_projection_action()
            stream_task = asyncio.create_task(stream_consumer.run())
            stream_consumer.on_delta(preview_text)
            await wait_for(
                lambda: any(
                    frame.get("action", {}).get("op") == "send"
                    and frame.get("action", {}).get("content") == preview_text
                    for frame in linked_transport.outbound_frames[
                        stream_frame_index:
                    ]
                ),
                message="stock consumer did not emit its preview send",
            )
            preview_frames = [
                frame
                for frame in linked_transport.outbound_frames[stream_frame_index:]
                if frame.get("action", {}).get("op") == "send"
                and frame.get("action", {}).get("content") == preview_text
            ]
            assert len(preview_frames) == 1
            assert preview_frames[0]["action"]["chat_id"] == root_id
            assert preview_frames[0]["action"]["reply_to"] == str(
                child_event.message_id
            )
            assert preview_frames[0]["action"]["metadata"] == {
                "thread_id": str(child_id),
                "user_id": child_identity[3],
                "expect_edits": True,
                "reply_to_message_id": str(child_event.message_id),
            }
            preview_event, _ = await wait_projected(
                lambda event: event.get("type") == "message_created"
                and event.get("conversationId") == child_id
                and event.get("content") == preview_text,
                "real stock stream preview was not projected",
            )
            preview_message_id = str(preview_event["messageId"])
            assert stream_consumer.message_id == preview_message_id

            projection_cursor = await before_projection_action()
            stream_consumer.finish(final_text)
            await asyncio.wait_for(stream_task, timeout=5)
            final_frames = [
                frame
                for frame in linked_transport.outbound_frames[stream_frame_index:]
                if frame.get("action", {}).get("op") == "edit"
                and frame.get("action", {}).get("message_id")
                == preview_message_id
            ]
            assert len(final_frames) == 1
            assert final_frames[0]["action"]["chat_id"] == root_id
            assert final_frames[0]["action"]["content"] == final_text
            assert final_frames[0]["action"]["metadata"] == {
                "thread_id": str(child_id),
                "user_id": child_identity[3],
            }
            await wait_projected(
                lambda event: event.get("messageId") == preview_message_id
                and event.get("type") == "message_edited"
                and event.get("conversationId") == child_id
                and event.get("content") == final_text,
                "real stock final edit was not projected",
            )
            assert stream_consumer.final_response_sent is True
            assert stream_consumer.final_content_delivered is True
            assert stream_consumer.delivered_final_matches(final_text) is True

            async def set_receipt_limit(limit: int) -> None:
                await asyncio.to_thread(request_json, base_url, "/__stock/receipt-limit", method="POST", reconcile=stock_mutation_receipt("POST"),
                    payload={"gatewayId": gateway_id, "limit": limit}, bearer=STOCK_BEARER)

            # Actual unmodified BasePlatformAdapter retries a fresh request UUID.
            # Its first attempt is definitely refused BEFORE any effect/receipt.
            capacity_text = "stock no-effect capacity automatic retry"
            await set_receipt_limit(1)
            capacity_start = len(linked_transport.outbound_frames)
            capacity_retry_release = asyncio.Event()
            linked_transport.capacity_retry_release = capacity_retry_release
            retry_task = asyncio.create_task(linked_adapter._send_with_retry(
                chat_id=root_id, content=capacity_text,
                metadata={"user_id":root_identity[3]}, max_retries=2, base_delay=0.1))
            try:
                await wait_for(lambda: len(linked_transport.outbound_frames)>capacity_start,
                    message="stock capacity attempt missing")
                await wait_for(lambda: any(result.get("code")=="capacity_unavailable" for action,result in linked_transport.results if action.get("content")==capacity_text),
                    message="stock capacity refusal was not recorded")
                await set_receipt_limit(100_000)
            except BaseException:
                retry_task.cancel()
                await asyncio.gather(retry_task, return_exceptions=True)
                raise
            finally:
                capacity_retry_release.set()
                linked_transport.capacity_retry_release = None
            retry_result = await asyncio.wait_for(retry_task, timeout=10)
            assert retry_result.success is True
            capacity_frames = linked_transport.outbound_frames[capacity_start:]
            # Capacity is restored before the real caller receives the refusal,
            # so its first fresh-ID retry succeeds regardless of HTTP timing.
            assert len(capacity_frames)==2
            assert capacity_frames[0]["requestId"] != capacity_frames[1]["requestId"]
            assert 2 <= len(capacity_frames) <= 3
            assert all(frame["action"].get("op") == "send"
                and frame["action"].get("content") == capacity_text for frame in capacity_frames)
            assert len({frame["requestId"] for frame in capacity_frames}) == len(capacity_frames)
            capacity_results = [result for action, result in linked_transport.results
                if action.get("content") == capacity_text]
            assert len(capacity_results) == len(capacity_frames)
            assert all(result.get("success") is False
                and result.get("code") == "capacity_unavailable"
                and result.get("effect") == "not_applied"
                and result.get("retryable") is True for result in capacity_results[:-1])
            assert capacity_results[-1].get("success") is True
            capacity_history = await asyncio.to_thread(request_json,base_url,event_path(registration_floor),bearer=STOCK_BEARER)
            assert len([event for event in capacity_history["events"] if event.get("content")==capacity_text])==1

            # Controlled original-frame replay is a separate real transport path.
            # It proves the refused ID stays available, without pretending stock
            # automatically preserves that ID across BasePlatformAdapter retries.
            original_text = "stock no-effect capacity original frame replay"
            await set_receipt_limit(1)
            original_start = len(linked_transport.outbound_frames)
            refused = await linked_transport.send_outbound({"op":"send","chat_id":root_id,"content":original_text})
            assert refused.get("success") is False
            original_frame=linked_transport.outbound_frames[original_start]
            await set_receipt_limit(100_000)
            await wait_for(lambda: linked_transport._ws is not None,message="stock did not reconnect after capacity refusal")
            replayed=await linked_transport.replay_outbound_frame(original_frame)
            assert replayed.get("success") is True
            assert await linked_transport.replay_outbound_frame(original_frame)==replayed
            original_history = await asyncio.to_thread(request_json,base_url,event_path(registration_floor),bearer=STOCK_BEARER)
            assert len([event for event in original_history["events"] if event.get("content")==original_text])==1
            print(json.dumps({"qualification":"capacity_retry","automaticAttempts":len(capacity_frames),"automaticFreshId":True,"automaticEvents":1,"controlledOriginalIdEvents":1}))

            rejected_target = str(uuid.uuid4())
            rejected_text = "stock rejected target must stay absent"
            rejected_frame_index = len(linked_transport.outbound_frames)
            rejected_result = await linked_adapter._send_with_retry(
                chat_id=rejected_target,
                content=rejected_text,
                metadata=_mark_notify_metadata(
                    {"user_id": root_identity[3]}
                ),
            )
            assert rejected_result.success is False
            assert type(rejected_result.error) is str
            assert rejected_result.error == "Action rejected"
            assert rejected_result.retryable is False
            rejected_frames = linked_transport.outbound_frames[
                rejected_frame_index:
            ]
            assert len(rejected_frames) == 2
            assert all(
                frame.get("action", {}).get("chat_id") == rejected_target
                and frame.get("action", {}).get("metadata")
                == {"user_id": root_identity[3], "notify": True}
                for frame in rejected_frames
            )
            rejected_history = await asyncio.to_thread(
                request_json,
                base_url,
                event_path(registration_floor),
                bearer=STOCK_BEARER,
            )
            assert not any(
                event.get("conversationId") == rejected_target
                or rejected_text in str(event.get("content", ""))
                for event in rejected_history["events"]
            )

            sibling_id = await linked_adapter.create_handoff_thread(
                root_id,
                "Linked stock sibling",
            )
            assert sibling_id and sibling_id != child_id
            active_status, active_root = await asyncio.to_thread(
                request_json_result,
                base_url,
                f"/v1/relay/gateways/{gateway_id}/channels",
                method="POST", reconcile=stock_mutation_receipt("POST"),
                payload={"displayName": "Independent stock root"},
                bearer=STOCK_BEARER,
            )
            assert active_status == 201
            active_root_id = str(active_root["channelId"])

            # Stock's inbound lifecycle may already have added this emoji.
            # Clear it before the cursor capture so this action must append a
            # fresh edit, rather than accepting an earlier lifecycle reaction.
            assert await linked_adapter._react(
                child_event.source.chat_id,
                str(uuid.uuid5(uuid.NAMESPACE_URL, "linked-child-user")),
                "✅", remove=True,
            ) is True
            projection_cursor = await before_projection_action()
            assert await linked_adapter._react(
                child_event.source.chat_id,
                str(uuid.uuid5(uuid.NAMESPACE_URL, "linked-child-user")),
                "✅",
            ) is True
            projected_reaction, _ = await wait_projected(
                lambda event: event.get("messageId") == str(uuid.uuid5(uuid.NAMESPACE_URL, "linked-child-user"))
                and event.get("type") == "message_edited"
                and {"actor": "hermes", "emoji": "✅"}
                in event.get("metadata", {}).get("reactions", []),
                "linked child reaction was not projected",
            )
            assert projected_reaction["conversationId"] == child_id
            assert projected_reaction["metadata"]["reactions"] == [
                {"actor": "hermes", "emoji": "✅"}
            ]
            all_linked_events = (
                await asyncio.to_thread(
                    request_json,
                    base_url,
                    event_path(registration_floor),
                    bearer=STOCK_BEARER,
                )
            )["events"]
            assert not any(
                event.get("messageId") == str(uuid.uuid5(uuid.NAMESPACE_URL, "linked-child-user"))
                and event.get("conversationId") in {root_id, sibling_id, active_root_id}
                and event.get("metadata", {}).get("reactions")
                for event in all_linked_events
            )

            assert await linked_adapter.rename_thread(
                str(child_id),
                "Connector renamed child",
                prefer_connector_created=True,
                parent_chat_id=root_id,
            ) is True
            renamed_rows = {
                str(row["conversationId"]): row for row in (await topology())["conversations"]
            }
            assert renamed_rows[str(child_id)]["title"] == (
                "Connector renamed child"
            )
            user_patch_status, user_patch = await patch_channel(
                str(child_id),
                {"displayName": "User-owned child title"},
            )
            assert user_patch_status == 200
            assert user_patch["title"] == "User-owned child title"
            assert await linked_adapter.rename_thread(
                str(child_id),
                "Must not clobber user title",
                prefer_connector_created=True,
                parent_chat_id=root_id,
            ) is False
            assert await linked_adapter.create_handoff_thread(
                str(child_id),
                "Nested child must fail",
            ) is None
            assert await linked_adapter.rename_thread(
                str(child_id),
                "Foreign parent must fail",
                prefer_connector_created=True,
                parent_chat_id=active_root_id,
            ) is False
            guarded_rows = {
                str(row["conversationId"]): row for row in (await topology())["conversations"]
            }
            assert guarded_rows[str(child_id)]["title"] == (
                "User-owned child title"
            )
            assert any(
                event.get("messageId") == str(uuid.uuid5(uuid.NAMESPACE_URL, "linked-child-user"))
                and event.get("conversationId") == child_id
                for event in all_linked_events
            )

            prompt_metadata = {
                "thread_id": str(child_id),
                "user_id": child_identity[3],
            }
            prompt_options = [
                {"id": "c0", "label": "Keep child"},
                {"id": "c1", "label": "Move child"},
                {"id": "other", "label": "✏️ Other (type your answer)"},
            ]

            async def answer_prompt(
                prompt_event: dict[str, Any],
                prompt_id: str,
                option_id: str,
                answer_id: str | None = None,
            ) -> tuple[int, dict[str, Any], dict[str, Any]]:
                body = {
                    "type": "answer_prompt",
                    "channelId": str(child_id),
                    "answerId": answer_id or str(uuid.uuid4()),
                    "promptMessageId": str(prompt_event["messageId"]),
                    "promptId": prompt_id,
                    "optionId": option_id,
                }
                status, result = await app_action(body)
                return status, result, body

            clarify_id = "stock-linked-clarify-choice"
            clarify_session = (
                f"agent:main:relay:thread:{root_id}:{child_id}"
            )
            prompt_sessions.append(clarify_session)
            clarify_gateway.register(
                clarify_id,
                clarify_session,
                "Keep or move this child?",
                ["Keep child", "Move child"],
            )
            choice_waiter = start_owned_clarify_waiter(clarify_gateway, clarify_id)
            prompt_waiters.append(choice_waiter)
            projection_cursor = await before_projection_action()
            clarify_result = await linked_adapter.send_clarify(
                root_id,
                "Keep or move this child?",
                ["Keep child", "Move child"],
                clarify_id,
                clarify_session,
                metadata=prompt_metadata,
            )
            assert clarify_result.success is True
            clarify_event, _ = await wait_projected(
                lambda event: event.get("messageId")
                == clarify_result.message_id,
                "clarify prompt was not projected",
            )
            assert clarify_event["conversationId"] == child_id
            clarify_snapshot = clarify_event["metadata"]["prompt"]
            wire_prompt = next(frame["action"] for frame in linked_transport.outbound_frames
                               if frame.get("action", {}).get("prompt_id") == clarify_snapshot["promptId"])
            # New stock localizes Other. The relay preserves choice text/IDs but
            # maps reserved labels into the app's frozen prompt-card vocabulary.
            assert wire_prompt["op"] == "prompt"
            assert wire_prompt["options"][:-1] == prompt_options[:-1]
            assert wire_prompt["options"][-1]["id"] == "other"
            assert isinstance(wire_prompt["options"][-1]["label"], str)
            assert clarify_snapshot == {
                "version": 1,
                "body": "❓ Keep or move this child?",
                "promptId": clarify_snapshot["promptId"],
                "kind": "clarify",
                "options": prompt_options,
                "state": "open",
                "ownerEvidence": "matching",
                "selectedOptionId": None,
            }
            clarify_prompt_id = str(clarify_snapshot["promptId"])
            ordinary_before_choice = len(ordinary_events)
            projection_cursor = await before_projection_action()
            choice_status, choice_answer, choice_body = await answer_prompt(
                clarify_event,
                clarify_prompt_id,
                "c1",
            )
            assert choice_status == 202
            assert choice_answer["state"] == "submitted"
            assert await asyncio.wait_for(choice_waiter, timeout=2) == "Move child"
            await wait_for(
                lambda: any(
                    getattr(event, "prompt_response", None)
                    == {
                        "prompt_id": clarify_prompt_id,
                        "option_id": "c1",
                        "prompt_message_id": clarify_result.message_id,
                    }
                    for event in observed_events
                ),
                message="structured clarify answer was not delivered",
            )
            clarify_response_event = next(
                event
                for event in observed_events
                if getattr(event, "prompt_response", None)
                and event.prompt_response.get("prompt_id") == clarify_prompt_id
            )
            assert source_identity(clarify_response_event) == child_identity
            assert len(ordinary_events) == ordinary_before_choice
            replay_status, replay_answer = await app_action(choice_body)
            assert replay_status == 202
            assert replay_answer == choice_answer
            conflict_status, conflict = await app_action(
                {**choice_body, "answerId": str(uuid.uuid4())}
            )
            assert conflict_status == 409
            assert conflict == {"error": "prompt_already_answered"}
            assert len(
                [
                    event
                    for event in observed_events
                    if getattr(event, "prompt_response", None)
                    and event.prompt_response.get("prompt_id")
                    == clarify_prompt_id
                ]
            ) == 1
            await wait_projected(
                lambda event: event.get("content") == "✅ Move child"
                and event.get("conversationId") == child_id,
                "clarify lifecycle acknowledgement was not projected",
            )

            foreign_status, foreign = await app_action(
                {
                    "type": "answer_prompt",
                    "channelId": str(child_id),
                    "answerId": str(uuid.uuid4()),
                    "promptMessageId": str(uuid.uuid4()),
                    "promptId": "ffffff.12345678",
                    "optionId": "c0",
                }
            )
            assert foreign_status == 409
            assert foreign == {"error": "prompt_unavailable"}
            assert len(ordinary_events) == ordinary_before_choice

            unknown_prompt_id = (
                f"{linked_adapter._prompt_owner_nonce}.deadbeef"
            )
            projection_cursor = await before_projection_action()
            unknown_result = await linked_adapter._send_prompt(
                root_id,
                prompt_kind="clarify",
                text="Unknown local prompt state",
                prompt_id=unknown_prompt_id,
                options=prompt_options,
                metadata=prompt_metadata,
            )
            assert unknown_result is not None and unknown_result.success is True
            unknown_event, _ = await wait_projected(
                lambda event: event.get("messageId")
                == unknown_result.message_id,
                "unknown-state prompt was not projected",
            )
            unknown_before = len(ordinary_events)
            unknown_status, _, _ = await answer_prompt(
                unknown_event,
                unknown_prompt_id,
                "c0",
            )
            assert unknown_status == 202
            await wait_for(
                lambda: any(
                    getattr(event, "prompt_response", None)
                    and event.prompt_response.get("prompt_id")
                    == unknown_prompt_id
                    for event in observed_events
                ),
                message="unknown-state answer was not delivered",
            )
            assert len(ordinary_events) == unknown_before

            expiry_session = clarify_session + ":short-expiry"
            prompt_sessions.append(expiry_session)
            expired_prompt_id = linked_adapter._mint_prompt(
                "clarify",
                {
                    "session_key": expiry_session,
                    "clarify_id": "stock-linked-short-expiry",
                    "choices": ["Keep child", "Move child"],
                    "chat_id": root_id,
                },
                timeout_s=0.05,
            )
            projection_cursor = await before_projection_action()
            expired_result = await linked_adapter._send_prompt(
                root_id,
                prompt_kind="clarify",
                text="Short helper expiry",
                prompt_id=expired_prompt_id,
                options=prompt_options,
                metadata=prompt_metadata,
            )
            assert expired_result is not None and expired_result.success is True
            expired_event, _ = await wait_projected(
                lambda event: event.get("messageId")
                == expired_result.message_id,
                "short-expiry prompt was not projected",
            )
            await asyncio.sleep(0.08)
            expired_before = len(ordinary_events)
            projection_cursor = await before_projection_action()
            expired_status, _, _ = await answer_prompt(
                expired_event,
                expired_prompt_id,
                "c0",
            )
            assert expired_status == 202
            await wait_for(
                lambda: any(
                    getattr(event, "prompt_response", None)
                    and event.prompt_response.get("prompt_id")
                    == expired_prompt_id
                    for event in observed_events
                ),
                message="short-expiry answer was not delivered",
            )
            assert len(ordinary_events) == expired_before
            await wait_projected(
                lambda event: str(event.get("content", "")).startswith(
                    "⌛ That prompt is no longer waiting"
                ),
                "expired prompt acknowledgement was not projected",
            )

            fresh_clarify_id = "stock-linked-fresh-adapter"
            fresh_session = clarify_session + ":fresh-adapter"
            prompt_sessions.append(fresh_session)
            clarify_gateway.register(
                fresh_clarify_id,
                fresh_session,
                "Which adapter owns this?",
                ["Old adapter", "New adapter"],
            )
            fresh_waiter = start_owned_clarify_waiter(clarify_gateway, fresh_clarify_id)
            prompt_waiters.append(fresh_waiter)
            projection_cursor = await before_projection_action()
            fresh_prompt = await linked_adapter.send_clarify(
                root_id,
                "Which adapter owns this?",
                ["Old adapter", "New adapter"],
                fresh_clarify_id,
                fresh_session,
                metadata=prompt_metadata,
            )
            assert fresh_prompt.success is True
            fresh_prompt_event, _ = await wait_projected(
                lambda event: event.get("messageId") == fresh_prompt.message_id,
                "fresh-adapter prompt was not projected",
            )
            fresh_prompt_id = str(
                fresh_prompt_event["metadata"]["prompt"]["promptId"]
            )
            fresh_adapter = RelayAdapter(
                PlatformConfig(enabled=True),
                linked_adapter.descriptor,
                linked_transport,
            )
            fresh_ordinary: list[Any] = []
            fresh_seen: list[Any] = []

            async def fresh_handler(event: Any) -> None:
                fresh_ordinary.append(event)

            async def fresh_observer(event: Any) -> None:
                fresh_seen.append(event)
                await fresh_adapter._on_inbound(event)

            fresh_adapter.set_message_handler(fresh_handler)
            linked_transport.set_inbound_handler(fresh_observer)
            fresh_status, _, _ = await answer_prompt(
                fresh_prompt_event,
                fresh_prompt_id,
                "c0",
            )
            assert fresh_status == 202
            await wait_for(
                lambda: any(
                    getattr(event, "prompt_response", None)
                    and event.prompt_response.get("prompt_id")
                    == fresh_prompt_id
                    for event in fresh_seen
                ),
                message="fresh-adapter foreign answer was not delivered",
            )
            assert not fresh_waiter.done()
            assert fresh_ordinary == []
            assert clarify_gateway.clear_session(fresh_session) == 1
            # New stock distinguishes session cancellation from an empty answer.
            assert await asyncio.wait_for(fresh_waiter, timeout=2) == getattr(clarify_gateway, "CANCELLED", "")
            linked_transport.set_inbound_handler(observe_and_forward)

            other_clarify_id = "stock-linked-clarify-other"
            other_session = clarify_session + ":other"
            prompt_sessions.append(other_session)
            other_entry = clarify_gateway.register(
                other_clarify_id,
                other_session,
                "Use a listed answer?",
                ["Listed answer"],
            )
            other_waiter = start_owned_clarify_waiter(clarify_gateway, other_clarify_id)
            prompt_waiters.append(other_waiter)
            projection_cursor = await before_projection_action()
            other_prompt = await linked_adapter.send_clarify(
                root_id,
                "Use a listed answer?",
                ["Listed answer"],
                other_clarify_id,
                other_session,
                metadata=prompt_metadata,
            )
            assert other_prompt.success is True
            other_event, _ = await wait_projected(
                lambda event: event.get("messageId") == other_prompt.message_id,
                "Other prompt was not projected",
            )
            other_prompt_id = str(
                other_event["metadata"]["prompt"]["promptId"]
            )
            other_before = len(ordinary_events)
            projection_cursor = await before_projection_action()
            other_status, _, _ = await answer_prompt(
                other_event,
                other_prompt_id,
                "other",
            )
            assert other_status == 202
            await wait_for(
                lambda: other_entry.awaiting_text,
                message="Other did not arm stock awaiting_text",
            )
            assert not other_waiter.done()
            assert len(ordinary_events) == other_before
            await wait_projected(
                lambda event: event.get("content") == "✏️ Type your answer:"
                and event.get("conversationId") == child_id,
                "Other acknowledgement was not projected",
            )
            assert clarify_gateway.clear_session(other_session) == 1
            assert await asyncio.wait_for(other_waiter, timeout=2) == getattr(clarify_gateway, "CANCELLED", "")

            # A multi_select clarify. Stock knows the flag, the relay op cannot
            # carry it, so the only door left to the app is `other` followed by
            # one ordinary text message listing the selections.
            multi_labels_id = "stock-linked-clarify-multi-labels"
            multi_labels_session = clarify_session + ":multi-labels"
            prompt_sessions.append(multi_labels_session)
            multi_labels_entry = clarify_gateway.register(
                multi_labels_id,
                multi_labels_session,
                "Which ones apply?",
                ["Keep child", "Move child"],
                multi_select=True,
            )
            assert multi_labels_entry.multi_select is True
            assert multi_labels_entry.awaiting_text is False
            multi_labels_waiter = start_owned_clarify_waiter(clarify_gateway, multi_labels_id)
            prompt_waiters.append(multi_labels_waiter)
            projection_cursor = await before_projection_action()
            multi_labels_prompt = await linked_adapter.send_clarify(
                root_id,
                "Which ones apply?",
                ["Keep child", "Move child"],
                multi_labels_id,
                multi_labels_session,
                metadata=prompt_metadata,
            )
            assert multi_labels_prompt.success is True
            multi_labels_event, _ = await wait_projected(
                lambda event: event.get("messageId")
                == multi_labels_prompt.message_id,
                "multi-labels prompt was not projected",
            )
            multi_labels_snapshot = multi_labels_event["metadata"]["prompt"]
            # The documented gap: the relay op is byte-identical to a
            # single-select clarify, so the app cannot learn that several
            # answers are accepted.
            assert multi_labels_snapshot == {
                "version": 1,
                "body": "❓ Which ones apply?",
                "promptId": multi_labels_snapshot["promptId"],
                "kind": "clarify",
                "options": prompt_options,
                "state": "open",
                "ownerEvidence": "matching",
                "selectedOptionId": None,
            }
            assert not any(
                "multi" in str(key).lower() for key in multi_labels_snapshot
            )
            multi_labels_prompt_id = str(multi_labels_snapshot["promptId"])
            multi_labels_status, _, _ = await answer_prompt(
                multi_labels_event,
                multi_labels_prompt_id,
                "other",
            )
            assert multi_labels_status == 202
            await wait_for(
                lambda: multi_labels_entry.awaiting_text,
                message="multi-labels Other did not arm stock awaiting_text",
            )
            assert not multi_labels_waiter.done()
            multi_labels_reply = await send_app_text(
                str(child_id),
                str(uuid.uuid4()),
                "Keep child, Move child",
            )
            # Stand in for the gateway text intercept using the exact entry
            # returned by register above, not the relay projection's promptId.
            assert (
                attempt_stock_clarify_text(
                    clarify_gateway,
                    multi_labels_entry,
                    str(multi_labels_reply.text),
                )
                == clarify_gateway.TEXT_RESOLVED
            )
            assert await asyncio.wait_for(
                multi_labels_waiter,
                timeout=2,
            ) == json.dumps(["Keep child", "Move child"], ensure_ascii=False)

            # A multi_select clarify. Stock knows the flag, the relay op cannot
            # carry it, so the only door left to the app is `other` followed by
            # one ordinary text message listing the selections.
            multi_numbers_id = "stock-linked-clarify-multi-numbers"
            multi_numbers_session = clarify_session + ":multi-numbers"
            prompt_sessions.append(multi_numbers_session)
            multi_numbers_entry = clarify_gateway.register(
                multi_numbers_id,
                multi_numbers_session,
                "Which ones apply?",
                ["Keep child", "Move child"],
                multi_select=True,
            )
            assert multi_numbers_entry.multi_select is True
            assert multi_numbers_entry.awaiting_text is False
            multi_numbers_waiter = start_owned_clarify_waiter(clarify_gateway, multi_numbers_id)
            prompt_waiters.append(multi_numbers_waiter)
            projection_cursor = await before_projection_action()
            multi_numbers_prompt = await linked_adapter.send_clarify(
                root_id,
                "Which ones apply?",
                ["Keep child", "Move child"],
                multi_numbers_id,
                multi_numbers_session,
                metadata=prompt_metadata,
            )
            assert multi_numbers_prompt.success is True
            multi_numbers_event, _ = await wait_projected(
                lambda event: event.get("messageId")
                == multi_numbers_prompt.message_id,
                "multi-numbers prompt was not projected",
            )
            multi_numbers_snapshot = multi_numbers_event["metadata"]["prompt"]
            # The documented gap: the relay op is byte-identical to a
            # single-select clarify, so the app cannot learn that several
            # answers are accepted.
            assert multi_numbers_snapshot == {
                "version": 1,
                "body": "❓ Which ones apply?",
                "promptId": multi_numbers_snapshot["promptId"],
                "kind": "clarify",
                "options": prompt_options,
                "state": "open",
                "ownerEvidence": "matching",
                "selectedOptionId": None,
            }
            assert not any(
                "multi" in str(key).lower() for key in multi_numbers_snapshot
            )
            multi_numbers_prompt_id = str(multi_numbers_snapshot["promptId"])
            multi_numbers_status, _, _ = await answer_prompt(
                multi_numbers_event,
                multi_numbers_prompt_id,
                "other",
            )
            assert multi_numbers_status == 202
            await wait_for(
                lambda: multi_numbers_entry.awaiting_text,
                message="multi-numbers Other did not arm stock awaiting_text",
            )
            # The reviewed release decides, not the entry: a silent change back
            # would otherwise pass while a person's typed answer changes meaning.
            if EXPECTED_HERMES_COMMIT in CLARIFY_LITERAL_NUMBERS:
                assert multi_numbers_entry.literal_text is True
                expected_numbers = "1, 2"
            else:
                expected_numbers = json.dumps(["Keep child", "Move child"], ensure_ascii=False)
            assert not multi_numbers_waiter.done()
            multi_numbers_reply = await send_app_text(
                str(child_id),
                str(uuid.uuid4()),
                "1, 2",
            )
            # Stand in for the gateway text intercept using the exact entry
            # returned by register above, not the relay projection's promptId.
            assert (
                attempt_stock_clarify_text(
                    clarify_gateway,
                    multi_numbers_entry,
                    str(multi_numbers_reply.text),
                )
                == clarify_gateway.TEXT_RESOLVED
            )
            assert await asyncio.wait_for(
                multi_numbers_waiter,
                timeout=2,
            ) == expected_numbers

            # Exercise the real stock approval sender and registry as well as
            # clarify. The handler records a fixed choice; it runs no command.
            approval_session = f"{clarify_session}:slash-confirm"
            slash_sessions.append(approval_session)
            approval_id = "stock-linked-confirm"
            approval_choices: list[str] = []

            async def record_approval(choice: str) -> None:
                approval_choices.append(choice)

            slash_confirm_gateway.register(approval_session, approval_id, "stock-fixture", record_approval)
            projection_cursor = await before_projection_action()
            approval_result = await linked_adapter.send_slash_confirm(
                root_id, "Confirm fixture", "Safe fixture choice", approval_session,
                approval_id, metadata=prompt_metadata)
            assert approval_result.success is True
            approval_event, _ = await wait_projected(
                lambda event: event.get("messageId") == approval_result.message_id,
                "stock approval card was not projected")
            approval_snapshot = approval_event["metadata"]["prompt"]
            assert approval_snapshot["kind"] == "approval"
            assert approval_snapshot["options"] == [
                {"id": "once", "label": "Approve Once", "style": "primary"},
                {"id": "always", "label": "Always Approve"},
                {"id": "cancel", "label": "Cancel", "style": "danger"},
            ]
            projection_cursor = await before_projection_action()
            approval_status, approval_answer, _ = await answer_prompt(
                approval_event, str(approval_snapshot["promptId"]), "once")
            assert approval_status == 202 and approval_answer["state"] == "submitted"
            await wait_for(lambda: approval_choices == ["once"],
                           message="stock approval registry did not consume the choice")
            assert slash_confirm_gateway.get_pending(approval_session) is None

            # The last child prompt's relay ACK fences earlier queue replies.
            # Stock's visible lifecycle sends run in separate tasks; join those
            # originals too. Reading only this tail avoids decrypting the full
            # registration history repeatedly. The ACK step has its own 4 s
            # bound; the send tasks and the last read share one 15 s bound.
            settled_prompt, before_stop_page = await wait_stock_prompt_ack(
                lambda remaining, cursor: asyncio.to_thread(
                    request_json, base_url, event_path(cursor),
                    bearer=STOCK_BEARER, timeout_seconds=min(15, remaining),
                ),
                str(approval_event["messageId"]),
                after_cursor=projection_cursor,
                lifecycle_tasks=lambda: linked_adapter._lifecycle_ack_tasks,
            )
            stop_cursor = int(settled_prompt["sequence"])
            stop_action_id = str(uuid.uuid4())
            stop_status, stop_result = await app_action(
                {
                    "type": "stop_run",
                    "channelId": str(child_id),
                    "clientActionId": stop_action_id,
                }
            )
            assert stop_status == 202
            assert stop_result == {
                "protocolVersion": 3,
                "type": "stop_requested",
                "gatewayId": gateway_id,
                "channelId": root_id,
                "conversationId": str(child_id),
                "clientActionId": stop_action_id,
                "state": "requested",
            }
            await wait_for(
                lambda: any(
                    str(getattr(event, "text", "")) == "/stop"
                    for event in ordinary_events
                ),
                message="typed Stop was not delivered to the stock handler",
            )
            stop_event = next(
                event
                for event in ordinary_events
                if str(getattr(event, "text", "")) == "/stop"
            )
            assert str(stop_event.message_type.value) == "command"
            assert source_identity(stop_event) == child_identity
            repeat_stop_status, repeat_stop = await app_action(
                {
                    "type": "stop_run",
                    "channelId": str(child_id),
                    "clientActionId": stop_action_id,
                }
            )
            assert repeat_stop_status == 202
            assert repeat_stop == stop_result
            await asyncio.sleep(0.05)
            after_stop_page = await asyncio.to_thread(
                request_json,
                base_url,
                event_path(stop_cursor),
                bearer=STOCK_BEARER,
            )
            assert after_stop_page == before_stop_page

            archive_status, archived_root = await patch_channel(
                root_id,
                {"archived": True},
            )
            assert archive_status == 200
            assert archived_root["archived"] is True
            archived_rows = {
                str(row["conversationId"]): row for row in (await topology())["conversations"]
            }
            assert all(archived_rows[identity]["lifecycle"] == "active" for identity in (root_id,str(child_id),str(sibling_id)))
            # Archive is device-local in v3; this older transport archive only blocks admission.
            retained_history = await asyncio.to_thread(
                request_json,
                base_url,
                event_path(registration_floor),
                bearer=STOCK_BEARER,
            )
            assert any(
                event.get("messageId") == child_reply.message_id
                and event.get("conversationId") == child_id
                for event in retained_history["events"]
            )
            archived_send_status, archived_send = await app_action(
                {
                    "type": "send_text",
                    "channelId": str(child_id),
                    "clientMessageId": str(uuid.uuid5(uuid.NAMESPACE_URL, "archived-child-rejected")),
                    "text": "must reject archived family work",
                }
            )
            assert archived_send_status == 409
            assert archived_send == {"error": "channel_archived"}
            active_event = await send_app_text(
                active_root_id,
                str(uuid.uuid5(uuid.NAMESPACE_URL, "independent-root-continues")),
                "independent root keeps working",
            )
            assert source_identity(active_event)[0:3] == (
                active_root_id,
                "group",
                None,
            )

            restore_status, restored_root = await patch_channel(
                root_id,
                {"archived": False},
            )
            assert restore_status == 200
            assert restored_root["archived"] is False
            restored_event = await send_app_text(
                str(child_id),
                str(uuid.uuid5(uuid.NAMESPACE_URL, "restored-child-work")),
                "restored child work",
            )
            assert source_identity(restored_event) == child_identity

            parent_delete_status, parent_delete = await delete_channel(root_id)
            assert parent_delete_status == 409
            assert parent_delete == {"error": "channel_has_children"}
            child_delete_status, child_delete = await delete_channel(str(child_id))
            assert child_delete_status == 200
            assert child_delete["lifecycle"] == "deleted"
            stale_create = await linked_transport.replay_outbound_frame(
                child_create_frame
            )
            assert stale_create == {
                "success": False,
                "error": "Action rejected",
            }
            after_stale_rows = {
                str(row["conversationId"]): row for row in (await topology())["conversations"]
            }
            assert after_stale_rows[str(child_id)]["lifecycle"] == "deleted"
            sibling_delete_status, sibling_delete = await delete_channel(
                str(sibling_id)
            )
            assert sibling_delete_status == 200
            assert sibling_delete["lifecycle"] == "deleted"
            final_parent_status, final_parent = await delete_channel(root_id)
            assert final_parent_status == 204
            assert final_parent == {}
            final_rows = {
                str(row["conversationId"]): row for row in (await topology())["conversations"]
            }
            assert final_rows[root_id]["lifecycle"] == "deleted"
            assert active_root_id in final_rows
        except BaseException as error:
            diagnostic = getattr(final_trace, "diagnostic", None)
            if diagnostic is None:
                diagnostic = StockProofDiagnostic("linked_caller")
            diagnostic.failure(error)
            proof_error = error
        finally:
            linked_adapter._start_session_processing = original_admit
            cleanup_actions: list[CleanupAction] = []
            for session_key in slash_sessions:
                cleanup_actions.append(("slash-confirm session",
                    lambda session_key=session_key: slash_confirm_gateway.clear(session_key)))
            for session_key in prompt_sessions:
                cleanup_actions.append(
                    (
                        f"prompt session {session_key}",
                        lambda session_key=session_key: (
                            clarify_gateway.clear_session(session_key)
                        ),
                    )
                )
            for index, waiter in enumerate(prompt_waiters):
                cleanup_actions.append(
                    (
                        f"prompt waiter {index}",
                        lambda waiter=waiter: asyncio.wait_for(
                            waiter,
                            timeout=2,
                        ),
                    )
                )
            if stream_task is not None and not stream_task.done():
                cleanup_actions.extend(
                    [
                        ("stream consumer cancel", stream_task.cancel),
                        (
                            "stream consumer wait",
                            lambda: await_cancelled_task(stream_task),
                        ),
                    ]
                )
            if live_socket is not None:
                cleanup_actions.append(
                    (
                        "linked live socket",
                        lambda live_socket=live_socket: asyncio.wait_for(
                            live_socket.close(),
                            timeout=12,
                        ),
                    )
                )
            cleanup_actions.append(
                (
                    "linked adapter",
                    lambda: asyncio.wait_for(
                        linked_adapter.disconnect(),
                        timeout=8,
                    ),
                )
            )
            await finish_owned_cleanup(proof_error, cleanup_actions)

        return {
            "legacyRootsVerified": legacy_roots_verified,
            "topologyRows": len(topology_rows),
            "promptCases": 5,
            "approvalCases": 1,
            "baseFinalReplies": 4,
            "longBaseFinalReplies": 1,
            "cronBoundaryDeliveries": 2,
            "longRelayAdapterSendEdits": 1,
            "streamFinalEdits": 1,
            "safeRejectedDeliveries": 1,
        }

    async def prove_public_handoff(rich_descriptor: Any) -> dict[str, int]:
        default_seed = await asyncio.to_thread(
            request_json,
            base_url,
            "/__stock/seed",
            method="POST", reconcile=stock_mutation_receipt("POST"),
            payload={},
        )
        default_gateway = await asyncio.to_thread(
            _post_enroll,
            connector_base_url=base_url,
            access_token=STOCK_BEARER,
            enrollment_token=str(default_seed["enrollmentToken"]),
            gateway_id=str(default_seed["gatewayId"]),
        )
        default_gateway_id = str(default_gateway["gatewayId"])
        await wait_stock_setup_admission(base_url, default_gateway_id)
        discovery = await asyncio.to_thread(
            request_json,
            base_url,
            "/v1/relay/protocol?"
            + urllib.parse.urlencode(
                {"maxVersion": 2, "accept": LINKED_CAPABILITY_OFFER}
            ),
            bearer=STOCK_BEARER,
        )
        expected_linked = EXPECTED_DEFAULT_PROFILE == "linked"
        assert ("linked_threads" in discovery["capabilities"]) is expected_linked
        assert discovery["actions"] == [
            "send_text",
            "send_reply",
            "answer_prompt",
            "stop_run",
        ]
        default_root_status, default_root = await asyncio.to_thread(
            request_json_result,
            base_url,
            f"/v1/relay/gateways/{default_gateway_id}/channels",
            method="POST", reconcile=stock_mutation_receipt("POST"),
            payload={"displayName": "Unmodified selected root"},
            bearer=STOCK_BEARER,
        )
        assert default_root_status == 201
        default_transport = ForwardingResultRecorder(
            base_url,
            "relay",
            "",
            gateway_id=default_gateway_id,
            upgrade_secret=str(default_gateway["secret"]),
        )
        default_adapter = RelayAdapter(
            PlatformConfig(enabled=True),
            rich_descriptor,
            default_transport,
        )
        default_device_id = str(uuid.uuid4())
        default_device = await asyncio.to_thread(request_json, base_url,
            f"/v1/relay/gateways/{default_gateway_id}/devices?{rich_query()}", method="POST",
            payload={"deviceId": default_device_id}, bearer=STOCK_BEARER,
            reconcile=stock_mutation_receipt("POST", legacy=reconcile_device_registration(f"/v1/relay/gateways/{default_gateway_id}", default_device_id)))
        default_events: list[Any] = []
        default_reply_sent = asyncio.Event()

        async def default_handler(event: Any) -> None:
            default_events.append(event)
            result = await default_adapter.send(str(event.source.chat_id), "Public stock reply",
                metadata={"user_id": str(event.source.user_id)})
            assert result.success
            default_reply_sent.set()

        default_proof_error: BaseException | None = None
        try:
            default_adapter.set_message_handler(default_handler)
            assert await default_adapter.connect() is True
            assert default_adapter.descriptor.markdown_dialect == "markdown"
            assert default_adapter.descriptor.supports_threads is expected_linked
            assert (
                default_adapter.descriptor.supports_op("thread_create")
                is expected_linked
            )
            default_message_id = "unmodified-selected-source"
            default_action_status, default_action = await asyncio.to_thread(
                stock_app_action,
                base_url,
                f"/v1/relay/gateways/{default_gateway_id}/actions?"
                + rich_query(),
                payload={
                    "type": "send_text",
                    "channelId": str(default_root["channelId"]),
                    "clientMessageId": default_message_id,
                    "text": "observe unmodified selected routing",
                },
            )
            assert default_action_status == 201
            await wait_for(
                lambda: any(
                    str(getattr(event, "message_id", ""))
                    == default_message_id
                    for event in default_events
                ),
                message="unmodified selected source was not delivered",
            )
            selected_event = next(
                event
                for event in default_events
                if str(getattr(event, "message_id", "")) == default_message_id
            )
            assert str(selected_event.source.chat_type) == (
                "group" if expected_linked else "dm"
            )
            assert selected_event.source.thread_id is None
            await asyncio.wait_for(default_reply_sent.wait(), timeout=8)
            await wait_for(lambda: str(default_action["bufferId"]) in default_transport.forwarded_acks,
                message="public stock inbound ack was not sent")
            ack_deadline = asyncio.get_running_loop().time() + 5
            poll = 0
            while True:
                remaining = ack_deadline - asyncio.get_running_loop().time()
                assert remaining > 0, "public stock inbound ack did not drain the queue"
                public_status = await asyncio.to_thread(request_json, base_url,
                    f"/v1/relay/gateways/{default_gateway_id}", bearer=STOCK_BEARER,
                    timeout_seconds=min(15, remaining))
                assert asyncio.get_running_loop().time() < ack_deadline, "public stock ack outside original budget"
                if public_status["queuedMessageCount"] == 0:
                    break
                await asyncio.sleep(min(stock_backoff_seconds(poll), max(0, ack_deadline - asyncio.get_running_loop().time())))
                poll += 1
            public_events = await asyncio.to_thread(request_json, base_url,
                f"/v1/relay/gateways/{default_gateway_id}/events?deviceId={default_device_id}&after=0",
                bearer=STOCK_BEARER)
            assert any(event.get("content") == "Public stock reply" for event in public_events["events"])
            default_reply_sent.clear()
            rich_message_id = "unmodified-rich-profile"
            rich_status, rich_action = await asyncio.to_thread(
                stock_app_action, base_url,
                f"/v1/relay/gateways/{default_gateway_id}/actions?" + rich_query(
                    deviceId=default_device_id, deviceGeneration=str(default_device["deviceGeneration"]),
                    capabilityRevision=0), payload={
                    "type": "send_text", "channelId": str(default_root["channelId"]),
                    "clientMessageId": rich_message_id, "text": "new app rich request"})
            assert rich_status == 201
            await wait_for(lambda: any(str(event.message_id) == rich_message_id for event in default_events),
                message="rich public send was not delivered")
            await asyncio.wait_for(default_reply_sent.wait(), timeout=8)
            await wait_for(lambda: str(rich_action["bufferId"]) in default_transport.forwarded_acks,
                message="rich public send was not acknowledged")
            print("Public stock handoff PASS: legacy and rich HTTP send, real adapter receive, ack and reply")

            # Submit while the real adapter is offline, then rotate the device.
            # A queued caption and its bytes must survive together.
            await asyncio.wait_for(default_adapter.disconnect(), timeout=8)
            qualified = await asyncio.to_thread(request_json, base_url, "/__stock/media-qualification",
                method="POST", reconcile=stock_mutation_receipt("POST"), payload={"gatewayId": default_gateway_id}, bearer=STOCK_BEARER)
            assert qualified == {"qualified": True}
            media_offer = RICH_CAPABILITY_OFFER + ",private_media"
            profile_query = urllib.parse.urlencode({"protocolVersion": 2, "accept": media_offer})
            profile = await asyncio.to_thread(request_json, base_url,
                f"/v1/relay/gateways/{default_gateway_id}/devices/{default_device_id}/capability-profile?{profile_query}",
                method="PUT", payload={"deviceGeneration": default_device["deviceGeneration"],
                    "expectedRevision": 0, "capabilities": ["private_media"]}, bearer=STOCK_BEARER,
                reconcile=stock_mutation_receipt("PUT", legacy=reconcile_capability_profile(
                    f"/v1/relay/gateways/{default_gateway_id}/devices/{default_device_id}/capability-profile?{profile_query}",
                    default_device_id, str(default_device["deviceGeneration"]), 0, ["private_media"])))
            media_query = urllib.parse.urlencode({"protocolVersion": 2, "accept": media_offer,
                "deviceId": default_device_id, "deviceGeneration": default_device["deviceGeneration"],
                "capabilityRevision": profile["capabilityRevision"]})
            media_fixtures = [
                ("stock.bin", "application/octet-stream", bytes([0, 1, 2, 255, 13, 10]), ".bin"),
                ("claude-ascii-test.txt", "text/plain", b"Stock text bytes\n", ".txt"),
                ("stock.pdf", "application/pdf", b"%PDF-1.4\nStock PDF bytes\n%%EOF\n", ".pdf"),
                ("test-čšćžđ-claude.txt", "text/plain", "Stock text: čšćžđ\n".encode("utf-8"), ".txt"),
            ]

            def upload_public_media(filename: str, mime: str, media_bytes: bytes,
                    media_action_id: str, media_message_id: str) -> dict[str, Any]:
                status, uploaded = request_json_result(base_url,
                    f"/v1/relay/gateways/{default_gateway_id}/media?{media_query}",
                    method="POST", reconcile=stock_mutation_receipt("POST"), raw_data=media_bytes, headers={
                        "Authorization": f"Bearer {STOCK_BEARER}", "Content-Type": mime,
                        "Content-Length": str(len(media_bytes)), "X-Media-Filename-Utf8": base64.urlsafe_b64encode(filename.encode("utf-8")).rstrip(b"=").decode(),
                        "X-Media-Action-Id": media_action_id, "X-Client-Message-Id": media_message_id,
                        "X-Hermes-Channel-Id": str(default_root["channelId"]), "X-Media-Kind": "document",
                        "X-Media-Sha256": hashlib.sha256(media_bytes).hexdigest()})
                assert status == 201
                return uploaded

            media_client = RelayMediaClient(base_url, default_gateway_id, str(default_gateway["secret"]))
            expected_media: dict[str, tuple[bytes, str, str, str, str]] = {}
            for index, (filename, mime, media_bytes, suffix) in enumerate(media_fixtures):
                media_message_id = f"public-stock-media-{index}"
                media_action_id = str(uuid.uuid4())
                uploaded = await asyncio.to_thread(upload_public_media,
                    filename, mime, media_bytes, media_action_id, media_message_id)
                media_id = str(uploaded["mediaId"])
                media_url = f"{base_url}/relay/media/{media_id}"
                assert await media_client.download(media_url) is None, "unsubmitted upload leaked to stock"
                media_status, media_action = await asyncio.to_thread(request_json_result, base_url,
                    f"/v1/relay/gateways/{default_gateway_id}/actions?{media_query}", method="POST", reconcile=stock_mutation_receipt("POST"), payload={
                        "type": "send_media", "channelId": str(default_root["channelId"]),
                        "clientMessageId": media_message_id, "mediaActionId": media_action_id,
                        "mediaId": media_id, "mediaKind": "document", "caption": "Stock bytes"}, bearer=STOCK_BEARER)
                assert media_status == 201
                expected_media[media_message_id] = (media_bytes, suffix, media_url, str(media_action["bufferId"]), mime)
            retired_device = await asyncio.to_thread(request_json_result, base_url,
                f"/v1/relay/gateways/{default_gateway_id}/devices/{default_device_id}",
                method="DELETE", bearer=STOCK_BEARER,
                reconcile=stock_mutation_receipt("DELETE", legacy=reconcile_device_delete(f"/v1/relay/gateways/{default_gateway_id}", default_device_id)))
            # Recovery of the next POST may prove presence only because this
            # owned lifecycle was confirmed absent before re-registration.
            assert retired_device == (204, {})
            await asyncio.to_thread(request_json, base_url,
                f"/v1/relay/gateways/{default_gateway_id}/devices", method="POST",
                payload={"deviceId": default_device_id}, bearer=STOCK_BEARER,
                reconcile=stock_mutation_receipt("POST", legacy=reconcile_device_registration(f"/v1/relay/gateways/{default_gateway_id}", default_device_id, state_only=True)))
            # Exact bytes before ack, using the unmodified bearer-only downloader.
            for media_bytes, suffix, media_url, _buffer_id, _mime in expected_media.values():
                before_ack = await media_client.download(media_url)
                assert before_ack is not None, "submitted media refused after device rotation"
                try:
                    assert Path(before_ack).suffix == suffix
                    assert Path(before_ack).read_bytes() == media_bytes
                finally:
                    Path(before_ack).unlink()

            media_reply_sent = asyncio.Event()
            received_media: set[str] = set()

            async def media_handler(event: Any) -> None:
                # Stock batches attachments that arrive back to back into one
                # event, so match each localized file by its exact bytes.
                paths = list(event.media_urls)
                assert paths, "real stock adapter lost the attachment"
                try:
                    assert len(event.media_types) == len(paths)
                    for index, path in enumerate(paths):
                        data = Path(path).read_bytes()
                        matches = [message_id for message_id, (media_bytes, _suffix, _url, _buffer, _mime)
                            in expected_media.items() if media_bytes == data and message_id not in received_media]
                        assert matches, "real stock adapter delivered unexpected attachment bytes"
                        assert Path(path).suffix == expected_media[matches[0]][1]
                        assert event.media_types[index] == expected_media[matches[0]][4]
                        received_media.add(matches[0])
                finally:
                    for path in paths:
                        Path(path).unlink(missing_ok=True)
                result = await default_adapter.send(str(event.source.chat_id), "Public stock media reply",
                    metadata={"user_id": str(event.source.user_id)})
                assert result.success
                if received_media == expected_media.keys():
                    media_reply_sent.set()

            # Stock shutdown retires a transport permanently. Reconnect with a
            # fresh stock adapter, as the real gateway restart path does.
            default_transport = ForwardingResultRecorder(base_url, "relay", "",
                gateway_id=default_gateway_id, upgrade_secret=str(default_gateway["secret"]))
            default_adapter = RelayAdapter(PlatformConfig(enabled=True), rich_descriptor, default_transport)
            default_adapter._media_client = media_client
            default_adapter.set_message_handler(media_handler)
            assert await default_adapter.connect() is True
            await asyncio.wait_for(media_reply_sent.wait(), timeout=20)
            await wait_for(lambda: all(item[3] in default_transport.forwarded_acks
                for item in expected_media.values()), message="stock media ack was not sent")
            deadline = asyncio.get_running_loop().time() + 5
            poll = 0
            while True:
                remaining = deadline - asyncio.get_running_loop().time()
                assert remaining > 0, "stock media ack did not drain queue"
                status = await asyncio.to_thread(request_json, base_url,
                    f"/v1/relay/gateways/{default_gateway_id}", bearer=STOCK_BEARER,
                    timeout_seconds=min(15, remaining))
                assert asyncio.get_running_loop().time() < deadline, "stock media ack outside original budget"
                if status["queuedMessageCount"] == 0:
                    break
                await asyncio.sleep(min(stock_backoff_seconds(poll), max(0, deadline - asyncio.get_running_loop().time())))
                poll += 1
            for media_bytes, suffix, media_url, _buffer_id, _mime in expected_media.values():
                after_ack = await media_client.download(media_url)
                assert after_ack is not None
                try:
                    assert Path(after_ack).suffix == suffix
                    assert Path(after_ack).read_bytes() == media_bytes
                finally:
                    Path(after_ack).unlink()
            public_events = await asyncio.to_thread(request_json, base_url,
                f"/v1/relay/gateways/{default_gateway_id}/events?deviceId={default_device_id}&after=0",
                bearer=STOCK_BEARER)
            assert any(event.get("content") == "Public stock media reply" for event in public_events["events"])
            print("Public stock media PASS: public upload/send_media, bin/txt/pdf/UTF-8 txt suffixes, exact bytes and MIME in real stock handler, device rotation, ack and reply")
        except BaseException as error:
            default_proof_error = error
        finally:
            await finish_owned_cleanup(
                default_proof_error,
                [
                    (
                        "default adapter",
                        lambda: asyncio.wait_for(
                            default_adapter.disconnect(),
                            timeout=8,
                        ),
                    )
                ],
            )

        return {
            "defaultLinked": int(expected_linked),
            "publicTextShapes": 2,
            "publicMediaCases": 1,
        }

    seed = await asyncio.to_thread(
        request_json,
        base_url,
        "/__stock/seed",
        method="POST", reconcile=stock_mutation_receipt("POST"),
        payload={},
    )
    gateway_id = str(seed["gatewayId"])
    assert gateway_id.startswith(GATEWAY_PREFIX)

    enrolled = await asyncio.to_thread(
        _post_enroll,
        connector_base_url=base_url,
        access_token="stock-hermes-test-identity",
        enrollment_token=str(seed["enrollmentToken"]),
        gateway_id=gateway_id,
    )
    gateway_id = str(enrolled["gatewayId"])
    assert gateway_id.startswith("gw-")

    selected_rich_status, selected_rich = await asyncio.to_thread(
        request_json_result,
        base_url,
        "/__stock/profile",
        method="POST", reconcile=stock_mutation_receipt("POST"),
        payload={"gatewayId": gateway_id, "profile": "rich"},
        bearer=STOCK_BEARER,
    )
    assert selected_rich_status == 200, selected_rich
    assert selected_rich == {"gatewayId": gateway_id, "profile": "rich"}

    # Establish the device-registration floor before the preserved baseline.
    # The short-lived device is created and removed through the real app routes;
    # this ensures the later rich device never acquires pre-registration history.
    floor_device_id = str(uuid.uuid4())
    floor_device_root = f"/v1/relay/gateways/{gateway_id}/devices"
    floor_status, _ = await asyncio.to_thread(
        request_json_result,
        base_url,
        floor_device_root,
        method="POST",
        payload={"deviceId": floor_device_id},
        reconcile=stock_mutation_receipt("POST", legacy=reconcile_device_registration(f"/v1/relay/gateways/{gateway_id}", floor_device_id, state_only=True)),
        bearer=STOCK_BEARER,
    )
    assert floor_status == 201
    floor_delete_status, floor_delete = await asyncio.to_thread(
        request_json_result,
        base_url,
        f"{floor_device_root}/{floor_device_id}",
        method="DELETE", reconcile=stock_mutation_receipt("DELETE"),
        bearer=STOCK_BEARER,
    )
    assert floor_delete_status == 204
    assert floor_delete == {}

    channels: list[dict[str, Any]] = []
    for display_name in ("General", "Accountant", "News"):
        channel = await asyncio.to_thread(
            request_json,
            base_url,
            "/__stock/channel",
            method="POST", reconcile=stock_mutation_receipt("POST"),
            payload={"gatewayId": gateway_id, "displayName": display_name},
        )
        channels.append(channel)
    channel_ids = [str(channel["channelId"]) for channel in channels]
    assert len(set(channel_ids)) == 3

    if cohort in {"linked", "public"}:
        bootstrap = ForwardingResultRecorder(
            base_url, "relay", "", gateway_id=gateway_id,
            upgrade_secret=str(enrolled["secret"]),
        )
        bootstrap_error = None
        try:
            if not await bootstrap.connect():
                raise AssertionError("stock_cohort_bootstrap_connect_failed")
            bootstrap_descriptor = await bootstrap.handshake()
            if cohort == "linked":
                result = await prove_linked_controls(enrolled, channel_ids, bootstrap, bootstrap_descriptor)
            else:
                result = await prove_public_handoff(bootstrap_descriptor)
        except BaseException as error:
            bootstrap_error = error
        finally:
            await finish_owned_cleanup(bootstrap_error, [
                ("cohort bootstrap", lambda: asyncio.wait_for(bootstrap.disconnect(), timeout=8)),
            ])
        verify_stock_checkout(source)
        stock_cohort_complete(cohort, result)
        return

    first_arrived = asyncio.Event()
    release_first = asyncio.Event()
    initial_drained = asyncio.Event()
    reconnect_arrived = asyncio.Event()
    hold_reconnect = asyncio.Event()
    received: list[tuple[str, str]] = []

    async def on_inbound(event: Any) -> None:
        item = (str(event.text), str(event.source.chat_id))
        received.append(item)
        if item[0] == "unacked reconnect message":
            reconnect_arrived.set()
            await hold_reconnect.wait()
            return
        if len(received) == 1:
            first_arrived.set()
            await release_first.wait()
        elif len(received) == 3:
            initial_drained.set()

    first_transport = ForwardingResultRecorder(
        base_url,
        "relay",
        "",
        gateway_id=str(enrolled["gatewayId"]),
        upgrade_secret=str(enrolled["secret"]),
    )
    first_transport.set_inbound_handler(on_inbound)
    replay_transport: ForwardingResultRecorder | None = None
    rich_socket: Any | None = None
    live_collector: asyncio.Task[None] | None = None
    adapter: Any | None = None
    expanded_proof: dict[str, int] | None = None
    run_error: BaseException | None = None

    try:
        assert await first_transport.connect() is True
        descriptor = await first_transport.handshake()
        assert descriptor.contract_version == 1
        assert descriptor.platform == "relay"
        assert descriptor.max_message_length == 4096
        assert descriptor.supports_op("send")
        baseline_device_id = str(uuid.uuid4())
        baseline_device = await asyncio.to_thread(request_json, base_url,
            f"/v1/relay/gateways/{gateway_id}/devices", method="POST",
            payload={"deviceId": baseline_device_id}, bearer=STOCK_BEARER,
            reconcile=stock_mutation_receipt("POST", legacy=reconcile_device_registration(f"/v1/relay/gateways/{gateway_id}", baseline_device_id, state_only=True)))
        assert received == []

        initial_messages = [
            ("stock-user-1", "first stock message", channel_ids[0]),
            ("stock-user-2", "second stock message", channel_ids[1]),
            ("stock-user-3", "third stock message", channel_ids[2]),
        ]
        for index, (message_id, text, channel_id) in enumerate(initial_messages):
            await asyncio.to_thread(
                request_json,
                base_url,
                f"/v1/relay/gateways/{gateway_id}/messages",
                method="POST", reconcile=stock_mutation_receipt("POST"),
                bearer=STOCK_BEARER,
                payload={
                    "channelId": channel_id,
                    "clientMessageId": message_id,
                    "text": text,
                },
            )
            if index == 0:
                await asyncio.wait_for(first_arrived.wait(), timeout=5)

        try:
            await asyncio.wait_for(initial_drained.wait(), timeout=0.5)
        except TimeoutError:
            pass
        else:
            raise AssertionError("Later inbound arrived before the first was acknowledged")

        release_first.set()
        await asyncio.wait_for(initial_drained.wait(), timeout=5)
        assert received == [
            ("first stock message", channel_ids[0]),
            ("second stock message", channel_ids[1]),
            ("third stock message", channel_ids[2]),
        ]

        await asyncio.to_thread(
            request_json,
            base_url,
            "/__stock/inbound",
            method="POST", reconcile=stock_mutation_receipt("POST"),
            payload={
                "channelId": channel_ids[1],
                "clientMessageId": "stock-user-reconnect",
                "text": "unacked reconnect message",
                "gatewayId": gateway_id,
            },
        )
        await asyncio.wait_for(reconnect_arrived.wait(), timeout=5)
        await asyncio.wait_for(first_transport.disconnect(), timeout=8)

        replayed: list[tuple[str, str]] = []
        replay_arrived = asyncio.Event()

        async def on_replay(event: Any) -> None:
            replayed.append((str(event.text), str(event.source.chat_id)))
            replay_arrived.set()

        replay_transport = ForwardingResultRecorder(
            base_url,
            "relay",
            "",
            gateway_id=str(enrolled["gatewayId"]),
            upgrade_secret=str(enrolled["secret"]),
        )
        replay_transport.set_inbound_handler(on_replay)
        assert await replay_transport.connect() is True
        replay_descriptor = await replay_transport.handshake()
        assert replay_transport.forwarded_hellos
        assert replay_descriptor.contract_version == 1
        assert replay_descriptor.markdown_dialect == "markdown"
        assert replay_descriptor.supports_op("react")
        await asyncio.wait_for(replay_arrived.wait(), timeout=5)
        assert replayed == [("unacked reconnect message", channel_ids[1])]

        outbound = await replay_transport.send_outbound(
            {
                "op": "send",
                "chat_id": channel_ids[2],
                "content": "stock Hermes response",
                "reply_to": None,
                "metadata": {},
            }
        )
        assert outbound.get("success") is True
        assert outbound.get("message_id")

        events = await asyncio.to_thread(
            request_json,
            base_url,
            "/__stock/events?"
            + urllib.parse.urlencode({"gatewayId": gateway_id}),
        )
        event_list = events.get("events")
        assert isinstance(event_list, list)
        event_channels = {
            (event.get("content"), event.get("channelId"))
            for event in event_list
            if isinstance(event, dict)
        }
        assert {
            ("first stock message", channel_ids[0]),
            ("second stock message", channel_ids[1]),
            ("third stock message", channel_ids[2]),
            ("unacked reconnect message", channel_ids[1]),
            ("stock Hermes response", channel_ids[2]),
        }.issubset(event_channels)

        # Retire the original baseline recipient through the public API before
        # the later rich registration floor. Its unacked app cursor must not
        # keep the rich final-ACK reply targets alive.
        baseline_retired, baseline_retirement = await asyncio.to_thread(
            request_json_result, base_url,
            f"/v1/relay/gateways/{gateway_id}/devices/{baseline_device_id}",
            method="DELETE", bearer=STOCK_BEARER,
            reconcile=stock_mutation_receipt("DELETE", legacy=reconcile_device_delete(f"/v1/relay/gateways/{gateway_id}", baseline_device_id)),
        )
        assert (baseline_retired, baseline_retirement) == (204, {})

        # The only synthetic boundary below is the exact stock bearer accepted by
        # stock-harness.ts. Registration, capability CAS, live proof forwarding,
        # rich actions, event projection, retention, and ACK all use real routes.
        device_id = str(uuid.uuid4())
        device_root = f"/v1/relay/gateways/{gateway_id}/devices"
        registration_status, registration = await asyncio.to_thread(
            request_json_result,
            base_url,
            f"{device_root}?{rich_query()}",
            method="POST",
            payload={"deviceId": device_id},
            reconcile=stock_mutation_receipt("POST", legacy=reconcile_device_registration(f"/v1/relay/gateways/{gateway_id}", device_id)),
            bearer=STOCK_BEARER,
        )
        assert registration_status == 201
        device_generation = str(registration["deviceGeneration"])
        profile_root = f"{device_root}/{device_id}/capability-profile"
        profile_status, profile = await asyncio.to_thread(
            request_json_result,
            base_url,
            f"{profile_root}?{rich_query()}",
            method="PUT",
            payload={
                "deviceGeneration": device_generation,
                "expectedRevision": 0,
                "capabilities": RICH_OPTIONAL_CAPABILITIES,
            },
            bearer=STOCK_BEARER,
            reconcile=stock_mutation_receipt("PUT", legacy=reconcile_capability_profile(f"{profile_root}?{rich_query()}",
                device_id, device_generation, 0, RICH_OPTIONAL_CAPABILITIES)),
        )
        assert profile_status == 200
        assert profile["capabilityRevision"] == 1
        assert profile["capabilities"] == RICH_OPTIONAL_CAPABILITIES
        capability_revision = int(profile["capabilityRevision"])
        read_profile = await asyncio.to_thread(
            request_json,
            base_url,
            f"{profile_root}?{rich_query(deviceGeneration=device_generation)}",
            bearer=STOCK_BEARER,
        )
        assert read_profile == {
            "protocolVersion": 2,
            "deviceId": device_id,
            "deviceGeneration": device_generation,
            "capabilityRevision": capability_revision,
            "capabilities": RICH_OPTIONAL_CAPABILITIES,
        }

        event_root = f"/v1/relay/gateways/{gateway_id}/events"

        def event_path(after: int) -> str:
            return f"{event_root}?{rich_query(deviceId=device_id, deviceGeneration=device_generation, capabilityRevision=capability_revision, after=after, limit=100)}"

        registration_floor = 0
        for _ in range(10):
            registration_page = await asyncio.to_thread(
                request_json,
                base_url,
                event_path(registration_floor),
                bearer=STOCK_BEARER,
            )
            page_kind = registration_page["kind"]
            page_events = registration_page["events"]
            assert page_kind in {"events", "empty", "gap"}
            assert isinstance(page_events, list)
            assert page_kind != "events"
            assert page_events == []
            next_cursor = int(registration_page["nextCursor"])
            if page_kind == "empty":
                assert next_cursor == registration_floor
                break
            assert next_cursor > registration_floor
            registration_floor = next_cursor
            await asyncio.sleep(.25)
        else:
            raise AssertionError("registration cursor did not reach its floor")

        live_path = (
            f"/v1/relay/gateways/{gateway_id}/live?"
            + rich_query(
                deviceId=device_id,
                deviceGeneration=device_generation,
                capabilityRevision=capability_revision,
            )
        )
        parsed_base = urllib.parse.urlsplit(base_url)
        live_url = urllib.parse.urlunsplit(
            (
                "wss" if parsed_base.scheme == "https" else "ws",
                parsed_base.netloc,
                live_path,
                "",
                "",
            )
        )
        rich_socket = await connect_websocket(
            live_url,
            additional_headers={"Authorization": f"Bearer {STOCK_BEARER}"},
        )
        reset = json.loads(await asyncio.wait_for(rich_socket.recv(), timeout=5))
        assert reset == {
            "type": "live",
            "event": {"version": 1, "type": "transient_status_reset"},
        }
        live_frames: list[dict[str, Any]] = []

        async def collect_live() -> None:
            async for raw_frame in rich_socket:
                frame = json.loads(raw_frame)
                assert isinstance(frame, dict)
                live_frames.append(frame)

        live_collector = asyncio.create_task(collect_live())
        parsed_inbound: list[Any] = []

        async def record_inbound(event: Any) -> None:
            parsed_inbound.append(event)

        replay_transport.set_inbound_handler(record_inbound)
        adapter = RelayAdapter(
            PlatformConfig(enabled=True),
            replay_descriptor,
            replay_transport,
        )

        sent = await adapter.send(channel_ids[0], "part 0")
        assert sent.success is True
        assert sent.message_id
        hermes_message_id = str(sent.message_id)

        owner_message_id = "stock-rich-owner-target"
        owner_status, _ = await asyncio.to_thread(
            request_json_result,
            base_url,
            f"/v1/relay/gateways/{gateway_id}/messages",
            method="POST", reconcile=stock_mutation_receipt("POST"),
            payload={
                "channelId": channel_ids[0],
                "clientMessageId": owner_message_id,
                "text": "Owner target for stock reply",
            },
            bearer=STOCK_BEARER,
        )
        assert owner_status == 201

        action_root = f"/v1/relay/gateways/{gateway_id}/actions"
        action_path = f"{action_root}?{rich_query(deviceId=device_id, deviceGeneration=device_generation, capabilityRevision=capability_revision)}"
        reply_cases = [
            (
                "stock-reply-to-hermes",
                hermes_message_id,
                "reply to Hermes target",
            ),
            (
                "stock-reply-to-owner",
                owner_message_id,
                "reply to Owner target",
            ),
        ]
        for client_message_id, target_message_id, text in reply_cases:
            reply_status, reply = await asyncio.to_thread(
                request_json_result,
                base_url,
                action_path,
                method="POST", reconcile=stock_mutation_receipt("POST"),
                payload={
                    "type": "send_reply",
                    "channelId": channel_ids[0],
                    "clientMessageId": client_message_id,
                    "replyToMessageId": target_message_id,
                    "text": text,
                },
                bearer=STOCK_BEARER,
            )
            assert reply_status == 201
            assert reply["type"] == "message_accepted"

        await wait_for(
            lambda: any(
                getattr(event, "message_id", None) == "stock-reply-to-owner"
                for event in parsed_inbound
            ),
            message="stock adapter did not parse both rich replies",
        )
        parsed_replies = {
            str(event.message_id): event
            for event in parsed_inbound
            if getattr(event, "message_id", None) in {
                "stock-reply-to-hermes",
                "stock-reply-to-owner",
            }
        }
        hermes_reply = parsed_replies["stock-reply-to-hermes"]
        assert hermes_reply.reply_to_author_name == "Hermes"
        assert hermes_reply.reply_to_is_own_message is True
        owner_reply = parsed_replies["stock-reply-to-owner"]
        assert owner_reply.reply_to_author_name == "Owner"
        assert owner_reply.reply_to_is_own_message is False

        first_edit = await adapter.edit_message(
            channel_ids[0], hermes_message_id, "part 1"
        )
        second_edit = await adapter.edit_message(
            channel_ids[0], hermes_message_id, "part 1 + part 2"
        )
        assert first_edit.success is True and first_edit.message_id == hermes_message_id
        assert second_edit.success is True and second_edit.message_id == hermes_message_id

        assert await adapter._react(
            channel_ids[0], hermes_message_id, "✅"
        ) is True
        reaction_action, reaction_result = replay_transport.results[-1]
        assert reaction_action["op"] == "react"
        assert reaction_result == {"success": True}
        assert "message_id" not in reaction_result
        assert await adapter._react(
            channel_ids[0], hermes_message_id, "✅"
        ) is True
        _, duplicate_reaction_result = replay_transport.results[-1]
        assert duplicate_reaction_result == {"success": True}

        before_typing = int(time.time() * 1000)
        await adapter.send_typing(channel_ids[0])
        await wait_for(
            lambda: any(
                frame.get("event", {}).get("status") == "typing"
                for frame in live_frames
            ),
            message="stock typing event was not delivered",
        )
        typing = next(
            frame
            for frame in live_frames
            if frame.get("event", {}).get("status") == "typing"
        )
        typing_expiry = int(typing["event"]["expiresAt"])
        assert before_typing + 6000 <= typing_expiry <= int(time.time() * 1000) + 6000

        private_phrase = "PRIVATE STOCK WORKING PHRASE MUST NOT ESCAPE"
        adapter.set_status_text(channel_ids[0], private_phrase)
        await adapter.send_typing(channel_ids[0])
        await wait_for(
            lambda: any(
                frame.get("event", {}).get("status") == "working"
                for frame in live_frames
            ),
            message="stock working event was not delivered",
        )
        working = next(
            frame
            for frame in reversed(live_frames)
            if frame.get("event", {}).get("status") == "working"
        )
        assert private_phrase not in json.dumps(working)
        adapter.set_status_text(channel_ids[0], None)
        typing_count = sum(
            frame.get("event", {}).get("status") == "typing"
            for frame in live_frames
        )
        await adapter.send_typing(channel_ids[0])
        await wait_for(
            lambda: sum(
                frame.get("event", {}).get("status") == "typing"
                for frame in live_frames
            )
            > typing_count,
            message="typing did not resume after local status clear",
        )

        first_page = await asyncio.to_thread(
            request_json,
            base_url,
            event_path(registration_floor),
            bearer=STOCK_BEARER,
        )
        repeated_page = await asyncio.to_thread(
            request_json,
            base_url,
            event_path(registration_floor),
            bearer=STOCK_BEARER,
        )
        assert first_page == repeated_page
        assert first_page["kind"] == "events"
        rich_events = first_page["events"]
        assert isinstance(rich_events, list)
        assert [event["sequence"] for event in rich_events] == sorted(
            event["sequence"] for event in rich_events
        )
        assert len({event["eventId"] for event in rich_events}) == len(rich_events)
        hermes_events = [
            event for event in rich_events if event["messageId"] == hermes_message_id
        ]
        assert hermes_events[0]["direction"] == "hermes_to_app"
        assert hermes_events[0]["metadata"]["textFormat"] == "markdown"
        assert [
            event["content"]
            for event in hermes_events
            if event["type"] == "message_edited"
        ][:2] == ["part 1", "part 1 + part 2"]
        reaction_events = [
            event
            for event in hermes_events
            if event["metadata"].get("reactions")
        ]
        assert len(reaction_events) == 1
        assert reaction_events[0]["metadata"]["reactions"] == [
            {"actor": "hermes", "emoji": "✅"}
        ]
        projected_replies = {
            event["messageId"]: event
            for event in rich_events
            if event["messageId"] in {
                "stock-reply-to-hermes",
                "stock-reply-to-owner",
            }
        }
        assert projected_replies["stock-reply-to-hermes"]["metadata"] == {
            "version": 2,
            "contentKind": "text",
            "textFormat": "plain",
            "replyToMessageId": hermes_message_id,
            "reactions": [],
        }
        assert projected_replies["stock-reply-to-owner"]["metadata"] == {
            "version": 2,
            "contentKind": "text",
            "textFormat": "plain",
            "replyToMessageId": owner_message_id,
            "reactions": [],
        }
        assert private_phrase not in json.dumps(first_page)

        delay_seconds = max(0.0, (typing_expiry - int(time.time() * 1000)) / 1000)
        await asyncio.sleep(delay_seconds + 0.05)
        assert int(time.time() * 1000) > typing_expiry

        live_collector.cancel()
        await await_cancelled_task(live_collector)
        live_collector = None
        await asyncio.wait_for(rich_socket.close(), timeout=12)
        rich_socket = await connect_websocket(
            live_url,
            additional_headers={"Authorization": f"Bearer {STOCK_BEARER}"},
        )
        reconnect_reset = json.loads(
            await asyncio.wait_for(rich_socket.recv(), timeout=5)
        )
        assert reconnect_reset == reset

        last_owned_cursor = int(first_page["nextCursor"])
        ack_status, acknowledged = await asyncio.to_thread(
            request_json_result,
            base_url,
            f"{device_root}/{device_id}/ack?{rich_query(deviceGeneration=device_generation)}",
            method="POST", reconcile=stock_mutation_receipt("POST"),
            payload={"throughCursor": last_owned_cursor},
            bearer=STOCK_BEARER,
        )
        assert ack_status == 200
        assert acknowledged["throughCursor"] == last_owned_cursor
        empty_page = await asyncio.to_thread(
            request_json,
            base_url,
            event_path(last_owned_cursor),
            bearer=STOCK_BEARER,
        )
        assert empty_page["kind"] == "empty"
        assert empty_page["events"] == []

        for client_message_id, target_message_id in [
            ("stock-post-ack-hermes", hermes_message_id),
            ("stock-post-ack-owner", owner_message_id),
        ]:
            unavailable_status, unavailable = await asyncio.to_thread(
                request_json_result,
                base_url,
                action_path,
                method="POST", reconcile=stock_mutation_receipt("POST"),
                payload={
                    "type": "send_reply",
                    "channelId": channel_ids[0],
                    "clientMessageId": client_message_id,
                    "replyToMessageId": target_message_id,
                    "text": "must fail after final ACK",
                },
                bearer=STOCK_BEARER,
            )
            assert unavailable_status == 409
            assert unavailable == {"error": "reply_target_unavailable"}
        assert await adapter._react(
            channel_ids[0], hermes_message_id, "🔥"
        ) is False
        post_ack_page = await asyncio.to_thread(
            request_json,
            base_url,
            event_path(last_owned_cursor),
            bearer=STOCK_BEARER,
        )
        assert post_ack_page == empty_page
        if cohort == "all":
            expanded_proof = await prove_linked_controls(
                enrolled,
                channel_ids,
                replay_transport,
                replay_descriptor,
            )
            expanded_proof.update(await prove_public_handoff(replay_descriptor))
    except BaseException as error:
        run_error = error
    finally:
        cleanup_actions: list[CleanupAction] = [
            ("release first inbound", release_first.set),
            ("release reconnect inbound", hold_reconnect.set),
        ]
        if adapter is not None:
            cleanup_actions.append(
                (
                    "rich adapter status",
                    lambda: adapter.set_status_text(channel_ids[0], None),
                )
            )
        if live_collector is not None:
            cleanup_actions.extend(
                [
                    ("rich live collector cancel", live_collector.cancel),
                    (
                        "rich live collector wait",
                        lambda live_collector=live_collector: (
                            await_cancelled_task(live_collector)
                        ),
                    ),
                ]
            )
        if rich_socket is not None:
            cleanup_actions.append(
                (
                    "rich live socket",
                    lambda rich_socket=rich_socket: asyncio.wait_for(
                        rich_socket.close(),
                        timeout=12,
                    ),
                )
            )
        cleanup_actions.append(
            (
                "initial rich transport",
                lambda: asyncio.wait_for(
                    first_transport.disconnect(),
                    timeout=8,
                ),
            )
        )
        if replay_transport is not None:
            cleanup_actions.append(
                (
                    "replay rich transport",
                    lambda replay_transport=replay_transport: asyncio.wait_for(
                        replay_transport.disconnect(),
                        timeout=8,
                    ),
                )
            )
        await finish_owned_cleanup(run_error, cleanup_actions)

    verify_stock_checkout(source)
    if cohort == "rich":
        stock_cohort_complete(cohort, {})
        return
    assert expanded_proof is not None
    sites = set(range(1, len(stock_mutation_sites()) + 1))
    print(json.dumps({"qualification": "stock_mutation_coverage",
                      "reached": sorted(_stock_reached_sites),
                      "injected": sorted(_stock_injected_sites),
                      "unreached": sorted(sites - _stock_reached_sites)}), flush=True)
    if os.environ.get("UNBOUND_STOCK_LOSS") and not _stock_injected_sites:
        raise AssertionError("stock_loss_target_not_reached")
    print(
        f"PASS: stock Hermes {EXPECTED_HERMES_COMMIT} enrolled, handshook, "
        "isolated three channels, replayed an unacked message, and proved "
        "rich replies, full edits, reactions, private status, expiry, reset, "
        "stable projection, final ACK scrubbing, post-ACK limits, actual linked "
        "topology/routing/rename/reaction, registry prompt consumption, "
        "real Base final sends including a bounded long final and stream "
        "preview/final-edit delivery, real RelayAdapter long send/edit, "
        "real DeliveryRouter cron root/child sends, "
        "safe stock rejection, "
        "delivery-only Stop, archive/restore/delete constraints, public legacy/rich "
        "text, bearer-only private media before/after ACK and device rotation, and "
        f"unmodified default={EXPECTED_DEFAULT_PROFILE}; "
        f"expanded={json.dumps(expanded_proof, sort_keys=True)}"
    )


def stock_cohort_complete(cohort: str, result: dict[str, int]) -> None:
    if os.environ.get("UNBOUND_STOCK_LOSS") and not _stock_injected_sites:
        raise AssertionError("stock_loss_target_not_reached")
    print(json.dumps({"qualification": "stock_cohort_complete", "cohort": cohort,
                      "reached": sorted(_stock_reached_sites),
                      "injected": sorted(_stock_injected_sites), "result": result}), flush=True)
    print(f"PASS: stock Hermes cohort={cohort}", flush=True)


@contextlib.contextmanager
def isolated_stock_home():
    """Own SDK state until the original asyncio runner and executor settle."""
    previous = os.environ.get("HERMES_HOME")
    directory = os.environ.get("TMPDIR") or None
    if directory is not None and Path(directory).name.startswith("unboundchat-hermes-stock."):
        root = Path(directory)
        if root.is_symlink() or root.resolve() != root.absolute() or root.stat().st_uid != os.getuid() or root.stat().st_mode & 0o777 != 0o700:
            raise AssertionError("stock_shell_private_root_invalid")
        # A fresh sibling, not a child removed by stock_cleanup's run_root rm.
        directory = str(root.parent)
    temporary = tempfile.TemporaryDirectory(prefix="unboundchat-stock-home.", dir=directory)
    home = temporary.name
    Path(home).chmod(0o700)
    os.environ["HERMES_HOME"] = home
    try:
        Path(home, "config.yaml").write_text("{}\n")
        yield Path(home)
    finally:
        if previous is None:
            os.environ.pop("HERMES_HOME", None)
        else:
            os.environ["HERMES_HOME"] = previous
        if current_stock_owner is not None and current_stock_owner.unknown:
            temporary._finalizer.detach()
            print(json.dumps({"qualification": "stock_private_home_retained", "reason": "original_task_join_unknown"}), flush=True)
        else:
            temporary.cleanup()


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--base-url", default="http://127.0.0.1:8787")
    parser.add_argument("--hermes-source", required=True, type=Path)
    parser.add_argument("--cohort", choices=("all", "rich", "linked", "public"), default="all")
    args = parser.parse_args()
    selected = run
    # Install the fresh home before either path imports any stock SDK module.
    # asyncio.run joins its original loop/default executor before scope cleanup.
    global current_stock_owner
    owner = StockTaskOwner()
    current_stock_owner = owner
    try:
        with isolated_stock_home():
            asyncio.run(owner.run(selected, args.base_url, args.hermes_source.resolve(), args.cohort))
    finally:
        current_stock_owner = None


if __name__ == "__main__":
    main()
