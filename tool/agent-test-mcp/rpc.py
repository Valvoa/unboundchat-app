# SPDX-License-Identifier: MIT
"""Compatibility shim — defers to `client.py --params-file`.

Kept so existing call sites that use `python rpc.py <method> [params-file]`
keep working. New callers should use client.py directly.
"""
from __future__ import annotations

import subprocess
import sys
from pathlib import Path


def main() -> int:
    if len(sys.argv) < 2:
        print("usage: rpc.py <method> [params-file]")
        return 1
    client = Path(__file__).with_name("client.py")
    cmd = [sys.executable, str(client), sys.argv[1]]
    if len(sys.argv) >= 3:
        cmd += ["--params-file", sys.argv[2]]
    return subprocess.call(cmd)


if __name__ == "__main__":
    sys.exit(main())
