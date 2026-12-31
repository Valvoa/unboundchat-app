# SPDX-License-Identifier: MIT
"""Warm sqlite3's verified shared output before invoking Dart or Flutter."""

import fcntl
import hashlib
from http.client import HTTPException
import os
from pathlib import Path
import signal
import sys
import tempfile
import threading
import time
from urllib.request import urlopen


# sqlite3 3.5.0 lib/src/hook/asset_hashes.dart. Keep in sync with pubspec.lock.
# Host Dart commands and the arm64 Android compiler qualification use these ABIs.
# Setup runs before pub get, so the package may not be installed yet.
BASE_URL = "https://github.com/simolus3/sqlite3.dart/releases/download/sqlite3-3.5.0"
BUDGET_SECONDS = 10
DELAYS = (2, 5)
ASSETS = {
    "libsqlcipher.x64.linux.so":
        "187fb73216174f0583ed69841f373cc1e71871a39c097b32f775168848e1e84a",
    "libsqlcipher.arm64.android.so":
        "aab3ca747d6fd64ab20d6cea8de09009e2117d2943b5f0d577d8a371fa9f264b",
}


def download(asset):
    with urlopen(f"{BASE_URL}/{asset}", timeout=BUDGET_SECONDS) as response:
        if response.status != 200:
            raise OSError(f"HTTP {response.status}")
        return response.read()


def publish(destination, data):
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent) as staging:
        temporary = Path(staging) / destination.name
        temporary.write_bytes(data)
        temporary.replace(destination)


def cached_bytes(source, digest):
    try:
        data = source.read_bytes()
    except FileNotFoundError:
        return None
    return data if hashlib.sha256(data).hexdigest() == digest else None


def verified_bytes(source, asset, digest, delays):
    # A provisioned runner cache may be mounted read-only.
    data = cached_bytes(source, digest)
    if data is not None or delays is None:
        return data
    source.parent.mkdir(parents=True, exist_ok=True)
    while True:
        with (source.parent / ".lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            # A peer may have repaired the file during lock wait or backoff.
            data = cached_bytes(source, digest)
            if data is not None:
                return data
            if source.exists():
                print(f"sqlite3-hook-seed: {asset} discarding damaged cache")
                source.unlink()
            try:
                data = download(asset)
            except (OSError, HTTPException) as error:
                message = f"download failed: {error}"
                delay = next(delays, None)
                if delay is None:
                    raise OSError(message) from error
            else:
                if hashlib.sha256(data).hexdigest() != digest:
                    raise ValueError("download SHA-256 mismatch")
                publish(source, data)
                return data
        print(f"sqlite3-hook-seed: {asset} {message}, retrying in {delay}s", flush=True)
        time.sleep(delay)


def seed_asset(cache, outputs, asset, digest, delays):
    data = verified_bytes(cache / digest / "libsqlcipher.so", asset, digest, delays)
    if data is None:
        return False
    for output in outputs:
        publish(output / f"download-{digest[:8]}" / "libsqlcipher.so", data)
    print(f"sqlite3-hook-seed: {asset} placed")
    return True


class BudgetExpired(Exception):
    """The entire setup allowance elapsed, including lock waits and retries."""


def expire_budget(signum, frame):
    raise BudgetExpired(f"{BUDGET_SECONDS}s seed budget exhausted")


def warm_cache():
    cache = os.environ.get("RUNNER_TOOL_CACHE")
    if not cache:
        raise OSError("missing RUNNER_TOOL_CACHE")
    root = Path(__file__).resolve().parent.parent
    cache_dir = Path(cache) / "unboundchat/sqlite3-hook-seed"
    outputs = [
        project / ".dart_tool/hooks_runner/shared/sqlite3/build"
        for project in (root, root / "build/cross-stack-hosted/flutter")
    ]
    # Publish every warm hit before any lock or download can exhaust the budget.
    missing = []
    for asset, digest in ASSETS.items():
        if asset.endswith(".android.so") and os.getenv("GITHUB_JOB") != "android_native":
            continue
        try:
            if not seed_asset(cache_dir, outputs, asset, digest, delays=None):
                missing.append((asset, digest))
        except (OSError, ValueError) as error:
            warn(f"{asset}: {error}")

    if not missing:
        return
    watchdog = threading.Timer(BUDGET_SECONDS + 2, leave)
    watchdog.daemon = True
    watchdog.start()
    delays = iter(DELAYS)
    try:
        for asset, digest in missing:
            try:
                seed_asset(cache_dir, outputs, asset, digest, delays)
            except (OSError, ValueError) as error:
                warn(f"{asset}: {error}")
    finally:
        watchdog.cancel()


def warn(error):
    print(f"::warning::sqlite3-hook-seed: {error}; normal download retained",
          file=sys.stderr)


def leave():
    # Native name resolution defers Python signal handlers. Exiting also frees
    # the cache lock, and unpublished files were never renamed into place.
    print(f"::warning::sqlite3-hook-seed: stopped after {BUDGET_SECONDS + 2}s; "
          "normal download retained", file=sys.stderr, flush=True)
    os._exit(0)


def main():
    # A socket timeout alone resets on every read. Bound the complete Linux
    # setup step while allowing a progressing response the entire allowance.
    signal.signal(signal.SIGALRM, expire_budget)
    signal.alarm(BUDGET_SECONDS)
    try:
        warm_cache()
    # RuntimeError: the runner has no room for another thread.
    except (BudgetExpired, OSError, RuntimeError, ValueError) as error:
        warn(error)
    finally:
        signal.alarm(0)


if __name__ == "__main__":
    main()
