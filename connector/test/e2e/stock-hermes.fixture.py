# SPDX-License-Identifier: MIT
"""Scripted agent, real stock relay adapter. No inference, no external sockets."""
import asyncio
import contextlib
import hashlib
import io
import json
import logging
import os
from pathlib import Path
import sys
import traceback
from types import SimpleNamespace
import urllib.parse
import urllib.request
import uuid


def loopback_only(event, args):
    if event == "socket.connect":
        address = args[1]
        if not isinstance(address, tuple) or address[0] not in ("127.0.0.1", "::1"):
            raise AssertionError("external_socket_refused")
    if event == "socket.getaddrinfo" and args[0] not in ("127.0.0.1", "::1", "localhost"):
        raise AssertionError("external_dns_refused")


sys.addaudithook(loopback_only)
logging.disable(logging.CRITICAL)
seed = json.loads(sys.stdin.readline())
base = seed["base"]


async def wait_for(predicate, code):
    async with asyncio.timeout(12):
        while not predicate():
            await asyncio.sleep(.02)
    assert predicate(), code


async def run():
    from dotenv import load_dotenv
    from gateway.config import GatewayConfig, PlatformConfig
    from gateway.platform_registry import platform_registry
    from gateway.relay import register_relay_adapter, relay_connection_auth, relay_url, self_provision_relay
    from gateway.session import SessionStore, build_session_key
    from hermes_cli.config import get_env_path, save_env_value
    from hermes_cli.gateway_enroll import _post_enroll, cmd_gateway_enroll
    from tools import clarify_gateway

    args = SimpleNamespace(token=seed["enrollmentToken"], connector_url=base,
                           gateway_id=seed["gatewayId"], wake_url=None)
    refused = io.StringIO()
    with contextlib.redirect_stdout(refused):
        try:
            cmd_gateway_enroll(args)
        except SystemExit as error:
            assert error.code == 1, "identity_refusal_exit"
        else:
            raise AssertionError("identity_was_not_required")
    assert "not logged into Nous Portal" in refused.getvalue(), "identity_refusal_reason"
    if seed["enrollment"] == "ambient-cli":
        os.environ["GATEWAY_RELAY_IDP_TOKEN_URL"] = seed["identityUrl"]
        with contextlib.redirect_stdout(io.StringIO()):
            cmd_gateway_enroll(args)
        os.environ.pop("GATEWAY_RELAY_IDP_TOKEN_URL")
    else:
        # Same upstream helper as relay/test/stock-hermes-v2026.8.31.py.
        # The binding token is the authority; the local connector needs no IdP.
        result = await asyncio.to_thread(_post_enroll, connector_base_url=base,
            access_token="", enrollment_token=seed["enrollmentToken"], gateway_id=seed["gatewayId"])
        for key, value in {"GATEWAY_RELAY_ID": result["gatewayId"],
                "GATEWAY_RELAY_SECRET": result["secret"], "GATEWAY_RELAY_URL": base}.items():
            save_env_value(key, value)
    env_path = get_env_path()
    assert env_path.is_relative_to(Path(os.environ["HERMES_HOME"])), "env_outside_owned_home"
    assert env_path.stat().st_mode & 0o777 == 0o600, "env_permissions"
    load_dotenv(env_path, override=True)
    # Pinned credentials bypass identity resolution on every runtime boot.
    assert relay_connection_auth()[0] == seed["gatewayId"], "saved_gateway_id"
    assert self_provision_relay() is False, "pinned_credentials_must_skip_provision"
    assert relay_url() == base, "saved_url"
    assert register_relay_adapter(), "registration"
    adapter = platform_registry.create_adapter("relay", PlatformConfig(enabled=True, extra={
        "text_batch_delay_seconds": 0, "text_batch_split_delay_seconds": 0,
    }))
    assert adapter is not None, "factory"
    transport = adapter._transport
    sessions = SessionStore(Path(os.environ["HERMES_HOME"]) / "sessions", GatewayConfig())
    received = []
    failures = []
    session_ids = {}
    held = asyncio.Event()
    release = asyncio.Event()
    stopped = asyncio.Event()
    clarify_waiter = None
    clarify_session = None
    device_id = str(uuid.uuid4())
    generation = ""
    revision = 0
    caps = ["typed_text_actions", "typed_text_events", "history_gaps", "conversation_threads",
            "reply_references", "interactive_prompts", "live_stop", "private_media",
            "reaction_snapshots", "rich_text_events", "transient_status"]
    prefix = f"/v1/relay/gateways/{seed['gatewayId']}"

    async def request(path, method="GET", body=None, scoped=True, raw=None, headers=None, binary=False):
        query = {"protocolVersion": 3, "accept": ",".join(caps)}
        if scoped:
            query.update(deviceId=device_id, deviceGeneration=generation, capabilityRevision=revision)
        url = base + prefix + path + ("&" if "?" in path else "?") + urllib.parse.urlencode(query)
        request_headers = {"Authorization": "Bearer " + seed["devToken"], "Content-Type": "application/json"}
        request_headers.update(headers or {})
        data = raw if raw is not None else json.dumps(body).encode() if body is not None else None

        def send():
            with urllib.request.urlopen(urllib.request.Request(url, method=method, data=data,
                                        headers=request_headers), timeout=5) as response:
                response_bytes = response.read()
                return response_bytes if binary else json.loads(response_bytes)
        return await asyncio.to_thread(send)

    async def page():
        return await request("/events?after=0&limit=100")

    async def output(predicate):
        async with asyncio.timeout(15):
            while True:
                if failures:
                    raise failures[0]
                rows = (await page())["events"]
                found = [e for e in rows if e["direction"] == "hermes_to_app" and predicate(e)]
                if found:
                    return found[-1]
                await asyncio.sleep(.02)

    async def handler(event):
        try:
            received.append(event)
            entry = sessions.get_or_create_session(event.source)
            key = build_session_key(event.source)
            assert entry.session_key == key, "session_key_mismatch"
            thread = event.source.thread_id
            previous = session_ids.setdefault(thread, entry.session_id)
            assert previous == entry.session_id, "session_changed"
            metadata = {"thread_id": thread, "user_id": event.source.user_id}
            if event.text == "/stop":
                assert event.message_type.value == "command", "stop_not_command"
                assert thread == conversation_a, "stop_wrong_thread"
                stopped.set()
                return
            if event.text == "e2e-private-held":
                held.set()
                await release.wait()
            if event.media_urls:
                assert len(event.media_urls) == 1, "media_count"
                path = Path(event.media_urls[0])
                assert path.is_relative_to(Path(os.environ["TMPDIR"])), "media_outside_scratch"
                assert path.read_bytes() == media_bytes, "media_bytes"
                assert path.suffix == ".txt", "media_suffix"
                assert event.media_types == ["text/plain"], "media_mime"
                result = await adapter.send_document(event.source.chat_id, str(path),
                    caption="e2e-private-media-echo", file_name="e2e-private-echo.txt", metadata=metadata)
            else:
                if event.reply_to_message_id:
                    assert event.reply_to_text == "echo:e2e-private-a", "reply_quote"
                result = await adapter.send(event.source.chat_id, "echo:" + event.text, metadata=metadata)
            assert result.success, "scripted_reply_refused"
        except BaseException as error:
            failures.append(error)
            raise

    adapter.set_message_handler(handler)
    conversation_a, conversation_b = str(uuid.uuid4()), str(uuid.uuid4())
    media_bytes = b"e2e-private-exact-media-bytes"
    try:
        registered = await request("/devices", "POST", {"deviceId": device_id}, scoped=False)
        generation = registered["deviceGeneration"]
        profile = await request(f"/devices/{device_id}/capability-profile", "PUT", {
            "deviceGeneration": generation, "expectedRevision": 0, "capabilities": caps}, scoped=False)
        revision = profile["capabilityRevision"]
        root = (await request("/conversations?after=0"))["conversations"][0]
        channel = root["channelId"]
        assert await adapter.connect(), "connect"
        assert adapter.descriptor.supports_threads, "threads_not_negotiated"
        assert adapter.descriptor.supports_op("prompt"), "prompts_not_negotiated"

        async def text(conversation, value, kind="send_text", **extra):
            action = dict(type=kind, channelId=channel, conversationId=conversation,
                          clientMessageId=str(uuid.uuid4()), text=value, **extra)
            return await request("/actions", "POST", action), action

        accepted_a, _ = await text(conversation_a, "e2e-private-a")
        first = await output(lambda e: e["content"] == "echo:e2e-private-a")
        assert first["conversationId"] == conversation_a, "first_reply_routing"
        accepted_b, _ = await text(conversation_b, "e2e-private-b")
        second = await output(lambda e: e["content"] == "echo:e2e-private-b")
        assert second["conversationId"] == conversation_b, "second_reply_routing"
        assert session_ids[conversation_a] != session_ids[conversation_b], "sessions_collapsed"
        assert received[0].source.chat_id == received[1].source.chat_id == channel, "root_changed"
        accepted_reply, _ = await text(conversation_a, "e2e-private-reply", "send_reply", replyToMessageId=first["messageId"])
        await output(lambda e: e["content"] == "echo:e2e-private-reply")

        message_id, media_action_id = str(uuid.uuid4()), str(uuid.uuid4())
        uploaded = await request("/media", "POST", raw=media_bytes, headers={
            "Content-Type": "text/plain", "X-Hermes-Channel-Id": channel,
            "X-Hermes-Conversation-Id": conversation_b, "X-Client-Message-Id": message_id,
            "X-Media-Action-Id": media_action_id, "X-Media-Kind": "document",
            "X-Media-Sha256": hashlib.sha256(media_bytes).hexdigest(),
            "X-Media-Filename-Utf8": "ZTJlLXByaXZhdGUudHh0"})
        accepted_media = await request("/actions", "POST", dict(type="send_media", channelId=channel,
            conversationId=conversation_b, clientMessageId=message_id, mediaActionId=media_action_id,
            mediaId=uploaded["mediaId"], mediaKind="document", caption="e2e-private-media"))
        media_echo = await output(lambda e: e["content"] == "e2e-private-media-echo")
        assert media_echo["conversationId"] == conversation_b, "media_reply_routing"
        media = media_echo["metadata"]["media"]
        address = urllib.parse.urlencode(dict(eventId=media_echo["eventId"], channelId=channel,
                                            conversationId=conversation_b))
        assert await request(f"/media/{media['mediaId']}?{address}", binary=True) == media_bytes, "app_media_bytes"

        clarify_session = build_session_key(received[0].source)
        clarify_gateway.register("e2e-clarify", clarify_session, "e2e-private-question", ["Yes", "No"])
        clarify_waiter = asyncio.create_task(asyncio.to_thread(clarify_gateway.wait_for_response, "e2e-clarify", 0))
        prompt_result = await adapter.send_clarify(channel, "e2e-private-question", ["Yes", "No"],
            "e2e-clarify", clarify_session, metadata={"thread_id": conversation_a})
        assert prompt_result.success, "prompt_send"
        prompt = await output(lambda e: e["metadata"]["contentKind"] == "prompt")
        await request("/actions", "POST", dict(type="answer_prompt", channelId=channel,
            conversationId=conversation_a, answerId=str(uuid.uuid4()), promptMessageId=prompt["messageId"],
            promptId=prompt["metadata"]["prompt"]["promptId"], optionId="c0"))
        assert await asyncio.wait_for(asyncio.shield(clarify_waiter), 5) == "Yes", "prompt_resolution"
        ack = await output(lambda e: e["content"] == "✅ Yes")
        assert ack["conversationId"] == conversation_a, "prompt_ack_routing"

        await request("/actions", "POST", dict(type="stop_run", channelId=channel,
            conversationId=conversation_a, clientActionId=str(uuid.uuid4())))
        await asyncio.wait_for(stopped.wait(), 5)
        assert not any(e.text == "/c0" for e in received), "prompt_dispatched_as_chat"

        # Hold one real handler across a restart; park the stock transport, put
        # two more messages in SQLite, then let its normal reconnect drain them.
        accepted_held, _ = await text(conversation_a, "e2e-private-held")
        await asyncio.wait_for(held.wait(), 5)
        assert await transport.go_idle(), "idle_ack"
        queued_a, queued_action = await text(conversation_a, "e2e-private-queued-a")
        queued_b, _ = await text(conversation_b, "e2e-private-queued-b")
        assert await request("/actions", "POST", queued_action) == queued_a, "queued_retry_changed"
        before = await page()
        original_socket = transport._ws
        print(json.dumps({"control": "restart"}), flush=True)
        reply = await asyncio.to_thread(sys.stdin.readline)
        assert json.loads(reply) == {"control": "restarted"}, "restart_control"
        await wait_for(lambda: transport._ws is not None and transport._ws is not original_socket
                       and transport._descriptor is not None, "reconnect")
        release.set()
        await output(lambda e: e["content"] == "echo:e2e-private-held")
        await output(lambda e: e["content"] == "echo:e2e-private-queued-a")
        await output(lambda e: e["content"] == "echo:e2e-private-queued-b")
        assert await request("/actions", "POST", queued_action) == queued_a, "restart_retry_changed"
        after = await page()
        assert after["events"][:len(before["events"])] == before["events"], "unacked_events_changed"
        for accepted in (accepted_a, accepted_b, accepted_reply, accepted_media, accepted_held, queued_a, queued_b):
            assert sum(e.message_id == accepted["messageId"] for e in received) == 1, "duplicate_handler"
        assert len(received) == 8 and sum(e.text == "/stop" for e in received) == 1, "unexpected_handler_delivery"
        assert len({e["eventId"] for e in after["events"]}) == len(after["events"]), "duplicate_event_identity"
        for value, conversation in (("a", conversation_a), ("b", conversation_b),
                ("reply", conversation_a), ("held", conversation_a), ("queued-a", conversation_a), ("queued-b", conversation_b)):
            matches = [e for e in after["events"] if e["content"] == "echo:e2e-private-" + value]
            assert len(matches) == 1 and matches[0]["conversationId"] == conversation, "reply_duplicate_or_misrouted"
        assert len(session_ids) == 2, "extra_session"

        dispositions = [dict(eventId=e["eventId"], mediaId=e["metadata"]["media"]["mediaId"],
            disposition="saved", size=e["metadata"]["media"]["size"], sha256=e["metadata"]["media"]["sha256"])
            for e in after["events"] if e["metadata"]["contentKind"] == "media" and e["direction"] == "hermes_to_app"]
        await request(f"/devices/{device_id}/ack", "POST", {
            "throughCursor": after["nextCursor"], "mediaDispositions": dispositions})
        if failures:
            raise failures[0]
    finally:
        release.set()
        if clarify_session:
            clarify_gateway.clear_session(clarify_session)
        if clarify_waiter is not None:
            await asyncio.wait_for(asyncio.shield(clarify_waiter), 5)
        await asyncio.wait_for(adapter.disconnect(), 8)
        sessions.close_all_db_handles()
    print(json.dumps(dict(result="PASS", sessions=2, restart=True, media=True, prompt=True, stop=True)), flush=True)


if __name__ == "__main__":
    try:
        asyncio.run(run())
    except BaseException as error:
        # Upstream exceptions can contain credentials/content. Report only type
        # and source locations, never their message or local variable values.
        frames = traceback.extract_tb(error.__traceback__)
        print(json.dumps({"errorType": type(error).__name__, "locations": [
            f"{Path(f.filename).name}:{f.lineno}:{f.name}" for f in frames]}), file=sys.stderr)
        sys.exit(1)
