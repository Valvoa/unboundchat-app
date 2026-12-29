# SPDX-License-Identifier: MIT
"""Enroll stock Hermes once, keeping enrollment capabilities out of Compose logs."""
import json
import os
from pathlib import Path
import subprocess
import sys

CONFIG = "/etc/unbound/config.json"
HERMES_DIR = Path("/home/agent/.hermes")
PENDING = Path("/data/dev-enrollment.pending")


class SetupError(Exception):
    pass


def event(code, **fields):
    print(json.dumps({"code": code, **fields}), flush=True)


def command(argv, *, env=None):
    # Stock CLI output can include enrollment material. Never inherit its pipes.
    result = subprocess.run(argv, env=env, capture_output=True, timeout=60)
    if result.returncode:
        raise SetupError("dev_child_failed")
    return result.stdout


def status():
    return json.loads(command([
        "unbound-connector", "status", "--json", "--config", CONFIG,
    ]))


def credentials(home):
    path = home / ".env"
    if not path.exists():
        return {}
    return {
        key.strip(): value.strip().strip("\"'")
        for line in path.read_text().splitlines()
        if "=" in line and not line.lstrip().startswith("#")
        for key, value in [line.split("=", 1)]
    }


def prepare(home=HERMES_DIR, pending=PENDING):
    if not os.environ.get("OPENROUTER_API_KEY", "").strip():
        raise SetupError("dev_model_key_required")
    if pending.exists():
        # A lost enroll response may already have consumed the one-time grant.
        raise SetupError("dev_enrollment_outcome_unknown")
    bindings = status()["bindings"]
    saved = credentials(home)
    if saved.get("GATEWAY_RELAY_SECRET"):
        if not any(b["id"] == saved.get("GATEWAY_RELAY_ID") and b["profile"] == "default" for b in bindings):
            raise SetupError("dev_binding_mismatch")
        return
    if bindings:
        raise SetupError("dev_existing_binding_requires_recovery")
    # The marker is deliberately retained after any uncertain mutation.
    with pending.open("x") as marker:
        marker.write("Enrollment pending; inspect state before retrying.\n")
    created = json.loads(command([
        "unbound-connector", "bindings", "add", "default", "--json",
        "--config", CONFIG,
    ]))
    command(["hermes", *created["hermesEnrollArgs"]], env={
        **os.environ, **created.get("hermesEnrollEnv", {}),
    })
    if not credentials(home).get("GATEWAY_RELAY_SECRET"):
        raise SetupError("dev_enrollment_credentials_missing")
    pending.unlink()


def main():
    os.umask(0o077)
    if sys.argv[1:] == ["--health"]:
        saved = credentials(HERMES_DIR)
        return 0 if any(
            b["id"] == saved.get("GATEWAY_RELAY_ID") and b["hermesConnected"]
            for b in status()["bindings"]
        ) else 1
    event("dev.enroll.started")
    prepare()
    config = HERMES_DIR / "config.yaml"
    if not config.exists():
        # JSON is a YAML subset and safely quotes an operator-selected model.
        config.write_text(json.dumps({
            "model": {"default": os.environ.get("DEV_HERMES_MODEL", "anthropic/claude-sonnet-4.5"), "provider": "openrouter"},
            "terminal": {"backend": "local", "cwd": "/workspace"},
        }) + "\n")
    event("dev.enroll.ok")
    os.execvp("hermes", ["hermes", "gateway", "run"])


def run():
    try:
        return main()
    except (SetupError, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        timed_out = isinstance(error, subprocess.TimeoutExpired)
        event("dev.enroll.timedOut" if timed_out else "dev.enroll.failed",
              errorCode=str(error) if isinstance(error, SetupError) else "dev_enrollment_outcome_unknown" if timed_out else "dev_setup_failed",
              errorRuntimeType=type(error).__name__)
        return 1


if __name__ == "__main__":
    sys.exit(run())
