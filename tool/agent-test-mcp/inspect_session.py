# SPDX-License-Identifier: MIT
"""Inspect a completed agent-test session directory.

Usage:
    python tool/agent-test-mcp/inspect_session.py build/agent-test/sessions/<id>/

Prints the manifest summary, the findings (if any), the last few errors,
and a compact session.jsonl timeline. Read-only.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

# Windows consoles default to cp1251/cp866; the box-drawing characters
# below cannot be encoded there and crash with UnicodeEncodeError.
if sys.stdout.encoding and sys.stdout.encoding.lower() != "utf-8":
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")


def _load_jsonl(path: Path) -> list[dict]:
    if not path.exists():
        return []
    out: list[dict] = []
    with path.open("r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                out.append(json.loads(line))
            except json.JSONDecodeError:
                pass
    return out


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: python tool/agent-test-mcp/inspect_session.py "
              "<session-dir>", file=sys.stderr)
        return 1
    root = Path(sys.argv[1]).resolve()
    if not root.is_dir():
        print(f"not a directory: {root}", file=sys.stderr)
        return 1

    print(f"Session: {root.name}")
    print(f"Path:    {root}")
    print()

    manifest_path = root / "manifest.json"
    if manifest_path.exists():
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        print("── Manifest ───────────────────────────────")
        print(f"  startedAt   : {manifest.get('startedAt')}")
        print(f"  endedAt     : {manifest.get('endedAt')}")
        print(f"  duration    : {manifest.get('durationSeconds')} s")
        print(f"  crashed     : {manifest.get('crashed')}")
        print(f"  tokensUsed  : {manifest.get('tokensUsed')} / "
              f"{manifest.get('tokenCap')}")
        counts = manifest.get("counts", {})
        for k, v in counts.items():
            print(f"  {k:<12}: {v}")
    else:
        print("(no manifest.json — session may have crashed before stop)")

    findings = _load_jsonl(root / "findings.jsonl")
    print()
    print(f"── Findings ({len(findings)}) ───────────────")
    for f in findings:
        print(f"  [{f.get('severity')}] {f.get('area')}: {f.get('description')}")
        repro = f.get("repro") or []
        for step in repro:
            print(f"      - {step}")

    err_path = root / "errors.log"
    if err_path.exists():
        print()
        print("── Last errors ────────────────────────────")
        text = err_path.read_text(encoding="utf-8", errors="replace")
        chunks = text.split("---\n")
        for chunk in chunks[-3:]:
            chunk = chunk.strip()
            if chunk:
                print(chunk[:800])
                print()

    timeline = _load_jsonl(root / "session.jsonl")
    if timeline:
        print(f"── Timeline ({len(timeline)} events, last 20) ────")
        for entry in timeline[-20:]:
            kind = entry.get("kind")
            payload = entry.get("payload", {})
            ts = entry.get("ts", "")[11:19]
            if kind == "command":
                print(f"  {ts}  cmd  {payload.get('method')}")
            elif kind == "response":
                ok = "ok " if payload.get("ok") else "ERR"
                print(f"  {ts}  {ok}  {payload.get('method')}")
            elif kind == "observation":
                print(f"  {ts}  obs  route={payload.get('route')} "
                      f"tree={payload.get('treeBytes')}B")
            elif kind == "error":
                print(f"  {ts}  ERR  {payload.get('label')}")
            else:
                print(f"  {ts}  {kind}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
