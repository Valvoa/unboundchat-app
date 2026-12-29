# SPDX-License-Identifier: MIT
"""Single-call CLI client for the UnboundChat DebugControlServer.

Sends one JSON-RPC frame over the WebSocket and prints the result as JSON
on stdout. Designed for shell-driven test orchestration — the slash
command and ad-hoc debugging both use this rather than going through MCP.

Exit codes:
  0  success (response printed as JSON)
  1  network / protocol error
  2  the Flutter side returned an error frame (still printed as JSON
     so callers can read the .error.code)

Examples:
  python client.py app.observe
  python client.py app.tap '{"by":"text","value":"Settings"}'
  python client.py app.start '{"reset": true}' --port 8765
  python client.py app.tap --params-file params.json    # avoids PowerShell quoting
"""
from __future__ import annotations

import argparse
import asyncio
import json
import math
import sys
from pathlib import Path
from typing import Any

import websockets

# Windows consoles default to cp1251/cp866 which cannot encode the JSON
# response if it contains non-ASCII characters. Reconfigure to UTF-8 so
# callers that pipe stdout don't crash mid-response.
if sys.stdout.encoding and sys.stdout.encoding.lower() != "utf-8":
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")


def response_timeout(
    method: str, params: dict[str, Any], override: float | None = None,
) -> float:
    """Transport budget includes time for Flutter to report its own deadline."""
    if override is not None:
        if not math.isfinite(override) or override <= 0:
            raise ValueError("timeout must be finite and positive")
        return override
    if method in ("app.forceSync", "app.waitFor"):
        default_ms = 30000 if method == "app.forceSync" else 10000
        allowance = params.get("timeoutMs", default_ms)
        if isinstance(allowance, (int, float)) and math.isfinite(allowance):
            return max(15.0, int(allowance) / 1000 + 15.0)
    if method == "app.rapidTap":
        count = params.get("count", 3)
        delay = params.get("delayMs", 50)
        if all(isinstance(v, (int, float)) and math.isfinite(v)
               for v in (count, delay)):
            return max(15.0, max(0, count) * max(0, delay) / 1000 + 15.0)
    # Account operations and backup I/O have no protocol-level allowance.
    # Give them a conservative bound; callers can explicitly allow more.
    return 120.0


async def call(
    port: int, method: str, params: dict[str, Any], timeout: float | None = None,
) -> int:
    timeout = response_timeout(method, params, timeout)
    url = f"ws://127.0.0.1:{port}"
    try:
        async with websockets.connect(url, max_size=10 * 1024 * 1024) as ws:
            await ws.send(json.dumps({
                "id": 1,
                "method": method,
                "params": params,
            }))
            raw = await asyncio.wait_for(ws.recv(), timeout=timeout)
    except asyncio.TimeoutError:
        print(json.dumps({"error": {
            "code": "response_timeout",
            "message": "Response deadline exceeded; operation outcome is unknown. "
                       "Reconcile application state before retrying.",
        }}))
        return 1
    except (OSError, websockets.WebSocketException) as e:
        print(json.dumps({"error": {"code": "transport", "message": str(e)}}))
        return 1

    try:
        frame = json.loads(raw)
    except json.JSONDecodeError as e:
        print(json.dumps({"error": {"code": "bad_json", "message": str(e)}}))
        return 1

    print(json.dumps(frame, indent=2))
    return 2 if "error" in frame else 0


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Single-call CLI for the UnboundChat agent-test WebSocket",
    )
    parser.add_argument("method", help="RPC method name, e.g. app.observe")
    parser.add_argument(
        "params",
        nargs="?",
        default="{}",
        help="JSON-encoded params object (default {}). "
             "Use --params-file to bypass shell-quoting issues.",
    )
    parser.add_argument(
        "--params-file",
        help="Read JSON params from a file instead of the command line. "
             "Avoids PowerShell 5.1's brittle quoting for native commands.",
    )
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--timeout", type=float, default=None,
                        help="Response deadline in seconds (default: operation allowance plus overhead)")
    args = parser.parse_args()
    if args.timeout is not None and (not math.isfinite(args.timeout) or args.timeout <= 0):
        parser.error("--timeout must be finite and positive")

    if args.params_file:
        try:
            params = json.loads(
                Path(args.params_file).read_text(encoding="utf-8"),
            )
        except (json.JSONDecodeError, OSError) as e:
            print(json.dumps(
                {"error": {"code": "bad_params", "message": str(e)}},
            ))
            return 1
    else:
        try:
            params = json.loads(args.params)
        except json.JSONDecodeError as e:
            print(json.dumps(
                {"error": {"code": "bad_params", "message": str(e)}},
            ))
            return 1

    if not isinstance(params, dict):
        print(json.dumps(
            {"error": {"code": "bad_params",
                       "message": "params must be a JSON object"}},
        ))
        return 1

    return asyncio.run(call(args.port, args.method, params, args.timeout))


if __name__ == "__main__":
    sys.exit(main())
