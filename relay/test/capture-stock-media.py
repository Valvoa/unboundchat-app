# SPDX-License-Identifier: MIT
"""Offline boundary proof using unchanged methods from the incident release.

Run: python3 -B relay/test/capture-stock-media.py UPSTREAM > FIXTURE.json
JSON goes to stdout; all filesystem writes stay in an exclusive scratch directory.
Only git-show reads upstream. No imports initialize a Hermes home or cache.
The transport and urllib response are fakes; frame and upload construction are stock.
"""
from __future__ import annotations

import ast
import asyncio
import hashlib
import io
import json
import logging
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
from unittest.mock import patch
import urllib.request
import mimetypes
from typing import Any, Dict, Optional

TAG = "v2026.9.24"


def source(path):
    return subprocess.check_output(["git", "-C", sys.argv[1], "show", f"{TAG}:{path}"], text=True)


def stock_class(text, name, methods, namespace):
    node = next(n for n in ast.parse(text).body if isinstance(n, ast.ClassDef) and n.name == name)
    node.bases = []
    node.body = [n for n in node.body if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef)) and n.name in methods]
    assert {n.name for n in node.body} == set(methods)
    module = ast.Module(body=[ast.ImportFrom(module="__future__", names=[ast.alias(name="annotations")], level=0), node], type_ignores=[])
    exec(compile(ast.fix_missing_locations(module), f"{TAG}:{name}", "exec"), namespace)
    return namespace[name]


async def main():
    adapter_source = source("gateway/relay/adapter.py")
    media_source = source("gateway/relay/media.py")
    namespace = dict(globals(), logger=logging.getLogger("stock-capture"), _SLACK="slack",
                     MEDIA_MAX_BYTES=25*1024*1024, _MEDIA_USER_AGENT="HermesAgent-Relay/1.0 (+https://github.com/NousResearch/hermes-agent)",
                     _REQUEST_TIMEOUT_S=30.0, SendResult=lambda **kw: SimpleNamespace(**kw))
    Adapter = stock_class(adapter_source, "RelayAdapter", ["send_document", "_send_media", "_get_media_client", "_with_scope",
        "_gated_op", "_prepare_slack_egress", "_apply_slack_thread_anchor", "_resolve_reply_to_for_send", "_stamp_slack_unfurl", "_slack_unfurl_hints"], namespace)
    Client = stock_class(media_source, "RelayMediaClient", ["upload", "enabled"], namespace)
    cron_source = source("cron/scheduler_delivery.py")
    cron_method = next(n for n in ast.parse(cron_source).body if isinstance(n, ast.FunctionDef) and n.name == "_live_send_media")
    exec(compile(ast.fix_missing_locations(ast.Module(body=[cron_method], type_ignores=[])), f"{TAG}:cron/scheduler_delivery.py", "exec"), namespace)
    routed = {}
    namespace["_send_media_via_adapter"] = lambda adapter, chat, files, metadata, *args, **kw: routed.update(metadata) or []
    namespace["_live_send_media"](SimpleNamespace(is_relay=True, platform=SimpleNamespace(value="relay"),
        config=SimpleNamespace(get_home_channel=lambda platform: None), runtime_adapter=None, chat_id="CHAT", loop=None, job={}),
        {"notify": True}, [], [])
    captures = []
    # Exclusive scratch ownership: never use caller-selected document paths.
    with tempfile.TemporaryDirectory(prefix="stock-media-", dir=Path(__file__).resolve().parent) as scratch:
        for filename in ("review.pdf", "Тест документа.txt"):
            metadata = dict(routed)
            path = Path(scratch) / filename
            data = b"stock document bytes\n"
            with path.open("xb") as document:
                document.write(data)
            captured = {"caller": "cron", "filename": filename, "bytes": list(data)}
            adapter = Adapter()
            adapter._transport = object()
            adapter.descriptor = SimpleNamespace(supports_op=lambda op: op == "send_media")
            adapter._scope_by_chat = {}
            adapter._dm_user_by_chat = {"CHAT": "OWNER"}
            adapter._profile_by_chat = {}
            adapter._platform_by_chat = {}
            adapter._chat_type_by_chat = {"CHAT": "dm"}
            adapter._chat_platform = lambda chat: "relay"
            client = Client()
            client._base_url, client._gateway_id, client._secret = "https://relay.test", "synthetic", "synthetic"
            client._bearer = lambda: "synthetic"
            adapter._media_client = client

            async def send_outbound(action, **kwargs):
                captured["action"] = action
                return {"success": True, "message_id": "synthetic-message"}
            adapter._transport = SimpleNamespace(send_outbound=send_outbound)

            def urlopen(request, **kwargs):
                assert request.full_url == "https://relay.test/relay/media"
                assert request.data == data
                captured["uploadHeaders"] = {k.lower(): v for k, v in request.header_items() if k.lower() != "authorization"}
                return io.BytesIO(b'{"id":"MEDIA"}')
            try:
                with patch.object(urllib.request, "urlopen", urlopen):
                    result = await adapter.send_document("CHAT", str(path), file_name=filename, metadata=metadata)
                assert result.success
                captures.append(captured)
            finally:
                path.unlink()
    output = {"tag": TAG, "sourceSha256": {"adapter": hashlib.sha256(adapter_source.encode()).hexdigest(),
              "media": hashlib.sha256(media_source.encode()).hexdigest(), "cron": hashlib.sha256(cron_source.encode()).hexdigest()}, "cacheState": {"user": {"CHAT": "OWNER"}, "chatType": {"CHAT": "dm"}, "scope": {}, "profile": {}}, "captures": captures}
    print(json.dumps(output, ensure_ascii=False, indent=2))
    print("PASS: stock send_document -> RelayMediaClient.upload -> _send_media; 2 captured cron frames (fake HTTP/transport)", file=sys.stderr)


asyncio.run(main())
