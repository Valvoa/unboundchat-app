# SPDX-License-Identifier: MIT
"""Serve atomic model requests using own-account Codex reasoning only."""

from __future__ import annotations

import argparse
import fcntl
import json
import math
import signal
from pathlib import Path
import time

from codex_reasoner import MODEL, TRANSPORT_VERSION, ReasonerFailure, private_json, reason


def budget_instructions(entries, *, calls, tokens, remaining_seconds):
    """Describe only committed controller accounting, never task evidence."""
    consumed = 0
    unmeasured = 0
    for entry in entries:
        usage = entry.get("usage")
        if usage is None:
            unmeasured += 1
            continue
        if not isinstance(usage, dict) or any(
                type(usage.get(key)) is not int or usage[key] < 0
                for key in ("input_tokens", "output_tokens")):
            raise ReasonerFailure("invalid_budget_disclosure_usage")
        consumed += usage["input_tokens"] + usage["output_tokens"]
    if not math.isfinite(remaining_seconds):
        raise ReasonerFailure("invalid_budget_disclosure_deadline")
    return (
        "Shared controller budget (snapshot before this MAIN call):\n"
        f"Prior attempted calls used: {len(entries)}; available calls including this call: "
        f"{max(0, calls - len(entries))}; total call cap: {calls}. "
        "MAIN, compression, failed and cancelled attempts recorded by the controller "
        "all consume call slots.\n"
        f"Measured aggregate input plus output tokens used: {consumed}; remaining "
        f"measured-token allowance: {max(0, tokens - consumed)}; total token cap: {tokens}. "
        "Input tokens already include cached input; cached tokens are not counted twice. "
        f"Prior attempts without measured usage: {unmeasured}; no missing usage is invented.\n"
        f"Shared deadline whole seconds remaining at this snapshot: {max(0, math.floor(remaining_seconds))} seconds. "
        "These limits are enforced between calls: an admitted call can overshoot the token "
        "cap, then the next call is refused. This snapshot does not reserve extra calls, "
        "tokens or time and does not change tool permissions."
    )


def serve(directory: Path, *, seconds: float = 1800, calls: int = 24,
          tokens: int = 400_000, per_call_seconds: float = 90,
          request_bytes: int = 180_000, response_bytes: int = 80_000,
          owned_profile=None, disclose_budget: bool = False) -> dict:
    """The token budget stops admission between calls; one turn may overshoot."""
    if seconds <= 0 or calls <= 0 or tokens <= 0 or per_call_seconds <= 0:
        raise ReasonerFailure("invalid_campaign_budget")
    if type(disclose_budget) is not bool:
        raise ReasonerFailure("invalid_budget_disclosure_option")
    if (type(request_bytes) is not int or not 65536 <= request_bytes <= 1048576
            or type(response_bytes) is not int or not 4096 <= response_bytes <= 80000):
        raise ReasonerFailure("invalid_transport_byte_budget")
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    deadline = time.monotonic() + seconds
    ledger_path = directory / "reasoner-ledger.json"
    entries = []
    run_id = None
    transport_version = (TRANSPORT_VERSION if owned_profile is None
                         else owned_profile.transport_version)
    limits = {"seconds": seconds, "model_calls": calls, "tokens": tokens,
              "per_call_seconds": per_call_seconds,
              "request_bytes": request_bytes, "response_bytes": response_bytes}
    def fatal(code):
        private_json(directory / "reasoner-terminal.json", {
            "version": 1, "run_id": run_id, "operation": "reasoner_terminal",
            "payload": {"fatal": True, "failure": code}})
        return {"status": "failed", "failure": code, "calls": len(entries)}
    def persist(path, value):
        from owned_request_protocol import durable_json
        durable_json(path, value)

    def executor_terminal(path):
        try:
            if path.stat().st_size > 65536:
                raise ReasonerFailure("invalid_executor_terminal")
            ended = json.loads(path.read_text())
        except (ValueError, OSError) as error:
            raise ReasonerFailure("invalid_executor_terminal") from error
        if (not isinstance(ended, dict) or ended.get("version") != 1
                or ended.get("operation") != "terminal"
                or not isinstance(ended.get("run_id"), str) or not ended["run_id"]
                or not isinstance(ended.get("payload"), dict)
                or not isinstance(ended["payload"].get("status"), str)
                or not ended["payload"]["status"]):
            raise ReasonerFailure("invalid_executor_terminal")
        if run_id is not None and ended["run_id"] != run_id:
            raise ReasonerFailure("terminal_run_identity_mismatch")
        return ended
    with (directory / "reasoner.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            if ledger_path.exists():
                saved = json.loads(ledger_path.read_text())
                if owned_profile is not None and saved.get("transport") != transport_version:
                    raise ReasonerFailure("resume_transport_mismatch")
                if owned_profile is not None and saved.get("owned_phases") != sorted(owned_profile.phases):
                    raise ReasonerFailure("resume_phase_mismatch")
                if saved.get("limits") != limits:
                    raise ReasonerFailure("resume_budget_mismatch")
                entries = saved["calls"]
                if (entries or owned_profile is not None) and saved.get("transport") != transport_version:
                    raise ReasonerFailure("resume_transport_mismatch")
                run_id = saved.get("run_id")
                if owned_profile is None and any(
                        entry.get("attempt_state") == "executing" for entry in entries):
                    raise ReasonerFailure("unresolved_model_attempt")
                if owned_profile is not None:
                    owned_profile.reconcile(directory, entries, run_id)
                if "deadline_unix" not in saved:
                    raise ReasonerFailure("resume_deadline_missing")
                deadline_unix = saved["deadline_unix"]
                deadline = time.monotonic() + max(0, deadline_unix - time.time())
            else:
                deadline_unix = time.time() + seconds
                persist(ledger_path, {"model": MODEL, "transport": transport_version,
                    "calls": [], "limits": limits,
                    "deadline_unix": deadline_unix,
                    "token_enforcement": "between_calls; one_call_overshoot_possible",
                    **({"owned_phases": sorted(owned_profile.phases)} if owned_profile is not None else {})})
            if owned_profile is not None:
                owned_profile.reconcile(directory, entries, run_id)
            while time.monotonic() < deadline:
                # Only the executor may declare its own terminal status.
                terminal = directory / "terminal.json"
                if terminal.exists():
                    ended = executor_terminal(terminal)
                    executor_status = ended["payload"]["status"]
                    return {"status": "executor_terminal", "model": MODEL,
                            "executor_status": executor_status, "calls": len(entries)}
                consumed = sum(e["usage"]["input_tokens"] + e["usage"]["output_tokens"]
                               for e in entries if "usage" in e)
                pending = sorted(directory.glob("model-*.request.json"))
                request_path = next((p for p in pending if not p.with_name(
                    p.name.replace(".request.json", ".response.json")).exists()
                    and not (owned_profile is not None and
                             owned_profile.is_retired(p, entries))), None)
                if request_path is None:
                    time.sleep(0.05)
                    continue
                if owned_profile is None:
                    raw_request = request_path.read_bytes()
                else:
                    from owned_request_protocol import read_bound
                    raw_request = read_bound(request_path, 36 * 1024 * 1024)
                if owned_profile is not None and len(raw_request) > 36 * 1024 * 1024:
                    raise ReasonerFailure("owned_request_file_bound")
                envelope = json.loads(raw_request)
                if envelope.get("version") != 1 or envelope.get("operation") != "model_request":
                    raise ReasonerFailure("invalid_bridge_envelope")
                proposed_id = envelope.get("run_id")
                sequence = envelope.get("sequence")
                if not isinstance(proposed_id, str) or not proposed_id:
                    raise ReasonerFailure("invalid_bridge_run_identity")
                if run_id is not None and proposed_id != run_id:
                    raise ReasonerFailure("bridge_run_identity_mismatch")
                run_id = proposed_id
                if (type(sequence) is not int or sequence < 1
                        or request_path.name != f"model-{sequence:06d}.request.json"):
                    raise ReasonerFailure("invalid_bridge_sequence")
                if any(entry["sequence"] == sequence for entry in entries):
                    raise ReasonerFailure("committed_receipt_without_response")
                if sequence != len(entries) + 1:
                    raise ReasonerFailure("bridge_sequence_gap")
                payload = envelope.get("payload")
                if not isinstance(payload, dict):
                    raise ReasonerFailure("invalid_bridge_payload")
                owner = (None if owned_profile is None else
                         owned_profile.admit(directory, envelope, raw_request))
                response_path = request_path.with_name(request_path.name.replace(
                    ".request.json", ".response.json"))
                failure = None
                if owner is not None and any(e.get("usage_status") == "unknown_after_retirement" for e in entries):
                    failure = "owned_usage_unknown_after_retirement"
                elif len(entries) >= calls:
                    failure = "model_call_budget_exceeded"
                elif consumed >= tokens:
                    failure = "between_call_token_budget_exceeded"
                disclosure = (
                    {"instructions": budget_instructions(entries, calls=calls, tokens=tokens,
                        remaining_seconds=deadline - time.monotonic())}
                    if disclose_budget and failure is None and
                    payload.get("request_kind") == "main" else {}
                )
                trace = directory / (request_path.stem + "-trace")
                if trace.exists():
                    raise ReasonerFailure("owned_preexisting_request_trace" if owner is not None
                                          else "unresolved_model_attempt")
                if owner is not None:
                    # Reservation is canonical BEFORE any inference side effect.
                    entries.append({"sequence": sequence, "owned_state": "executing",
                                    "request_sha256": owner.digest,
                                    "usage_status": "unknown_until_settlement"})
                    persist(ledger_path, {"model": MODEL, "transport": transport_version,
                        "calls": entries, "run_id": run_id, "limits": limits,
                        "deadline_unix": deadline_unix,
                        "token_enforcement": "between_calls; one_call_overshoot_possible",
                    **({"owned_phases": sorted(owned_profile.phases)} if owned_profile is not None else {})})
                    private_json(trace / "execution.json", {"child_started": False,
                        "direct_child_reaped": False, "owned_pid": None, "returncode": None,
                        "transport": TRANSPORT_VERSION})
                else:
                    # A crash after admission must never authorize quota replay.
                    entries.append({"sequence": sequence, "attempt_state": "executing"})
                    persist(ledger_path, {"model": MODEL, "transport": transport_version,
                        "calls": entries, "run_id": run_id, "limits": limits,
                        "deadline_unix": deadline_unix,
                        "token_enforcement": "between_calls; one_call_overshoot_possible"})
                try:
                    if owner is not None and owner.cancelled():
                        raise ReasonerFailure("own_model_cancelled")
                    if failure is not None:
                        raise ReasonerFailure(failure)
                    def executor_cancelled():
                        if owner is not None and owner.cancelled():
                            return True
                        if not terminal.exists():
                            return False
                        executor_terminal(terminal)
                        return True
                    result = reason(payload, timeout_seconds=min(per_call_seconds,
                        max(0.01, deadline - time.monotonic())),
                        max_request_bytes=request_bytes, max_response_bytes=response_bytes,
                        output_directory=trace,
                        cancellation_check=executor_cancelled, **disclosure)
                    response_payload = {**result["reply"], "usage": result["usage"]}
                    receipt = {"sequence": envelope["sequence"], "usage": result["usage"],
                               "elapsed_ms": result["elapsed_ms"],
                               "context_isolation": result.get("context_isolation")}
                except ReasonerFailure as error:
                    failure = str(error)
                    response_payload = {"failure": failure}
                    receipt = {"sequence": envelope["sequence"], "failure": failure}
                    if error.usage is not None:
                        receipt["usage"] = error.usage
                except OSError as error:
                    if owner is None or not getattr(error, "owned_process_not_started", False):
                        raise
                    failure = "reasoner_process_start_failed"
                    response_payload = {"failure": failure}
                    receipt = {"sequence": sequence, "failure": failure,
                               "primary_error_type": type(error).__name__}
                response = {"version": 1, "run_id": envelope.get("run_id"),
                            "sequence": envelope["sequence"], "operation": "model_response",
                            "payload": response_payload}
                if owner is not None:
                    receipt["request_sha256"] = owner.digest
                    try:
                        ack = owner.retirement(trace, failure=failure)
                    except ReasonerFailure as retirement_error:
                        receipt["owned_state"] = "retirement_failed"
                        receipt["retirement_failure"] = str(retirement_error)
                        if failure is None:
                            failure = str(retirement_error)
                            receipt["failure"] = failure
                            response["payload"] = {"failure": failure}
                    else:
                        from owned_request_protocol import json_digest
                        receipt["usage_status"] = ("measured" if "usage" in receipt else
                            "no_child_started" if ack["retirement_state"] == "no_child_started"
                            else "unknown_after_retirement")
                        receipt.update(owned_state="settled", retirement_ack=ack,
                                       retirement_ack_sha256=json_digest(ack),
                                       response=None if failure == "own_model_cancelled" else response)
                    entries[-1] = receipt
                else:
                    entries[-1] = receipt
                # Ledger is the one canonical commit; sidecars are projections.
                persist(ledger_path, {"model": MODEL, "transport": transport_version,
                    "calls": entries, "run_id": run_id, "limits": limits,
                    "deadline_unix": deadline_unix,
                    "token_enforcement": "between_calls; one_call_overshoot_possible",
                    **({"owned_phases": sorted(owned_profile.phases)} if owned_profile is not None else {})})
                if owner is not None:
                    if receipt["owned_state"] != "settled":
                        persist(response_path, response)
                        return fatal(failure)
                    owner.publish_ack(receipt["retirement_ack"])
                    if failure == "own_model_cancelled":
                        continue
                if failure == "own_model_cancelled":
                    # The executor has already retired this turn. Keep the
                    # usage/retirement receipt without inventing a late reply.
                    ended = executor_terminal(terminal)
                    return {"status": "executor_terminal", "model": MODEL,
                            "executor_status": ended["payload"].get("status"),
                            "owned_reasoner_cancelled": True, "calls": len(entries)}
                persist(response_path, response)
                if failure is not None:
                    return fatal(failure)
            return fatal("campaign_deadline_exceeded")
        except ReasonerFailure as error:
            fatal(str(error))
            raise
        except (ValueError, KeyError, TypeError, OSError) as error:
            fatal("invalid_bridge_state")
            raise ReasonerFailure("invalid_bridge_state") from error
        except (KeyboardInterrupt, SystemExit):
            fatal("driver_interrupted")
            raise



def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--seconds", type=float, default=1800)
    parser.add_argument("--calls", type=int, default=24)
    parser.add_argument("--tokens", type=int, default=400_000)
    parser.add_argument("--per-call-seconds", type=float, default=90)
    parser.add_argument("--disclose-budget", action="store_true",
                        help="Disclose shared controller accounting before each MAIN call")
    args = parser.parse_args()
    try:
        result = serve(args.directory, seconds=args.seconds, calls=args.calls,
                       tokens=args.tokens, per_call_seconds=args.per_call_seconds,
                       disclose_budget=args.disclose_budget)
    except (ReasonerFailure, ValueError, KeyError, OSError) as error:
        result = {"status": "failed", "failure": str(error) if isinstance(error, ReasonerFailure)
                  else type(error).__name__}
    print(json.dumps(result))
    return int(result["status"] == "failed")


if __name__ == "__main__":
    def interrupt_owned_driver(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupt_owned_driver)
    raise SystemExit(main())
