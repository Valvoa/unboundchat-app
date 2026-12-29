#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Prepare the exact historical handler for an offline cache burst comparison.

Run this script, then:
  deno test --config supabase/functions/deno.json --cached-only --frozen \
    --allow-read --allow-env --allow-sys=osRelease \
    tool/benchmarks/model_catalog_burst_test.ts

Only ignored build fixtures are written. No fetch, dependency resolution,
provider calls or configuration changes are performed. Historical relative
imports use the same current locked implementations as the measured handler.
"""
import hashlib
import json
from pathlib import Path
import re
import subprocess

BASELINE_COMMIT = "981c7f9fe19061ae78c66b79e4fcf6fee53584b8"
BASELINE_PATH = "supabase/functions/free-tier-proxy/index.ts"
BASELINE_SHA256 = "8906bbf7fba43a9bd2b61cdf9a610342f839802241c8f49170a7bbed63fb12e3"


def main():
    root = Path(__file__).resolve().parents[2]
    original = subprocess.check_output(
        ["git", "show", BASELINE_COMMIT + ":" + BASELINE_PATH], cwd=root
    )
    if hashlib.sha256(original).hexdigest() != BASELINE_SHA256:
        raise RuntimeError("Historical baseline bytes do not match the audited commit")
    directory = root / "build/cloud-catalog-benchmark-20261002"
    directory.mkdir(parents=True, exist_ok=True)
    executable = re.sub(
        r'from "(\./[^\"]+)"',
        lambda match: 'from "' + (root / BASELINE_PATH).parent.joinpath(
            match.group(1)
        ).resolve().as_uri() + '"',
        original.decode(),
    )
    (directory / "index-before-original.ts").write_bytes(original)
    (directory / "index-before.ts").write_text(executable)
    receipt = {
        "originalCommit": BASELINE_COMMIT,
        "originalPath": BASELINE_PATH,
        "originalSha256": BASELINE_SHA256,
        "executionCopySha256": hashlib.sha256(executable.encode()).hexdigest(),
        "transformation": "Only relative module specifiers resolve against the current package; original handler/cache algorithm retained. Same locked SDK/dependency implementations for both variants.",
        "baselineUrl": (directory / "index-before.ts").as_uri(),
    }
    (directory / "source-manifest.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print(json.dumps(receipt))


if __name__ == "__main__":
    main()
