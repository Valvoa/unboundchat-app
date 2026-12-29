# SPDX-License-Identifier: MIT
"""Run the app runtime in a fresh world, separate from protocol attack probes."""
import json
import os
import shutil
import subprocess
import threading
from http.server import ThreadingHTTPServer
from faults.control import ControlHandler


APP_IDS = ["APP_PAIRING", "APP_TEXT", "APP_EVENTS_AFTER", "APP_PROMPT", "APP_HEADLESS_PREVIEW", "APP_INTERRUPTED", "APP_RESTART", "APP_STOP", "APP_MEDIA"]

def run_runtime(runner, full_gateway):
    runner.machine_guard()
    world = runner.World()
    server = None
    try:
        world.relay()
        world.start("witness", [shutil.which("bun"), "--no-env-file", "test/cross_stack/witness.ts", str(world.root), str(world.witness_port)])
        world.wait("witness", lambda: (world.root / "witness.json").exists())
        world.connector()
        stock_env = {**world.env, "PYTHONPATH": str(runner.HERMES), "PYTHONUNBUFFERED": "1", "CROSS_STACK_FULL_GATEWAY": "1" if full_gateway else "0"}

        def stock():
            (world.root / "stock-ready").unlink(missing_ok=True)
            world.start("stock", [str(runner.PYTHON), str(runner.REPO / "test/cross_stack/stock.py"), str(world.root), str(world.connector_port)], stock_env)
            world.wait("stock", lambda: (world.root / "stock-ready").exists())

        oracle = subprocess.run([shutil.which("bun"), "--no-env-file", "test/cross_stack/preview_rules.ts", str(world.root)], cwd=runner.REPO, env=world.env)
        if oracle.returncode:
            raise RuntimeError("preview_oracle_failed")
        stock()

        class Control(ControlHandler):
            def do_POST(self):
                try:
                    self.read_json()
                    if self.path != "/stock-restart":
                        self.send_error(404)
                        return
                    world.stop("stock", hard=True)
                    stock()
                    self.json_response(200, {"restarted": True})
                except (OSError, ValueError, RuntimeError, TimeoutError):
                    self.json_response(503, {"code": "restart_unknown"})

        server = ThreadingHTTPServer(("127.0.0.1", 0), Control)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        inputs = {"root": str(world.root), "relay": world.url, "control": f"http://127.0.0.1:{world.control_port}", "supervisor": f"http://127.0.0.1:{server.server_port}"}
        (world.root / "inputs.json").write_text(json.dumps(inputs))
        env = {**world.env, **{k: os.environ[k] for k in ["HOME", "LANG", "LC_ALL", "FLUTTER_ROOT", "PUB_CACHE", "JAVA_HOME", "ANDROID_HOME", "ANDROID_SDK_ROOT"] if k in os.environ}, "CROSS_STACK_INPUTS": str(world.root / "inputs.json")}
        child = subprocess.Popen([shutil.which("flutter"), "test", "--no-pub", "--concurrency=2", "--reporter=expanded", "test/unit/services/e2e/cross_stack/runtime_test.dart"], cwd=runner.REPO, env=env, start_new_session=True)
        world.children["dart"] = child
        if child.wait(timeout=600):
            with world.http.open(inputs["control"] + "/diagnostics", timeout=5) as response:
                print("CROSS_STACK APP CODES: " + json.dumps(json.load(response)), flush=True)
            receipt = world.root / "effects.json"
            if receipt.exists():
                effects = json.loads(receipt.read_text())
                print(json.dumps({"stockErrors": effects["errors"], "stockMessages": len(effects["counts"]), "errorLocations": effects["errorLocations"]}), flush=True)
            raise RuntimeError("app_runtime_scenarios_failed")
        effects = json.loads((world.root / "effects.json").read_text())
        if effects["errors"] or not effects["counts"] or any(n != 1 for n in effects["counts"].values()):
            raise RuntimeError("app_runtime_effects_failed")
        with world.http.open(inputs["control"] + "/state", timeout=5) as response:
            state = json.load(response)
        if len(state["actions"]) != 9 or any(action["state"] != "acknowledged" for action in state["actions"]):
            raise RuntimeError("app_runtime_action_receipts_incomplete")
        if len(effects["counts"]) != 8 or effects["answers"] != 1 or (full_gateway and (len(effects["tools"]) != 3 or any(n != 1 for n in effects["tools"].values()))):
            raise RuntimeError("app_runtime_stock_receipts_incomplete")
        world.inspect_privacy()
        cases = [{"id": case, "status": "passed", "reason": "production_app_runtime_assertions_passed"} for case in APP_IDS]
        cases[-1].update(acceptedCount=len(state["actions"]), stockMessages=len(effects["counts"]), clarifyAnswers=effects["answers"])
        return cases
    finally:
        try:
            if server:
                server.shutdown()
                server.server_close()
        finally:
            try:
                world.close()
            finally:
                shutil.rmtree(world.root)
