# SPDX-License-Identifier: MIT
"""Durable, fail-closed scheduling for declared paired own-token evaluations.

Backend commands are argv arrays, never shell programs. Their terminal receipts
must carry independently evaluated task outcomes; process exit alone is not
completion. Each execution gets a private immutable manifest copy and ledger.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import time
import uuid

from bridge_driver import serve
from codex_reasoner import MODEL, TRANSPORT_VERSION, ReasonerFailure, private_json
from source_snapshot import verify_snapshot
from owned_request_protocol import OwnedRequestProfile, OwnedRequest, json_digest


def declared_transport(owned_profile=None):
    return owned_profile.transport_version if owned_profile is not None else TRANSPORT_VERSION


def validate_owned_declaration(data, owned_profile):
    if owned_profile is None:
        return
    phases = data.get("owned_reasoner_phases")
    if (data.get("reasoner_transport") != owned_profile.transport_version
            or not isinstance(phases, list)
            or any(not isinstance(phase, str) for phase in phases)
            or len(phases) != len(set(phases))
            or set(phases) != owned_profile.phases):
        raise ValueError("campaign_owned_transport_or_phase_declaration")


def owned_metadata(owned_profile):
    return {} if owned_profile is None else {
        "reasoner_transport": owned_profile.transport_version,
        "owned_reasoner_phases": sorted(owned_profile.phases)}


def valid_owned_ledger(ledger, profile):
    try:
        if (ledger.get("transport") != profile.transport_version
                or ledger.get("owned_phases") != sorted(profile.phases)
                or not isinstance(ledger.get("run_id"), str)):
            return False
        for sequence, entry in enumerate(ledger["calls"], 1):
            if (entry.get("owned_state") != "settled"
                    or type(entry.get("sequence")) is not int
                    or entry["sequence"] != sequence
                    or entry.get("usage_status") not in
                       {"measured", "no_child_started", "unknown_after_retirement"}):
                return False
            owner = OwnedRequest(Path('.'), dict(run_id=ledger['run_id'], sequence=sequence),
                                 entry['request_sha256'])
            owner.validate_ack(entry['retirement_ack'], failure=entry.get('failure'))
            if json_digest(entry['retirement_ack']) != entry.get('retirement_ack_sha256'):
                return False
            child_reaped = entry['retirement_ack']['retirement_state'] == 'direct_child_reaped'
            if ((entry['usage_status'] == 'measured') != ('usage' in entry)
                    or (entry['usage_status'] == 'no_child_started') != (not child_reaped)):
                return False
        return True
    except (KeyError, TypeError, ReasonerFailure):
        return False


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def signal_owned_group(pid, sig):
    """Signal only a real group: 0, 1, negatives, bool and mocks reach no kill."""
    if type(pid) is not int or pid <= 1:
        raise ProcessLookupError
    os.killpg(pid, sig)


def stop_owned_process(process: subprocess.Popen, scope_unit: str | None = None) -> None:
    """Retire our named systemd scope and process group, including wrapper exits.

    systemd-run may place the actual backend in a different process group. A
    scope uses a fresh UUID owned by this invocation, never a caller-supplied
    unit name or the shared runner's service.
    """
    if scope_unit is not None:
        state = subprocess.run(["systemctl", "--user", "show", scope_unit,
                                "--property=ActiveState", "--value"],
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                               text=True, timeout=5)
        if state.returncode == 0 and state.stdout.strip() in {"inactive", "failed"}:
            pass
        else:
            subprocess.run(["systemctl", "--user", "stop", scope_unit],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=10, check=True)
    # The group remains ours while descendants survive the session leader.
    # Reaping the direct child is not evidence that the group is retired.
    try:
        signal_owned_group(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        if process.poll() is None:
            process.wait(timeout=3)
        return
    for _ in range(30):
        try:
            signal_owned_group(process.pid, 0)
        except ProcessLookupError:
            break
        time.sleep(0.1)
    else:
        try:
            signal_owned_group(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    if process.poll() is None:
        process.wait(timeout=3)


def owned_scope_command(command: list[str], options: dict | None) -> tuple[list[str], str | None]:
    if options is None:
        # Do not accept an unowned systemd wrapper whose children we cannot
        # guarantee retiring on a watchdog or interrupted campaign.
        if Path(command[0]).name in {"systemd-run", "systemctl"}:
            raise ValueError("campaign_unowned_systemd_wrapper")
        return command, None
    if (not isinstance(options, dict) or set(options) != {"memory_bytes", "tasks"}
            or type(options["memory_bytes"]) is not int
            or not 64 * 1024 * 1024 <= options["memory_bytes"] <= 12 * 1024**3
            or type(options["tasks"]) is not int or not 32 <= options["tasks"] <= 2048):
        raise ValueError("campaign_scope_resources")
    unit = "unbound-research-" + uuid.uuid4().hex + ".scope"
    return ["systemd-run", "--user", "--scope", "--quiet", "--collect",
            "--unit=" + unit, "-p", "MemoryMax=" + str(options["memory_bytes"]),
            "-p", "MemorySwapMax=0", "-p", "TasksMax=" + str(options["tasks"]),
            "--", *command], unit


def qualify(terminal: dict, ledger: dict, returncode: int, watchdog: bool,
            *, owned_profile=None) -> dict:
    """Never convert a bounded exit, skipped test or partial task into a pass."""
    payload = terminal.get("payload", {})
    factual = payload.get("factual_quality", {})
    calls = ledger.get("calls", [])
    usage = [c["usage"] for c in calls if "usage" in c]
    unknown_usage = any(call.get("usage_status") not in
                        {"measured", "no_child_started"} for call in calls)
    reasoner_ok = (ledger.get("model") == MODEL and bool(usage)
                   and all("failure" not in c for c in calls))
    status = "invalid_setup"
    if watchdog:
        status = "watchdog_failure"
    elif payload.get("setup_qualification", {}).get("status") == "invalid_setup":
        # An unmatched saved permission pause is a manifest defect. Preserve
        # its receipts instead of attributing a retired evaluation to the app.
        status = "invalid_setup"
    elif returncode != 0 or payload.get("status") in {"failed", "runner_failed"}:
        status = "failed"
    elif any("failure" in call for call in calls):
        # Real model/budget failures can follow already verified artifacts.
        # They are run failures, not evidence of a broken task admission.
        status = "failed"
    elif factual.get("status") == "failed":
        status = "failed"
    elif factual.get("status") == "not_qualified":
        status = "not_qualified"
    elif (factual.get("status") == "passed" and reasoner_ok
          and payload.get("lifecycle", {}).get("bounded") is True
          and factual.get("checks")
          and all(c.get("passed") is True for c in factual["checks"])):
        status = "passed"
    if owned_profile is not None:
        # A cancelled real child may have unmeasurable usage; never total it as
        # zero or upgrade its factual artifacts into a successful model run.
        if not valid_owned_ledger(ledger, owned_profile):
            status = "invalid_setup"
        elif unknown_usage:
            status = "failed"
    result = {"status": status, "model": ledger.get("model"),
            "model_calls": len(usage),
            "input_tokens": sum(c["input_tokens"] for c in usage),
            "output_tokens": sum(c["output_tokens"] for c in usage),
            "cached_input_tokens": sum(c.get("cached_input_tokens", 0) for c in usage),
            "elapsed_ms": payload.get("lifecycle", {}).get("elapsed_ms"),
            "scope": factual.get("evaluation_scope"),
            "whole_original_question_completed": (
                status == "passed"
                and factual.get("whole_original_question_completed") is True),
            "quality": factual, "watchdog": watchdog,
            "setup_qualification": payload.get("setup_qualification"),
            "executor_returncode": returncode,
            "token_enforcement": ledger.get("token_enforcement")}
    if owned_profile is not None:
        result.update(**owned_metadata(owned_profile), usage_complete=not unknown_usage,
                      measured_input_tokens=result["input_tokens"],
                      measured_output_tokens=result["output_tokens"],
                      measured_cached_input_tokens=result["cached_input_tokens"],
                      known_usage_model_calls=len(usage),
                      ledger_request_attempts=len(calls),
                      model_calls=sum(call['retirement_ack']['retirement_state'] ==
                          'direct_child_reaped' for call in calls)
                          if valid_owned_ledger(ledger, owned_profile) else None)
        if unknown_usage:
            for field in ("input_tokens", "output_tokens", "cached_input_tokens"):
                result[field] = None
    return result


def load_schedule(path: Path, *, owned_profile=None) -> dict:
    data = json.loads(path.read_text())
    if data.get("version") != 1 or data.get("model") != MODEL:
        raise ValueError("campaign_model_or_version")
    if "reasoner_transport" in data and data["reasoner_transport"] != declared_transport(owned_profile):
        raise ValueError("campaign_reasoner_transport_mismatch")
    validate_owned_declaration(data, owned_profile)
    if "source_snapshot" in data:
        verify_snapshot(data["source_snapshot"])
    backends, runs = data.get("backends"), data.get("runs")
    if not isinstance(backends, dict) or not isinstance(runs, list) or not runs:
        raise ValueError("campaign_schedule_shape")
    seen = set()
    for name, backend in backends.items():
        command = backend.get("command")
        if not isinstance(command, list) or not command or any(
                not isinstance(arg, str) for arg in command):
            raise ValueError("campaign_command_argv")
        if not isinstance(backend.get("environment", {}), dict):
            raise ValueError("campaign_environment")
        outcome_file = backend.get("outcome_file", "terminal.json")
        if (not isinstance(outcome_file, str)
                or Path(outcome_file).name != outcome_file):
            raise ValueError("campaign_outcome_path")
    for row in runs:
        run_id = row.get("id")
        if not isinstance(run_id, str) or not run_id or any(
                c not in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"
                for c in run_id) or run_id in seen:
            raise ValueError("campaign_run_identity")
        seen.add(run_id)
        if row.get("backend") not in backends:
            raise ValueError("campaign_backend")
        manifest = Path(row["manifest"])
        if not manifest.is_absolute() or digest(manifest) != row.get("sha256"):
            raise ValueError("campaign_manifest_not_frozen")
    return data


def resolve_terminal_evidence(terminal: dict, directory: Path, run_id: str,
                              *, owned_profile=None) -> dict:
    """Join bounded native completion to all evidence without dropping diagnostics."""
    payload = terminal.get('payload', {})
    reference = payload.get('evidence_receipt') if isinstance(payload, dict) else None
    if reference is None:
        return terminal
    if (owned_profile is None or not isinstance(reference, dict)
            or set(reference) != {'file', 'bytes', 'sha256'}
            or reference['file'] != 'full-terminal-receipt.json'
            or type(reference['bytes']) is not int
            or not 65536 < reference['bytes'] <= 8 * 1024 * 1024
            or not isinstance(reference['sha256'], str)
            or terminal.get('version') != 1
            or terminal.get('operation') != 'terminal'
            or terminal.get('run_id') != run_id):
        raise ValueError('campaign_terminal_evidence_reference')
    path = directory / reference['file']
    if path.is_symlink() or path.stat().st_size != reference['bytes']:
        raise ValueError('campaign_terminal_evidence_file')
    raw = path.read_bytes()
    if hashlib.sha256(raw).hexdigest() != reference['sha256']:
        raise ValueError('campaign_terminal_evidence_digest')
    evidence = json.loads(raw)
    if (not isinstance(evidence, dict) or evidence.get('version') != 1
            or evidence.get('operation') != 'terminal'
            or evidence.get('run_id') != run_id
            or not isinstance(evidence.get('payload'), dict)
            or evidence['payload'].get('status') != payload.get('status')
            or 'evidence_receipt' in evidence['payload']):
        raise ValueError('campaign_terminal_evidence_identity')
    for field in ('surface_retired', 'retirement_owner_retained'):
        if field in payload and evidence['payload'].get(field) != payload[field]:
            raise ValueError('campaign_terminal_evidence_retirement')
    return evidence


def execute(row: dict, backend: dict, directory: Path, source_snapshot: dict | None = None,
            *, owned_profile=None, disclose_budget: bool = False) -> dict:
    if type(disclose_budget) is not bool:
        raise ValueError("campaign_budget_disclosure_option")
    snapshot_sha256 = verify_snapshot(source_snapshot) if source_snapshot is not None else None
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    receipt = directory / "receipt.json"
    if receipt.exists():
        saved = json.loads(receipt.read_text())
        if saved.get("manifest_sha256") != row["sha256"]:
            raise ValueError("campaign_resume_manifest_mismatch")
        if owned_profile is not None and (
                saved.get("reasoner_transport") != owned_profile.transport_version
                or saved.get("owned_reasoner_phases") != sorted(owned_profile.phases)):
            raise ValueError("campaign_resume_owned_profile_mismatch")
        if source_snapshot is not None and saved.get("source_snapshot_sha256") != snapshot_sha256:
            raise ValueError("campaign_resume_source_snapshot_mismatch")
        return saved
    # An interrupted invocation is preserved; never silently reuse its partial
    # model exchanges or reset its budgets. A rerun needs a new declared run ID.
    started = directory / "started.json"
    if started.exists():
        if owned_profile is not None:
            prior = json.loads(started.read_text())
            if any(prior.get(key) != value for key, value in owned_metadata(owned_profile).items()):
                raise ValueError("campaign_resume_owned_profile_mismatch")
        outcome = {"status": "interrupted_requires_new_run", "id": row["id"],
                   "manifest_sha256": row["sha256"], "source_snapshot_sha256": snapshot_sha256,
                   **owned_metadata(owned_profile)}
        private_json(receipt, outcome)
        return outcome
    source = Path(row["manifest"])
    with source.open('rb') as stream:
        source_bytes = stream.read(4 * 1024 * 1024 + 1)
    if len(source_bytes) > 4 * 1024 * 1024:
        raise ValueError('campaign_manifest_file_bound')
    if hashlib.sha256(source_bytes).hexdigest() != row["sha256"]:
        raise ValueError("campaign_manifest_changed")
    task = json.loads(source_bytes)
    qualification = task.get("qualification", {})
    declared_transports = [value for key, value in qualification.items()
                           if key == "reasoner_transport"]
    if "declared_reasoner_transport" in task:
        declared_transports.append(task["declared_reasoner_transport"])
    if any(value != declared_transport(owned_profile) for value in declared_transports):
        raise ValueError("campaign_manifest_transport_mismatch")
    validate_owned_declaration({"reasoner_transport": task.get("declared_reasoner_transport"),
                               "owned_reasoner_phases": task.get("owned_reasoner_phases")},
                              owned_profile)
    # Explicit isolated import leaves module search paths untouched.
    fixture_path = Path(__file__).resolve().parents[1] / 'research_evaluation' / 'fixture_blobs.py'
    fixture_spec = importlib.util.spec_from_file_location('campaign_fixture_blobs', fixture_path)
    fixture_module = importlib.util.module_from_spec(fixture_spec)
    fixture_spec.loader.exec_module(fixture_module)
    staged_manifest = directory / 'task.json'
    fixture_module.copy_referenced_fixture_blobs(task, source, staged_manifest)
    descriptor = os.open(staged_manifest, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, 'wb') as stream:
        stream.write(source_bytes)
        stream.flush()
        os.fsync(stream.fileno())
    budgets = task.get("budgets", {})
    seconds = budgets.get("seconds", 900)
    calls = budgets.get("model_calls", 24)
    tokens = budgets.get("tokens", 400000)
    per_call = budgets.get("per_call_seconds", 90)
    request_bytes = budgets.get("request_bytes", 180000)
    response_bytes = budgets.get("response_bytes", 80000)
    if (not isinstance(seconds, (int, float)) or not 0 < seconds <= 1800
            or not isinstance(calls, int) or not 0 < calls <= 100
            or not isinstance(tokens, int) or not 0 < tokens <= 2000000
            or not isinstance(per_call, (int, float)) or not 0 < per_call <= 300
            or type(request_bytes) is not int or not 65536 <= request_bytes <= 1048576
            or type(response_bytes) is not int or not 4096 <= response_bytes <= 80000):
        raise ValueError("campaign_budget_invalid")
    replacements = {"manifest": str(directory / "task.json"),
                    "exchange": str(directory), "run_id": task["id"]}
    command, scope_unit = owned_scope_command(
        [arg.format_map(replacements) for arg in backend["command"]],
        backend.get("owned_scope"))
    environment = dict(os.environ)
    for key in list(environment):
        if any(part in key.upper() for part in ("API_KEY", "API_TOKEN", "OPENROUTER", "BEARER")):
            environment.pop(key)
    for key, value in backend.get("environment", {}).items():
        if any(part in key.upper() for part in ("API_KEY", "API_TOKEN", "OPENROUTER", "BEARER")):
            raise ValueError("campaign_credentials_forbidden")
        environment[key] = str(value).format_map(replacements)
    private_json(started, {"id": row["id"], "backend": row["backend"],
                          "manifest_sha256": row["sha256"], "model": MODEL,
                          "source_snapshot_sha256": snapshot_sha256,
                          "started_unix": time.time(), "budgets": budgets, "owned_scope": scope_unit,
                          **owned_metadata(owned_profile)})
    watchdog = False
    with (directory / "executor.log").open("wb") as log:
        os.chmod(directory / "executor.log", 0o600)
        process = subprocess.Popen(command, cwd=backend.get("cwd"),
                                   env=environment, stdout=log, stderr=log,
                                   start_new_session=True)
        with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
            extra = {} if owned_profile is None else {"owned_profile": owned_profile}
            driver = pool.submit(serve, directory, seconds=seconds, calls=calls,
                                 tokens=tokens, per_call_seconds=per_call,
                                 request_bytes=request_bytes, response_bytes=response_bytes,
                                 disclose_budget=disclose_budget, **extra)
            try:
                process.wait(timeout=seconds + 20)
            except subprocess.TimeoutExpired:
                watchdog = True
            except BaseException:
                private_json(directory / "terminal.json", {
                    "version": 1, "run_id": task["id"], "operation": "terminal",
                    "payload": {"status": "interrupted"}})
                raise
            finally:
                # Retire descendants after normal wrapper exit as well.
                stop_owned_process(process, scope_unit)
                if not (directory / "terminal.json").exists():
                    private_json(directory / "terminal.json", {
                        "version": 1, "run_id": task["id"], "operation": "terminal",
                        "payload": {"status": "runner_failed"}})
            try:
                driver_result = driver.result(timeout=per_call + 5)
            except (ReasonerFailure, ValueError, OSError) as error:
                driver_result = {"status": "failed", "failure": type(error).__name__}
    try:
        outcome_path = directory / backend.get("outcome_file", "terminal.json")
        if outcome_path.name == 'terminal.json' and outcome_path.stat().st_size > 65536:
            raise ValueError('campaign_terminal_envelope_bound')
        terminal = json.loads(outcome_path.read_text())
        terminal = resolve_terminal_evidence(terminal, directory, task['id'],
                                             owned_profile=owned_profile)
        ledger = json.loads((directory / "reasoner-ledger.json").read_text())
        if terminal.get("run_id") != task["id"]:
            raise ValueError("campaign_terminal_identity")
        if owned_profile is not None:
            if ledger.get('run_id') != task['id'] or not valid_owned_ledger(ledger, owned_profile):
                raise ValueError('campaign_owned_ledger_identity')
            for entry in ledger['calls']:
                request = directory / f"model-{entry['sequence']:06d}.request.json"
                if digest(request) != entry['request_sha256']:
                    raise ValueError('campaign_owned_request_changed')
    except (OSError, ValueError, TypeError):
        outcome = {"id": row["id"], "backend": row["backend"],
                   "manifest_sha256": row["sha256"], "status": "invalid_setup",
                   "source_snapshot_sha256": snapshot_sha256,
                   "failure": "missing_or_invalid_evidence", "watchdog": watchdog,
                   "executor_returncode": process.returncode, **owned_metadata(owned_profile)}
        private_json(receipt, outcome)
        return outcome
    outcome = {"id": row["id"], "backend": row["backend"],
               "manifest_sha256": row["sha256"], "reasoner": driver_result,
               "source_snapshot_sha256": snapshot_sha256,
               "budgets": budgets,
               **qualify(terminal, ledger, process.returncode, watchdog,
                         owned_profile=owned_profile)}
    if driver_result.get('status') == 'failed' and outcome['status'] == 'passed':
        outcome['status'] = 'failed'
        outcome['whole_original_question_completed'] = False
        outcome['failure'] = 'campaign_reasoner_terminal_failed'
    if source_snapshot is not None:
        try:
            verify_snapshot(source_snapshot)
        except ValueError:
            # Preserve usage and artifacts, but refuse a valid comparison label.
            outcome["status"] = "invalid_setup"
            outcome["whole_original_question_completed"] = False
            outcome["failure"] = "campaign_source_snapshot_changed"
    private_json(receipt, outcome)
    return outcome


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("schedule", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--owned-v6", action="store_true")
    parser.add_argument("--phases", default="main,compression")
    parser.add_argument("--disclose-budget", action="store_true")
    args = parser.parse_args()
    if not args.owned_v6 and args.phases != "main,compression":
        parser.error("--phases requires --owned-v6")
    owned_profile = OwnedRequestProfile(phases=args.phases.split(",")) if args.owned_v6 else None
    schedule = load_schedule(args.schedule, owned_profile=owned_profile)
    args.output.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (args.output / "campaign.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        frozen = args.output / "schedule.json"
        if frozen.exists() and json.loads(frozen.read_text()) != schedule:
            raise ValueError("campaign_schedule_changed")
        private_json(frozen, schedule)
        outcomes = []
        for row in schedule["runs"]:
            try:
                result = execute(row, schedule["backends"][row["backend"]],
                                 args.output / row["id"], schedule.get("source_snapshot"),
                                 owned_profile=owned_profile,
                                 disclose_budget=args.disclose_budget)
            except (OSError, ValueError, KeyError, TypeError, ReasonerFailure) as error:
                result = {"id": row["id"], "backend": row["backend"],
                    "manifest_sha256": row["sha256"], "status": "invalid_setup",
                    "failure_class": type(error).__name__, **owned_metadata(owned_profile)}
                private_json(args.output / row["id"] / "receipt.json", result)
            outcomes.append(result)
            private_json(args.output / "scorecard.json", {
                "classification": "actual_runs", "model": MODEL,
                "declared_runs": len(schedule["runs"]), "recorded_runs": len(outcomes),
                "outcomes": outcomes})
            print(json.dumps({key: result.get(key) for key in
                ("id", "backend", "status", "model_calls", "input_tokens", "output_tokens")}), flush=True)
    return 0


if __name__ == "__main__":
    def interrupt_owned_campaign(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupt_owned_campaign)
    raise SystemExit(main())
