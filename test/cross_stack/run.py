# SPDX-License-Identifier: MIT
"""Own every child and private file. Never install, download, or deploy."""
import json
import argparse
import hashlib
import os
from pathlib import Path
import secrets
import re
import shutil
import signal
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from http.server import ThreadingHTTPServer
from faults.control import ControlHandler
from urllib.request import build_opener, HTTPSHandler, ProxyHandler
from ports import port, available, PortInUse, allocator
from diagnostics import ChildExited, child_output
from hosted import stock_paths, owned_survivors

REPO = Path(__file__).resolve().parents[2]
HERMES, PYTHON = stock_paths()
HERMES_COMMIT = "d923a5eb487a17c0a68801bba9ef0f56c81040a8"
VECTORS_SHA256 = "aabcbca5b6f4f8fd68eb6cfe5b17ff5276014acfeb2394b0d1792c38d850aa52"


def verdict(passed, blocked):
    if not passed:
        return 1, "CROSS_STACK FAIL: local qualification incomplete"
    if blocked:
        return 2, "CROSS_STACK BLOCKED: full GatewayRunner needs installed " + ", ".join(blocked) + "; local transport scenarios passed"
    return 0, "CROSS_STACK PASS: local scenarios; no lost accepted IDs; no duplicate test effects; privacy canaries clear"


def write_report(path, passed, blocked, transport_only, *, seed=0, fault_cases=None, base_ran=True, selected_ids=None, baseline_passed=None, app_cases=None):
    base_ok = passed if baseline_passed is None else baseline_passed
    passed = passed and all(case["status"] in {"passed", "known_failure"} for case in fault_cases or [])
    code, _summary = verdict(passed, blocked)
    cases = ["happy_pair_sas", "happy_text", "happy_prompt", "happy_media", "two_conversations"] + [f"M{i:02d}" for i in range(1, 10)] + ["F_connector_kill", "F_relay_restart", "F_app_offline", "F_disk_full", "F_clock_skew"]
    result = {"format": 1, "status": {0: "PASS", 1: "FAIL", 2: "BLOCKED"}[code], "exitCode": code, "scope": "loopback_only", "schedule": "fixed_order_v1", "hermesCommit": HERMES_COMMIT, "vectorsSha256": VECTORS_SHA256, "transport": "passed" if passed else "failed_or_unknown", "fullGateway": "not_requested" if transport_only else "blocked" if blocked else "passed" if passed else "failed_or_unknown", "missingModules": blocked, "acceptedActions": 8 if passed else None, "stockMessageEffects": 7 if passed else None, "clarifyAnswers": 1 if passed else None, "privacyCanaries": "clear" if passed else "not_qualified", "nativeDevices": "not_run", "cases": [{"id": case, "status": "passed" if base_ok else "unknown", "reason": "original_cross_stack_assertions_passed" if base_ok else "legacy_transaction_not_qualified"} for case in cases]}
    result["seed"] = seed
    result["schedule"] = "seeded_faults_v1"
    if not base_ran:
        result["cases"] = []
        result["acceptedActions"] = None
        result["stockMessageEffects"] = None
        result["clarifyAnswers"] = None
    if selected_ids is not None:
        result["cases"] = [case for case in result["cases"] if case["id"] in selected_ids]
    overrides = {case["id"] for case in fault_cases or []}
    result["cases"] = [case for case in result["cases"] if case["id"] not in overrides] + (fault_cases or [])
    result["cases"] += app_cases or []
    result["caseCounts"] = {status: sum(case["status"] == status for case in result["cases"]) for status in ["passed", "failed", "skip", "known_failure", "unknown"]}
    result["fullyQualified"] = passed and not blocked and not any(case["status"] != "passed" for case in result["cases"])
    if fault_cases and passed:
        result["acceptedActions"] = (8 if base_ran else 0) + fault_cases[-1].get("acceptedCount", 0)
        result["stockMessageEffects"] = (7 if base_ran else 0) + fault_cases[-1].get("stockMessages", 0)
    if app_cases and passed:
        result["acceptedActions"] = (result["acceptedActions"] or 0) + app_cases[-1].get("acceptedCount", 0)
        result["stockMessageEffects"] = (result["stockMessageEffects"] or 0) + app_cases[-1].get("stockMessages", 0)
        result["clarifyAnswers"] = (result["clarifyAnswers"] or 0) + app_cases[-1].get("clarifyAnswers", 0)
    result["faultScope"] = "owned_process_crashes_only_no_VM_power_loss_or_native_device_claim"
    result["recoveryMutation"] = os.environ.get("CROSS_STACK_BREAK_RECOVERY")
    temporary = path.with_suffix(".new")
    with temporary.open("w") as stream:
        json.dump(result, stream, indent=2)
        stream.write("\n")
        stream.flush()
        os.fsync(stream.fileno())
    temporary.replace(path)


from machine_guard import wait as machine_guard


# fork temporarily duplicates even non-inheritable reservation sockets. Keep
# every concurrent world's handoff outside other children's fork-to-exec window.
# Hold only through Popen, never service readiness or child execution.
spawn_lock = threading.Lock()


class World:
    def __init__(self, parent=None):
        parent = parent or REPO / "build/cross-stack"
        parent.mkdir(parents=True, exist_ok=True)
        self.root = Path(tempfile.mkdtemp(prefix="run-", dir=parent))
        self.children = {}
        self.logs = []
        self.instance = secrets.token_hex(16)
        self.port_reservations = {}
        for attribute in ['relay_port', 'connector_port', 'control_port', 'witness_port', 'idp_port', 'inspector_port']:
            listener = allocator.reserve()
            self.port_reservations[attribute] = listener
            setattr(self, attribute, listener.getsockname()[1])
        self.url = f"https://127.0.0.1:{self.relay_port}"
        # Children get no live account, analytics, cloud or model credentials.
        self.env = {"PATH": os.environ["PATH"], "CI": "1", "NO_PROXY": "*", "no_proxy": "*", "WRANGLER_SEND_METRICS": "false", "WRANGLER_WRITE_LOGS": "false", "CLOUDFLARE_LOAD_DEV_VARS_FROM_DOT_ENV": "false", "PYTHONDONTWRITEBYTECODE": "1", "CROSS_STACK_INSTANCE": self.instance, "CROSS_STACK_CONTROL_PORT": str(self.control_port)}
        for key in ('UNBOUND_ADMISSION_OWNER', 'UNBOUND_ADMISSION_LOCK', 'PERF_TREND_RUN'):
            if key in os.environ:
                self.env[key] = os.environ[key]
        for variable, directory in [("HOME", "home"), ("TMPDIR", "tmp"), ("XDG_CONFIG_HOME", "config"), ("XDG_CACHE_HOME", "cache"), ("HERMES_HOME", "hermes")]:
            path = self.root / directory
            path.mkdir(mode=0o700)
            self.env[variable] = str(path)
        with spawn_lock:
            tls_child = subprocess.Popen(["openssl", "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-config", "/dev/null", "-keyout", str(self.root / "tls.key"), "-out", str(self.root / "tls.crt"), "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if tls_child.wait(): raise RuntimeError("tls_setup_failed")
        self.http = build_opener(ProxyHandler({}), HTTPSHandler(context=ssl.create_default_context(cafile=str(self.root / "tls.crt"))))

    def start(self, name, command, env=None, cwd=None, capture_stderr=False):
        with spawn_lock:
            listeners = {'relay': ('relay_port', 'inspector_port'),
                         'connector': ('connector_port', 'control_port'),
                         'idp': ('idp_port',), 'witness': ('witness_port',)}
            for attribute in listeners.get(name, ()):
                reservation = getattr(self, 'port_reservations', {}).pop(attribute, None)
                if reservation is not None:
                    reservation.close()
                if hasattr(self, attribute) and not available(getattr(self, attribute)):
                    raise PortInUse(name, self, endpoint=attribute, port=getattr(self, attribute))
            log = open(self.root / f"{name}.log", "ab", buffering=0)
            self.logs.append(log)
            stderr = log
            if capture_stderr:
                stderr = open(self.root / f"{name}.stderr.log", "ab", buffering=0)
                self.logs.append(stderr)
            self.children[name] = subprocess.Popen(command, cwd=cwd or REPO, env=env or self.env, stdout=log, stderr=stderr, start_new_session=True)

    def stop(self, name, hard=False):
        child = self.children.pop(name, None)
        if child is None: return
        # The whole group belongs to this Popen, including Wrangler/workerd.
        # The leader exiting is not enough: a member (workerd) can still be
        # shutting down, so wait for the group, not just the leader.
        budget = getattr(self, "shutdown_seconds", 10)
        try:
            os.killpg(child.pid, signal.SIGKILL if hard else signal.SIGTERM)
        except ProcessLookupError:
            pass  # The child already exited; wait still reaps it below.
        end = time.monotonic() + budget
        try:
            child.wait(timeout=budget)
        except subprocess.TimeoutExpired:
            pass
        # "Gone" uses the survivor scan's own definition (non-zombie members
        # of the group). killpg(pgid, 0) would also count zombies that init
        # has not reaped yet, so it can report a group that is already dead.
        while owned_survivors({child.pid}) and time.monotonic() < end:
            time.sleep(0.01)
        if not owned_survivors({child.pid}): return
        try:
            os.killpg(child.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        child.wait(timeout=budget)
        end = time.monotonic() + budget
        while owned_survivors({child.pid}) and time.monotonic() < end:
            time.sleep(0.01)

    def diagnostic(self, name):
        path = getattr(self, 'log_paths', {}).get(name, self.root / f'{name}.log')
        output = child_output(path)
        stderr_path = path.with_suffix('.stderr.log')
        if stderr_path.exists():
            stderr = child_output(stderr_path)
            output['tail'] = (output['tail'] + stderr['tail'])[-20:]
            output['codes'] = sorted(set(output['codes'] + stderr['codes']))
        if name == 'stock' and (self.root / 'stock-startup.json').exists():
            startup = child_output(self.root / 'stock-startup.json')
            output['tail'] = (output['tail'] + startup['tail'])[-20:]
            output['codes'] = sorted(set(output['codes'] + startup['codes']))
        return {'child': name, 'exitCode': self.children[name].poll(), **output}

    def check_children(self):
        for name, child in self.children.items():
            if child.poll() is not None:
                raise ChildExited(self.diagnostic(name), self)

    def wait(self, name, predicate, seconds=45):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            self.check_children()
            if predicate(): return
            time.sleep(0.1)
        raise TimeoutError(f"{name}_readiness_unknown")

    def health(self, url):
        try:
            with self.http.open(url, timeout=1) as response:
                return json.load(response).get("instance") == self.instance
        except (OSError, ValueError):
            return False  # Readiness remains unknown; wait has a hard deadline.

    def relay(self):
        self.start("relay", [str(REPO / "relay/node_modules/.bin/wrangler"), "dev", "--config", str(REPO / "relay/test/cross-stack/wrangler.jsonc"), "--local", "--var", f"HARNESS_INSTANCE:{self.instance}", "--inspector-port", str(self.inspector_port), "--persist-to", str(self.root / "relay-state"), "--ip", "127.0.0.1", "--port", str(self.relay_port), "--local-protocol", "https", "--https-key-path", str(self.root / "tls.key"), "--https-cert-path", str(self.root / "tls.crt"), "--env-file", "/dev/null"])
        self.wait("relay", lambda: self.health(self.url + "/__harness/health"))

    def connector(self):
        self.start("connector", [shutil.which("bun"), "--no-env-file", "connector/test/cross-stack/service.ts", str(self.root), getattr(self, "mailbox_url", self.url).replace("https:", "wss:") + "/e2e/v1", str(self.connector_port), str(self.control_port)])
        self.wait("connector", lambda: self.health(f"http://127.0.0.1:{self.control_port}/health"))

    def inspect_privacy(self):
        # Inspect hosted SQLite, WALs, and all child logs; exclude the private
        # connector/app/Hermes stores, which are expected to hold plaintext.
        paths = list((self.root / "relay-state").rglob("*")) + list(self.root.glob("*.log"))
        needles = [b"cross-stack-private", b"private-file-canary"]
        for qr_path in self.root.glob("qr-private*.json"):
            needles.append(json.loads(qr_path.read_text())["secret"].encode())
        for path in paths:
            if path.is_file() and any(needle in path.read_bytes() for needle in needles): raise RuntimeError("hosted_plaintext_canary_leaked")

    def close(self):
        for listener in getattr(self, 'port_reservations', {}).values():
            listener.close()
        getattr(self, 'port_reservations', {}).clear()
        errors = []
        for name in list(reversed(self.children)):
            try:
                self.stop(name)
            except Exception as error:
                errors.append(error)
        for log in self.logs:
            try:
                log.close()
            except OSError as error:
                errors.append(error)
        if errors: raise ExceptionGroup("owned_cleanup_failed", errors)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--hosted", action="store_true")
    parser.add_argument("--add-matrix", action="store_true", help="Separate add-device qualification (never part of the 465s hosted cohort)")
    parser.add_argument("--add-matrix-resume", type=Path, help="Resume saved matrix receipts without replacing initial failures")
    parser.add_argument("--hosted-serial", action="store_true", help="Measure hosted cases serially in one paired world")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--transport-only", action="store_true", help="Run all local adapter/protocol scenarios without claiming a full gateway turn")
    parser.add_argument("--seed", type=int, default=6021, help="Deterministic fault timings; recorded in result JSON")
    parser.add_argument("--cases", help="Comma-separated stable case IDs; setup is not a case")
    args = parser.parse_args()
    machine_guard()
    if args.add_matrix and not args.hosted:
        parser.error("--add-matrix requires --hosted")
    if args.add_matrix_resume and (not args.add_matrix or args.out):
        parser.error("--add-matrix-resume requires --hosted --add-matrix and no --out")
    if args.hosted:
        if args.add_matrix:
            from test_add_matrix import run_matrix
            return run_matrix(sys.modules[__name__], args)
        from hosted import run_hosted
        summary = None
        if sys.platform == "linux" and os.environ.get("GITHUB_ACTIONS") == "true":
            summary = os.environ.get("GITHUB_STEP_SUMMARY")
        if summary:
            def record_context(summary, identity, started):
                try:
                    # hosted.py adds checkout tool/ci to sys.path. run.sh disables bytecode writes.
                    import native_ownership_receipt
                    if Path(native_ownership_receipt.__file__) != REPO / "tool/ci/native_ownership_receipt.py":
                        return
                    native_ownership_receipt.publish("hosted-dispatch", summary, identity, started)
                except BaseException:
                    # The detached diagnostic has no command verdict or stderr owner.
                    pass

            try:
                from _thread import start_new_thread
                identity = tuple(os.environ.get(key) for key in
                                 ("GITHUB_JOB", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT", "RUNNER_NAME"))
                start_new_thread(record_context, (summary, identity, time.monotonic()))
            except Exception:
                # KeyboardInterrupt still follows the command's cancellation path.
                pass
        return run_hosted(sys.modules[__name__], args)
    from faults.suite import run_faults, select_cases, BASE_IDS
    selected = select_cases(args.cases)
    base_ran = args.cases is None or bool(set(args.cases.split(",")) & (set(BASE_IDS) - {"M04", "F_clock_skew"}))
    fault_cases = []
    app_cases = []
    base_passed = False
    mutation = os.environ.get("CROSS_STACK_BREAK_RECOVERY")
    if mutation not in {None, "M04.drop", "F_proxy.reorder"}:
        parser.error("unsupported_recovery_mutation")
    os.umask(0o077)
    report = REPO / "build/cross-stack/latest-result.json"
    report.parent.mkdir(parents=True, exist_ok=True)
    report.unlink(missing_ok=True)
    if not PYTHON.is_file() or (HERMES / ".git/HEAD").read_text().strip() != HERMES_COMMIT: raise RuntimeError("stock_pin_missing_or_wrong")
    for path in ["protocol/vectors/e2e-v1.json", "connector/test/fixtures/protocol/e2e-v1.json", "test/fixtures/protocol/e2e-v1.json"]:
        if hashlib.sha256((REPO / path).read_bytes()).hexdigest() != VECTORS_SHA256: raise RuntimeError("frozen_vectors_changed")
    for binary in ["bun", "flutter", "openssl"]:
        if not shutil.which(binary): raise RuntimeError("installed_tool_missing")
    world = World()
    server = None
    passed = False
    blocked = []
    try:
        if not args.transport_only:
            probe = subprocess.run([str(PYTHON), "-B", str(REPO / "test/cross_stack/stock.py"), str(world.root), "--check-gateway"], cwd=world.root, env={**world.env, "PYTHONPATH": str(HERMES)}, capture_output=True, text=True, check=True, timeout=30)
            blocked = json.loads(probe.stdout)
            if blocked:
                print("CROSS_STACK FULL_GATEWAY BLOCKED: missing installed " + ", ".join(blocked) + "; running available transport scenarios", flush=True)
            else:
                gateway_check = subprocess.run([str(PYTHON), "-B", str(REPO / "test/cross_stack/gateway_turn_test.py")], cwd=REPO, env=world.env)
                if gateway_check.returncode: raise RuntimeError("gateway_turn_regression_failed")
        support = subprocess.run(["python3", "-m", "unittest", "discover", "-s", "test/cross_stack", "-p", "test_*.py"], cwd=REPO, env=world.env)
        if support.returncode: raise RuntimeError("runner_tests_failed")
        if base_ran:
            connector_faults = subprocess.run([shutil.which("bun"), "--no-env-file", "test", "--concurrency=2", "test/cross-stack/faults.test.ts"], cwd=REPO / "connector", env=world.env)
            if connector_faults.returncode: raise RuntimeError("connector_fault_tests_failed")
            clock = subprocess.run([shutil.which("bun"), "--no-env-file", "run", "test", "--", "test/cross-stack/mutations.test.ts", "test/cross-stack/clock.test.ts"], cwd=REPO / "relay", env={**world.env, "VITEST_MAX_WORKERS": "2"})
            if clock.returncode: raise RuntimeError("relay_fault_tests_failed")
            world.relay()
            world.start("witness", [shutil.which("bun"), "--no-env-file", "test/cross_stack/witness.ts", str(world.root), str(world.witness_port)])
            world.wait("witness", lambda: (world.root / "witness.json").exists())
            world.connector()
            stock_env = {**world.env, "PYTHONPATH": str(HERMES), "PYTHONUNBUFFERED": "1", "CROSS_STACK_FULL_GATEWAY": "1" if not args.transport_only and not blocked else "0"}
            world.start("stock", [str(PYTHON), str(REPO / "test/cross_stack/stock.py"), str(world.root), str(world.connector_port)], stock_env)
            world.wait("stock", lambda: (world.root / "stock-ready").exists())

            class Control(ControlHandler):
                def do_POST(self):
                    try:
                        self.read_json()
                        if self.path == "/connector-crash":
                            if not (world.root / "barrier").exists(): raise RuntimeError("barrier_not_reached")
                            world.stop("connector", hard=True)
                            world.connector()
                        elif self.path == "/relay-restart":
                            world.stop("relay")
                            world.relay()
                        else:
                            self.send_error(404)
                            return
                        self.json_response(200, {"restarted": True})
                    except (OSError, ValueError, RuntimeError, TimeoutError):
                        self.json_response(503, {"code": "restart_unknown"})

            server = ThreadingHTTPServer(("127.0.0.1", 0), Control)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            inputs = {"root": str(world.root), "relay": world.url, "control": f"http://127.0.0.1:{world.control_port}", "supervisor": f"http://127.0.0.1:{server.server_port}"}
            (world.root / "inputs.json").write_text(json.dumps(inputs))
            # Flutter uses the already installed SDK/deps. Preserve its normal home
            # for SDK discovery; all harness-owned private state stays under root.
            flutter_env = {**world.env, **{key: os.environ[key] for key in ["HOME", "LANG", "LC_ALL", "FLUTTER_ROOT", "PUB_CACHE", "JAVA_HOME", "ANDROID_HOME", "ANDROID_SDK_ROOT"] if key in os.environ}, "CROSS_STACK_INPUTS": str(world.root / "inputs.json")}
            child = subprocess.Popen([shutil.which("flutter"), "test", "--no-pub", "--concurrency=2", "--reporter=expanded", "test/unit/services/e2e/cross_stack/live_test.dart"], cwd=REPO, env=flutter_env, start_new_session=True)
            world.children["dart"] = child
            try:
                status = child.wait(timeout=300)
            except subprocess.TimeoutExpired:
                world.stop("dart", hard=True)
                raise TimeoutError("dart_scenarios_unknown")
            if status:
                receipt = world.root / "effects.json"
                if receipt.exists():
                    diagnostic = json.loads(receipt.read_text())
                    print(json.dumps({"stockErrors": diagnostic["errors"], "gatewayRequests": diagnostic.get("gatewayRequests", 0), "gatewayTrace": diagnostic.get("gatewayTrace", []), "errorLocations": diagnostic.get("errorLocations", [])}), flush=True)
                raise RuntimeError("dart_scenarios_failed")
            effects = json.loads((world.root / "effects.json").read_text())
            print(json.dumps({"stockErrors": effects["errors"], "stockMessages": len(effects["counts"]), "testToolEffects": len(effects["tools"]), "gatewayRequests": effects["gatewayRequests"], "clarifyAnswers": effects["answers"]}), flush=True)
            if effects["errors"] or effects["answers"] != 1 or any(n != 1 for n in effects["counts"].values()): raise RuntimeError("stock_effect_count_failed")
            if stock_env["CROSS_STACK_FULL_GATEWAY"] == "1" and (len(effects["tools"]) != 5 or any(n != 1 for n in effects["tools"].values()) or effects["gatewayRequests"] < 10): raise RuntimeError("gateway_tool_effect_count_failed")
            base_passed = True
        from runtime import run_runtime, APP_IDS
        if args.cases is None or set(args.cases.split(",")) & set(APP_IDS):
            app_cases = run_runtime(sys.modules[__name__], not args.transport_only and not blocked)
        if args.cases is None:
            from desktop_live import run_desktop
            app_cases = run_desktop() + app_cases
        run_faults(sys.modules[__name__], args.seed, selected, not args.transport_only and not blocked, fault_cases)
        if {case["id"] for case in fault_cases} != {case["id"] for case in selected} or any(case["status"] not in {"passed", "known_failure"} for case in fault_cases):
            raise RuntimeError("fault_verdicts_incomplete")
        passed = True
    finally:
        original = sys.exc_info()[1]
        errors = []
        cleanup = ([server.shutdown, server.server_close] if server else []) + [world.close]
        for operation in cleanup:
            try:
                operation()
            except Exception as error:
                errors.append(error)
        try:
            if passed and not errors: world.inspect_privacy()
        except Exception as error:
            errors.append(error)
        finally:
            # Private state includes disposable keys and QR. Never retain it in
            # a failure report. Keep the first failure if cleanup also fails.
            try:
                shutil.rmtree(world.root)
            except OSError as error:
                errors.append(error)
            passed = passed and not errors
            try:
                from runtime import APP_IDS
                app_requested = args.cases is None or bool(set(args.cases.split(",")) & set(APP_IDS))
                reported_app = app_cases or ([{"id": case, "status": "unknown", "reason": "production_app_runtime_not_qualified"} for case in APP_IDS] if app_requested else [])
                completed_faults = {case["id"] for case in fault_cases}
                reported_faults = fault_cases + [{"id": case["id"], "status": "unknown", "reason": "fault_case_not_run"} for case in selected if case["id"] not in completed_faults]
                write_report(report, passed, blocked, args.transport_only, seed=args.seed, fault_cases=reported_faults, base_ran=base_ran, selected_ids=set(args.cases.split(",")) if args.cases else None, baseline_passed=base_passed, app_cases=reported_app)
                print("CROSS_STACK REPORT: build/cross-stack/latest-result.json", flush=True)
            except OSError as error:
                errors.append(error)
                passed = False
            print(verdict(passed, blocked)[1] + f'; seed={args.seed}; fault_cases={len(fault_cases)}; known_failure={sum(case["status"] == "known_failure" for case in fault_cases)}', flush=True)
        if errors:
            print(f"CROSS_STACK CLEANUP/PRIVACY ERROR: {len(errors)}", file=sys.stderr)
            if original is None: raise ExceptionGroup("cleanup_or_privacy_failed", errors)
    return verdict(passed, blocked)[0]


if __name__ == "__main__":
    def interrupted(_signum, _frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupted)
    try:
        sys.exit(main())
    except (Exception, KeyboardInterrupt) as error:
        # Do not print exception text: libraries may include credentials/content.
        code = str(error) if isinstance(error, RuntimeError) and re.fullmatch(r"[a-z_]{1,64}", str(error)) else "local_check_incomplete"
        print(f"CROSS_STACK ERROR: {type(error).__name__}; code={code}", file=sys.stderr)
        sys.exit(1)
