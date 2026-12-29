# SPDX-License-Identifier: MIT
"""Warm sqlite3's verified shared output before invoking Dart or Flutter."""

import hashlib
import os
from pathlib import Path
import tempfile


# sqlite3 3.5.0 lib/src/hook/asset_hashes.dart. Keep in sync with pubspec.lock.
# Host Dart commands and the arm64 Android compiler qualification use these ABIs.
ASSETS = {
    "libsqlcipher.x64.linux.so":
        "187fb73216174f0583ed69841f373cc1e71871a39c097b32f775168848e1e84a",
    "libsqlcipher.arm64.android.so":
        "aab3ca747d6fd64ab20d6cea8de09009e2117d2943b5f0d577d8a371fa9f264b",
}


def seed_asset(cache, outputs, asset, digest, log=print):
    try:
        # Hash the exact bytes published, rather than trusting a mutable cache path.
        data = (cache / digest / "libsqlcipher.so").read_bytes()
        if hashlib.sha256(data).hexdigest() != digest:
            log(f"sqlite3-hook-seed: {asset} digest mismatch; normal download retained")
            return
        for output in outputs:
            destination = output / f"download-{digest[:8]}" / "libsqlcipher.so"
            destination.parent.mkdir(parents=True, exist_ok=True)
            # Atomic publication prevents concurrent hook readers seeing partial bytes.
            with tempfile.TemporaryDirectory(dir=destination.parent) as staging:
                temporary = Path(staging) / "libsqlcipher.so"
                temporary.write_bytes(data)
                temporary.replace(destination)
    except OSError:
        log(f"sqlite3-hook-seed: {asset} unavailable; normal download retained")
        return
    log(f"sqlite3-hook-seed: {asset} placed")


def main():
    cache = os.environ.get("RUNNER_TOOL_CACHE")
    if not cache:
        print("sqlite3-hook-seed: missing tool cache; normal download retained")
        return
    root = Path(__file__).resolve().parent.parent
    for asset, digest in ASSETS.items():
        seed_asset(
            Path(cache) / "unboundchat/sqlite3-hook-seed",
            [
                project / ".dart_tool/hooks_runner/shared/sqlite3/build"
                # The hosted harness preserves its independent warm hook cache.
                for project in (root, root / "build/cross-stack-hosted/flutter")
            ],
            asset,
            digest,
        )


if __name__ == "__main__":
    main()
