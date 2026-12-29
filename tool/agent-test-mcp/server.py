# SPDX-License-Identifier: MIT
"""MCP bridge for the UnboundChat agent-test harness.

Connects to the Flutter-hosted DebugControlServer via WebSocket and exposes
each RPC method as a model-callable MCP tool. The Flutter app is the source
of truth for protocol semantics, screenshots, and the per-session log; this
process is a thin translator so the driving agent never speaks WS directly.

Run via scripts/run_agent_test.ps1; that wrapper handles env loading and
starts the Flutter binary first.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import sys
import time
from typing import Any, Optional

import websockets
from mcp.server import Server
from mcp.server.stdio import stdio_server
from mcp.types import TextContent, Tool

from client import response_timeout


def bridge_event(
    outcome: str, request_id: int, started: float,
    error: BaseException | None = None,
) -> None:
    # stderr belongs to the harness; stdout is reserved for MCP frames.
    fields = {"event": f"bridge.request.{outcome}", "requestId": request_id,
              "elapsedMs": int((time.monotonic() - started) * 1000)}
    codes = {"timedOut": "response_timeout", "cancelled": "request_cancelled",
             "failed": "request_error", "discarded": "response_id_mismatch"}
    if outcome in codes:
        fields["errorCode"] = codes[outcome]
    if error is not None:
        fields["errorType"] = type(error).__name__
    print(json.dumps(fields), file=sys.stderr)


class FlutterBridge:
    """Single-flight JSON-RPC client over a persistent WebSocket."""

    def __init__(self, port: int) -> None:
        self.port = port
        self._ws: Optional[websockets.WebSocketClientProtocol] = None
        self._next_id = 0
        self._lock = asyncio.Lock()

    async def connect(self) -> None:
        url = f"ws://127.0.0.1:{self.port}"
        self._ws = await websockets.connect(url, max_size=10 * 1024 * 1024)
        print(f"[mcp] connected to {url}", file=sys.stderr)

    async def call(self, method: str, params: dict[str, Any]) -> dict[str, Any]:
        async with self._lock:
            if self._ws is None:
                raise RuntimeError("WebSocket not connected")
            self._next_id += 1
            req_id = self._next_id
            started = time.monotonic()
            bridge_event("started", req_id, started)
            try:
                await self._ws.send(json.dumps({
                    "id": req_id,
                    "method": method,
                    "params": params,
                }))
                frame = await asyncio.wait_for(
                    self._receive(req_id, started),
                    timeout=response_timeout(method, params),
                )
            except asyncio.TimeoutError as error:
                bridge_event("timedOut", req_id, started, error)
                raise TimeoutError(
                    "Response deadline exceeded; operation outcome is unknown. "
                    "Reconcile application state before retrying."
                ) from error
            except asyncio.CancelledError as error:
                bridge_event("cancelled", req_id, started, error)
                raise
            except (OSError, websockets.WebSocketException, ValueError, TypeError) as error:
                bridge_event("failed", req_id, started, error)
                raise
        if "error" in frame:
            err = frame["error"]
            error = RuntimeError(f"{err.get('code')}: {err.get('message')}")
            bridge_event("failed", req_id, started, error)
            raise error
        bridge_event("ok", req_id, started)
        return frame.get("result", {})

    async def _receive(self, request_id: int, started: float) -> dict[str, Any]:
        while True:
            frame = json.loads(await self._ws.recv())
            if not isinstance(frame, dict):
                raise ValueError("Invalid response frame")
            if frame.get("id") == request_id:
                return frame
            # recv cancellation is safe in websockets. A cancelled or timed-out
            # operation may still complete in Flutter: never replay it, and
            # never attribute its late reply to a subsequent request. The outer
            # deadline bounds the entire loop, including discarded replies.
            bridge_event("discarded", request_id, started)

    async def close(self) -> None:
        if self._ws is not None:
            await self._ws.close()
            self._ws = None


# ───── Tool registry ─────

# Each entry: (mcp tool name, flutter method, description, JSON Schema for input).
# The schema is intentionally permissive — keeping the wire protocol stable
# is the Flutter side's job, the bridge just forwards.
TOOLS: list[tuple[str, str, str, dict[str, Any]]] = [
    ("app_start", "app.start",
     "Open a session and return its ID. Optionally tag the session with a v2 scenario name "
     "and override the default token cap.", {
        "type": "object",
        "properties": {
            "reset": {"type": "boolean"},
            "tokenCap": {"type": "integer"},
            "scenario": {
                "type": "string",
                "description": "v2 scenario tag — e.g. chat-depth, settings-deep, sync-lifecycle, folders-deep, adversarial",
            },
        },
    }),
    ("app_stop", "app.stop", "Close the session, write manifest.json.", {
        "type": "object", "properties": {},
    }),
    ("app_observe", "app.observe",
     "Snapshot route, filtered widget tree, screenshot path, and token usage.", {
        "type": "object",
        "properties": {
            "includeTree": {"type": "boolean", "default": True},
            "includeScreenshot": {"type": "boolean", "default": True},
        },
    }),
    ("app_tap", "app.tap",
     "Tap a widget by key, visible text, semanticLabel, or coords ('x,y'). "
     "Prefer semanticLabel over coords for any widget with an a11y label.", {
        "type": "object",
        "required": ["by", "value"],
        "properties": {
            "by": {"type": "string",
                   "enum": ["key", "text", "semanticLabel", "coords"]},
            "value": {"type": "string"},
        },
    }),
    ("app_type", "app.type",
     "Insert text into the focused EditableText. submit:true fires onSubmitted.", {
        "type": "object",
        "required": ["text"],
        "properties": {
            "text": {"type": "string"},
            "submit": {"type": "boolean"},
        },
    }),
    ("app_key", "app.key",
     "Synthesize a hardware key (enter, escape, tab, backspace, delete, arrow*).", {
        "type": "object",
        "required": ["key"],
        "properties": {"key": {"type": "string"}},
    }),
    ("app_scroll", "app.scroll", "Scroll at a logical-pixel position by delta.", {
        "type": "object",
        "required": ["at", "delta"],
        "properties": {
            "at": {
                "type": "object",
                "properties": {"x": {"type": "number"}, "y": {"type": "number"}},
            },
            "delta": {
                "type": "object",
                "properties": {"x": {"type": "number"}, "y": {"type": "number"}},
            },
        },
    }),
    ("app_route", "app.route", "Push a named route on the root navigator.", {
        "type": "object",
        "required": ["name"],
        "properties": {"name": {"type": "string"}},
    }),
    ("app_read", "app.read",
     "Read whitelisted provider state, Drift table rows, prefs, or configured-provider names.", {
        "type": "object",
        "properties": {
            "provider": {"type": "string"},
            "dbTable": {"type": "string"},
            "limit": {"type": "integer"},
            "prefKey": {"type": "string"},
            "secureStorageNames": {"type": "boolean"},
        },
    }),
    ("app_network_record", "app.networkRecord",
     "Toggle verbose network capture for the next N requests.", {
        "type": "object",
        "properties": {
            "verbose": {"type": "boolean"},
            "forNextRequests": {"type": "integer"},
        },
    }),
    ("app_clear_state", "app.clearState",
     "Wipe Drift tables and SharedPreferences. Does NOT delete SecureStorage.", {
        "type": "object", "properties": {},
    }),
    ("app_cleanup_remote_state", "app.cleanupRemoteState",
     "Wipe all Supabase rows the session created and verify the wipe by re-querying. "
     "Returns deletedCounts + verified flag. Auto-runs at app.stop if not called explicitly.", {
        "type": "object", "properties": {},
    }),
    ("app_report_finding", "app.reportFinding", "Append a finding to findings.jsonl.", {
        "type": "object",
        "required": ["severity", "area", "description"],
        "properties": {
            "severity": {"type": "string", "enum": ["minor", "major", "critical"]},
            "area": {"type": "string"},
            "description": {"type": "string"},
            "repro": {"type": "array", "items": {"type": "string"}},
            "snapshotPath": {"type": "string"},
        },
    }),
    # ───── v2 additions ─────
    ("app_set_scenario", "app.setScenario",
     "Set the active scenario tag. Subsequent step entries inherit this until changed or cleared (pass null to clear).", {
        "type": "object",
        "properties": {"name": {"type": ["string", "null"]}},
    }),
    ("app_record_invariant", "app.recordInvariant",
     "Buffer an invariant result. The next step entry collects all buffered invariants. "
     "Use this to verify expected state after every relevant action — pass/fail counts surface in manifest.json.", {
        "type": "object",
        "required": ["name", "status"],
        "properties": {
            "name": {"type": "string", "description": "stable id, e.g. messages.modelId == active_model"},
            "status": {"type": "string", "enum": ["pass", "fail", "skip"]},
            "expected": {},
            "actual": {},
            "details": {"type": "string"},
        },
    }),
    ("app_read_log_slice", "app.readLogSlice",
     "Read a slice of redacted app.log lines from the in-memory ring buffer. "
     "Use after every mutating step to classify whether the action was visibly logged with enough context.", {
        "type": "object",
        "properties": {
            "fromStepNumber": {"type": "integer"},
            "toStepNumber": {"type": "integer"},
            "maxLines": {"type": "integer", "default": 200},
        },
    }),
    ("app_report_logging_suggestion", "app.reportLoggingSuggestion",
     "Append a logging-audit entry to logging-suggestions.jsonl. File this when a log line was missing, vague, swallowed, or absent at a state transition.", {
        "type": "object",
        "required": ["location", "trigger", "suggested_log", "severity"],
        "properties": {
            "location": {"type": "string", "description": "file:line or service name where the log should fire"},
            "trigger": {"type": "string", "description": "what action surfaced the gap"},
            "suggested_log": {"type": "string", "description": "the AppLogger call that would have helped"},
            "severity": {"type": "string", "enum": ["minor", "major"]},
        },
    }),
    ("app_create_anon_account", "app.createAnonAccount",
     "Generate a BIP39 phrase, derive credentials, sign up via Supabase, install the encryption salt + verifier. "
     "Returns the recovery phrase ONLY in this RPC frame — it is never written to any session artifact. "
     "The driving agent must hold the phrase in memory if it wants to sign back in later.", {
        "type": "object", "properties": {},
    }),
    ("app_sign_out", "app.signOut",
     "Sign out of the current Supabase session. global:true invalidates all sessions for this user.", {
        "type": "object",
        "properties": {"global": {"type": "boolean", "default": False}},
    }),
    ("app_sign_in_with_recovery_phrase", "app.signInWithRecoveryPhrase",
     "Sign in with a 12-word BIP39 recovery phrase. Phrase can be a space-separated string or an array of words.", {
        "type": "object",
        "required": ["phrase"],
        "properties": {
            "phrase": {
                "oneOf": [
                    {"type": "string"},
                    {"type": "array", "items": {"type": "string"}},
                ],
            },
        },
    }),
    ("app_get_recovery_phrase", "app.getRecoveryPhrase",
     "Return the active recovery phrase from the most recent createAnonAccount/signInWithRecoveryPhrase. Null if no account is active.", {
        "type": "object", "properties": {},
    }),
    ("app_delete_account", "app.deleteAccount",
     "Wipe all cloud rows for the active user (via SyncAuthService.wipeAllRemoteData), sign out, and clear local state. "
     "Verifies the wipe by re-querying. Returns deletedCounts + verified flag.", {
        "type": "object",
        "properties": {
            "wipeRemote": {"type": "boolean", "default": True},
            "verify": {"type": "boolean", "default": True},
        },
    }),
    ("app_force_sync", "app.forceSync",
     "Trigger a manual sync cycle and wait for it to complete. Returns pushed/pulled/conflict counts.", {
        "type": "object",
        "properties": {"timeoutMs": {"type": "integer", "default": 30000}},
    }),
    ("app_wait_for", "app.waitFor",
     "Poll a predicate until it holds or timeout. Predicates: sync_idle, route_is, text_visible, widget_appeared.", {
        "type": "object",
        "required": ["predicate"],
        "properties": {
            "predicate": {
                "type": "string",
                "enum": ["sync_idle", "route_is", "text_visible", "widget_appeared"],
            },
            "timeoutMs": {"type": "integer", "default": 10000},
            "route": {"type": "string", "description": "for predicate=route_is"},
            "text": {"type": "string", "description": "for predicate=text_visible"},
            "key": {"type": "string", "description": "for predicate=widget_appeared"},
        },
    }),
    # ───── v3 additions ─────
    ("app_read_tool_data", "app.readToolData",
     "Targeted query of the ToolData table (memory_store / task / etc. records). "
     "Use in agentic-tools to verify a tool actually persisted what was expected. "
     "Filters compose with AND.", {
        "type": "object",
        "properties": {
            "conversationId": {"type": "integer"},
            "category": {"type": "string", "description": "e.g. meal, expense, task, note"},
            "includeDeleted": {"type": "boolean", "default": False},
            "limit": {"type": "integer", "default": 50, "maximum": 500},
        },
    }),
    ("app_read_cost_events", "app.readCostEvents",
     "Targeted query of the CostEvents append-only ledger. Use in pricing-usage to verify "
     "a message produced a cost event and to check generationId deduplication.", {
        "type": "object",
        "properties": {
            "conversationSyncId": {"type": "string"},
            "messageSyncId": {"type": "string"},
            "generationId": {"type": "string"},
            "modelId": {"type": "string"},
            "limit": {"type": "integer", "default": 50, "maximum": 500},
        },
    }),
    ("app_sum_cost_events", "app.sumCostEvents",
     "Sum authoritative cost and report search_cost separately across the requested "
     "filter. Use to compare local total vs OpenRouter-reported usage delta in the "
     "pricing-usage scenario.", {
        "type": "object",
        "properties": {
            "conversationSyncId": {"type": "string"},
            "sinceCreatedAt": {"type": "string", "description": "ISO-8601 lower bound (inclusive)"},
        },
    }),
    ("app_fetch_account_usage", "app.fetchAccountUsage",
     "Server-side call to OpenRouterService.getBalance(). Returns the same data the "
     "subscription/usage UI would display — use to compare against the on-screen values.", {
        "type": "object", "properties": {},
    }),
    ("app_fetch_generation_info", "app.fetchGenerationInfo",
     "Server-side call to OpenRouterService.getGenerationInfo(id). Returns cost, model, "
     "tokens, finishReason, etc. for a single generation — useful for cross-checking the "
     "CostEvents row that should have been created for the same generation.", {
        "type": "object",
        "required": ["generationId"],
        "properties": {"generationId": {"type": "string"}},
    }),
    ("app_rapid_tap", "app.rapidTap",
     "Tap a target N times with delayMs between presses. Resolves the coordinate once and "
     "reuses it — for the rapid-send-tap stress in the interruption-stress scenario.", {
        "type": "object",
        "required": ["by", "value"],
        "properties": {
            "by": {"type": "string",
                   "enum": ["key", "text", "semanticLabel", "coords"]},
            "value": {"type": "string"},
            "count": {"type": "integer", "default": 3, "minimum": 1, "maximum": 50},
            "delayMs": {"type": "integer", "default": 50, "minimum": 0, "maximum": 1000},
        },
    }),
    ("app_set_active_model", "app.setActiveModel",
     "Set the active modelId/providerId on a conversation (without driving the model picker UI). "
     "Use to rotate through the AGENT_TEST_MODELS list inside chat-depth and agentic-tools.", {
        "type": "object",
        "required": ["conversationId", "modelId", "providerId"],
        "properties": {
            "conversationId": {"type": "integer"},
            "modelId": {"type": "string"},
            "providerId": {"type": "string"},
        },
    }),
    ("app_create_system_prompt", "app.createSystemPrompt",
     "Create a system prompt (name/content/icon) without brittle UI sequences.", {
        "type": "object",
        "required": ["name", "content"],
        "properties": {
            "name": {"type": "string"},
            "content": {"type": "string"},
            "icon": {"type": "string"},
        },
    }),
    ("app_set_agent_permission", "app.setAgentPermission",
     "Allow or deny a pending Agent Mode permission by run id and permission category. "
     "Uses the same AgentPermissionService path as the production permission UI.", {
        "type": "object",
        "required": ["runId", "category", "decision"],
        "properties": {
            "runId": {"type": "integer"},
            "category": {
                "type": "string",
                "enum": [
                    "workspace_metadata_list",
                    "workspace_content_read",
                    "workspace_artifact_write",
                    "project_vault_read",
                    "project_vault_write",
                    "web_search",
                    "url_fetch",
                    "export_share",
                    "connector_metadata_read",
                    "connector_content_read",
                    "connector_external_write",
                    "browser_inspect",
                    "browser_interact",
                    "browser_submit",
                    "ocr_image_extraction",
                    "memory_read",
                    "memory_write",
                    "history_read",
                    "ssh_access",
                    "code_execution",
                    "device_notification",
                    "mcp_tool_call",
                ],
            },
            "decision": {"type": "string", "enum": ["allow", "deny"]},
        },
    }),
    ("app_cancel_stream", "app.cancelStream",
     "Cancel an active streaming session for a conversation. Returns cancelled:false if no "
     "session was in flight (the agent treats that as a no-op, not an error).", {
        "type": "object",
        "required": ["conversationId"],
        "properties": {"conversationId": {"type": "integer"}},
    }),
    ("app_create_backup", "app.createBackup",
     "Create a local backup at destination (file path ending .zip — parent dir auto-created — "
     "or directory). Returns path and sizeBytes for sanity checks.", {
        "type": "object",
        "required": ["destination"],
        "properties": {
            "destination": {"type": "string"},
            "includeApiKeys": {"type": "boolean", "default": False},
            "includeAttachments": {"type": "boolean", "default": True},
            "includeSettings": {"type": "boolean", "default": True},
            "includeSystemPrompts": {"type": "boolean", "default": True},
            "includeConversations": {"type": "boolean", "default": True},
            "securityKey": {"type": "string", "description": "if non-empty, encrypts the archive"},
        },
    }),
    ("app_restore_backup", "app.restoreBackup",
     "Restore from a backup file at sourcePath. Returns restoredStats counts so the agent can "
     "assert pre/post counts match.", {
        "type": "object",
        "required": ["sourcePath"],
        "properties": {
            "sourcePath": {"type": "string"},
            "securityKey": {"type": "string", "description": "required if backup is encrypted"},
        },
    }),
    ("app_simulate_network_drop", "app.simulateNetworkDrop",
     "Arm a synthetic network drop targeting any URL containing the substring (e.g. 'openrouter') "
     "for durationMs milliseconds. Pass clear:true to disarm all rules immediately. Note: only "
     "Dio-based traffic is affected — Supabase requests bypass this.", {
        "type": "object",
        "required": ["target"],
        "properties": {
            "target": {"type": "string"},
            "durationMs": {"type": "integer", "default": 5000, "minimum": 50, "maximum": 60000},
            "clear": {"type": "boolean", "default": False},
        },
    }),
]


def build_server(bridge: FlutterBridge) -> Server:
    server = Server("unboundchat-agent-test")

    @server.list_tools()
    async def _list_tools() -> list[Tool]:
        return [
            Tool(name=name, description=desc, inputSchema=schema)
            for (name, _flutter, desc, schema) in TOOLS
        ]

    method_by_name = {name: flutter for (name, flutter, _d, _s) in TOOLS}

    @server.call_tool()
    async def _call_tool(name: str, arguments: dict[str, Any]) -> list[TextContent]:
        method = method_by_name.get(name)
        if method is None:
            raise ValueError(f"unknown tool: {name}")
        result = await bridge.call(method, arguments or {})
        return [TextContent(type="text", text=json.dumps(result, indent=2))]

    return server


async def main_async(port: int) -> None:
    bridge = FlutterBridge(port=port)
    await bridge.connect()
    server = build_server(bridge)
    try:
        async with stdio_server() as (read_stream, write_stream):
            await server.run(
                read_stream,
                write_stream,
                server.create_initialization_options(),
            )
    finally:
        await bridge.close()


def main() -> None:
    parser = argparse.ArgumentParser(description="UnboundChat agent-test MCP bridge")
    parser.add_argument("--port", type=int, default=8765,
                        help="Flutter DebugControlServer port")
    args = parser.parse_args()
    asyncio.run(main_async(args.port))


if __name__ == "__main__":
    main()
