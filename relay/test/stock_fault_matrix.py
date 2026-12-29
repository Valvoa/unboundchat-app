# SPDX-License-Identifier: MIT
"""Run the complete stock proof with one loss per reached call site, per phase.

No gate retry: each phase is an independent fault experiment. A phase fails on
any failed proof, missing injection, or missing settlement. Logs remain private
under the caller's worktree artifact directory. At most one proof runs here.
"""
import argparse
import json
import os
from pathlib import Path
import signal
import subprocess


def stop_owned_proof(child):
    """Terminate the owned session group and join its original child."""
    if child.poll() is not None:
        return
    if type(child.pid) is not int or child.pid <= 1:
        # 0, 1, negatives, bool and mocks are never a group this script owns:
        # send nothing and join as if the group were already gone.
        child.wait(timeout=5)
        return
    try:
        os.killpg(child.pid, signal.SIGTERM)
    except ProcessLookupError:
        child.wait(timeout=5)
        return
    try:
        child.wait(timeout=10)
    except subprocess.TimeoutExpired:
        os.killpg(child.pid, signal.SIGKILL)
        child.wait(timeout=5)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--artifacts", type=Path, required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    destination = args.artifacts.resolve()
    if not destination.is_relative_to(root):
        raise ValueError("stock_matrix_artifacts_outside_worktree")
    destination.mkdir(parents=True, exist_ok=True, mode=0o700)
    reports = []
    for phase in ("before", "after"):
        log = destination / (phase + ".log")
        with log.open("w") as output:
            os.chmod(log, 0o600)
            child = subprocess.Popen(["bash", "test/run-stock-hermes.sh"], cwd=root / "relay",
                env={**os.environ, "UNBOUND_STOCK_LOSS": phase + ":all"},
                stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
            try:
                code = child.wait(timeout=1200)
            finally:
                stop_owned_proof(child)
        lines = log.read_text().splitlines()
        summaries = [json.loads(line) for line in lines if line.startswith('{"qualification": "stock_mutation_coverage"')]
        if code or len(summaries) != 1:
            raise AssertionError(f"stock_fault_matrix_failed phase={phase} exit={code} log={log}")
        report = summaries[0]
        if report["reached"] != report["injected"] or report["unreached"]:
            raise AssertionError(f"stock_fault_matrix_coverage_incomplete phase={phase} report={report}")
        reports.append(report)
        print(f"PASS: stock fault matrix {phase}: {len(report['injected'])} call sites settled", flush=True)
    (destination / "summary.json").write_text(json.dumps(reports, indent=2) + "\n")
    print("PASS: stock fault matrix before/after complete")


if __name__ == "__main__":
    main()
