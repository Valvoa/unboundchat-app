# SPDX-License-Identifier: MIT
"""Exact Supabase task inventory/adapter; no scheduler or local-stack dependency.

Run from the checkout root. --list emits the complete JSON inventory, including
argv selectors. --verify-inventory rejects missing, duplicate or altered tasks.
Typecheck uses deno test --cached-only --frozen --no-run. Deno dependencies
must already be cached; the adapter never installs packages.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

from run_postgres_tests import TESTS

ROOT = Path(__file__).resolve().parents[2]
ADAPTER = "tool/ci/run_supabase_tasks.py"


def inventory(root=ROOT):
    functions = root / "supabase/functions"
    # These are the same recursive globs as deno task check/test. Each test file
    # is a minimal batch, so a planner can group them without hidden membership.
    sources = sorted(p.relative_to(functions).as_posix()
                     for p in functions.glob("**/*.ts"))
    tests = [p for p in sources if p.endswith("_test.ts")]
    if not tests:
        raise ValueError("empty Deno test inventory")
    entries = [{"id": "typecheck", "files": sources}]
    entries += [{"id": "deno:" + p, "files": [p]} for p in tests]
    entries += [{"id": "postgres:" + p, "files": ["test/postgres/" + p]}
                for p in TESTS]
    for entry in entries:
        entry["command"] = ["python3", ADAPTER, "--task", entry["id"]]
    return entries


def validate_inventory(candidate, expected):
    # List equality also rejects duplicate selectors and changed file ownership.
    if candidate != expected:
        raise ValueError("inventory differs: missing, duplicate, unknown or altered task")


def execute(task, root=ROOT):
    identity = task["id"]
    if identity.startswith("postgres:"):
        return subprocess.call(
            [sys.executable, str(root / "tool/ci/run_postgres_tests.py"),
             "--require-pg16", "--test", identity.removeprefix("postgres:")], cwd=root)
    # Keep caches and all generated state inside this worktree. Callers may seed
    # this cache from preprovisioned inputs before running; no network fetches.
    cache = root / "build/supabase-deno-cache"
    cache.mkdir(parents=True, exist_ok=True)
    env = {**os.environ, "DENO_DIR": str(cache)}
    if identity == "typecheck":
        command = ["deno", "test", "--cached-only", "--frozen", "--no-run",
                   *task["files"]]
    else:
        command = ["deno", "test", "--cached-only", "--allow-read", "--allow-env",
                   "--allow-sys=osRelease", *task["files"]]
    return subprocess.call(command, cwd=root / "supabase/functions", env=env)


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--list", action="store_true")
    mode.add_argument("--verify-inventory", type=Path)
    mode.add_argument("--task")
    mode.add_argument("--tasks", help="Comma-separated exact Deno selectors, one native run")
    args = parser.parse_args(arguments)
    try:
        tasks = inventory()
        if args.list:
            print(json.dumps(tasks, indent=2))
            return 0
        if args.verify_inventory:
            validate_inventory(json.loads(args.verify_inventory.read_text()), tasks)
            print(f"Supabase inventory: PASS (tasks={len(tasks)} native={len(TESTS)})")
            return 0
        if args.tasks is not None:
            ids = args.tasks.split(',')
            selected = [t for t in tasks if t['id'] in ids]
            if (len(ids) != len(set(ids)) or len(selected) != len(ids)
                    or any(not name.startswith('deno:') for name in ids)):
                raise ValueError('invalid Deno batch')
            return execute({'id': 'deno:batch',
                            'files': [f for t in selected for f in t['files']]})
        selected = [t for t in tasks if t["id"] == args.task]
        if not selected:
            raise ValueError("unknown task selector")
        return execute(selected[0])
    except (OSError, ValueError):
        print("Supabase task: FAIL (reason=inventory_or_launch)", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
