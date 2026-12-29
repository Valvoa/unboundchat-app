// SPDX-License-Identifier: MIT
import { SELF, env, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { connectHermes, enrollGateway, qualifyMediaGateway, hermesAuthToken, SocketDriver } from "./helpers";

import { fixtureClientIp, withFixtureDrainCredentialBarrier } from "./stock-fixture";
import { decryptContent, encryptContent } from "../src/crypto";

describe("unmodified stock Hermes gateway handoff", () => {
  it("sends without a privacy manifest, keeps the original ack, and returns a reply", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access, displayName: "Synthetic stock handoff",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    try {
      // Exact stock hello: no transferPolicy, patched modules or tool manifest.
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      expect(await hermes.next()).toMatchObject({ type: "descriptor" });
      const request = () => SELF.fetch(
        `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/messages`, {
          method: "POST",
          headers: { authorization: `Bearer test-account:${gateway.accountId}`,
            "content-type": "application/json" },
          body: JSON.stringify({ channelId: channel.channelId,
            clientMessageId: "stock-handoff-message", text: "Synthetic connection test" }),
        });
      const submitted = await request();
      expect(submitted.status).toBe(201);
      const accepted = await submitted.json() as { bufferId: string };
      const inbound = await hermes.next() as { type: string; bufferId: string; event: { text: string } };
      expect(inbound).toMatchObject({ type: "inbound", bufferId: accepted.bufferId,
        event: { text: "Synthetic connection test" } });
      expect(inbound).not.toHaveProperty("transferAuthority");
      expect(await gateway.stub.getStatus(gateway.access)).toMatchObject({ queuedMessageCount: 1 });
      hermes.send({ type: "inbound_ack", bufferId: accepted.bufferId });
      hermes.send({ type: "outbound", requestId: "stock-handoff-reply",
        action: { op: "send", chat_id: channel.channelId, content: "Synthetic reply OK" } });
      expect(await hermes.next()).toMatchObject({ type: "outbound_result",
        result: { success: true } });
      expect(await gateway.stub.getStatus(gateway.access)).toMatchObject({ queuedMessageCount: 0 });
      const events = await SELF.fetch(
        `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/events?deviceId=${deviceId}&after=0`,
        { headers: { authorization: `Bearer test-account:${gateway.accountId}` } },
      );
      expect(events.status).toBe(200);
      const page = await events.json() as { events: { content: string }[] };
      expect(page.events.some(event => event.content === "Synthetic reply OK")).toBe(true);
      // A retried original message still has one original relay identity.
      expect(await (await request()).json()).toEqual(accepted);
      await expect(hermes.next(80)).rejects.toThrow("websocket_frame_timeout");
    } finally {
      hermes.close();
    }
  });
});
const capabilities = ["typed_text_actions", "typed_text_events", "history_gaps",
  "reply_references", "interactive_prompts", "private_media", "live_stop"];

async function stockSetup() {
  const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Stock public routes" });
  const deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId,
    deviceGeneration: device.deviceGeneration, expectedRevision: 0,
    capabilities: ["interactive_prompts", "live_stop", "private_media", "reply_references"] });
  const query = new URLSearchParams({ protocolVersion: "2", accept: capabilities.join(","), deviceId,
    deviceGeneration: device.deviceGeneration, capabilityRevision: String(profile.capabilityRevision) });
  const request = (path: string, body?: unknown, headers: Record<string, string> = {}) => SELF.fetch(
    `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/${path}`, {
      method: body === undefined ? "GET" : "POST", headers: {
        authorization: `Bearer test-account:${gateway.accountId}`, "content-type": "application/json",
        "cf-connecting-ip": fixtureClientIp(gateway.accountId), ...headers },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
  const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
  hermes.send({ type: "hello", platform: "relay", botId: "" });
  expect(await hermes.next()).toMatchObject({ type: "descriptor" });
  return { gateway, channel, deviceId, device, profile, query, request, hermes };
}

async function uploadStockMedia(f: Awaited<ReturnType<typeof stockSetup>>) {
  const bytes = Uint8Array.of(0, 1, 2, 255, 13, 10);
  const sha = Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)), b => b.toString(16).padStart(2, "0")).join("");
  const mediaActionId = crypto.randomUUID();
  const clientMessageId = `public-media-${crypto.randomUUID()}`;
  const uploaded = await SELF.fetch(`https://relay.test/v1/relay/gateways/${f.gateway.gatewayId}/media?${f.query}`, {
    method: "POST", headers: { authorization: `Bearer test-account:${f.gateway.accountId}`,
      "cf-connecting-ip": fixtureClientIp(f.gateway.accountId), "content-type": "application/octet-stream",
      "content-length": String(bytes.length), "x-media-filename-utf8": "c3RvY2suYmlu",
      "x-media-action-id": mediaActionId, "x-client-message-id": clientMessageId,
      "x-hermes-channel-id": f.channel.channelId, "x-media-kind": "document", "x-media-sha256": sha,
      "X-Unbound-Transfer-Binding": "ignored" }, body: bytes });
  expect(uploaded.status).toBe(201);
  const mediaId = (await uploaded.json() as { mediaId: string }).mediaId;
  return { bytes, mediaId, mediaActionId, clientMessageId };
}

async function receiveAndAck(socket: SocketDriver, bufferId: string) {
  const frame = await socket.next() as { bufferId: string; event: { source: { user_id: string }; [key: string]: unknown } };
  expect(frame).toMatchObject({ type: "inbound", bufferId });
  expect(frame).not.toHaveProperty("transferAuthority");
  expect(frame).not.toHaveProperty("transferControl");
  socket.send({ type: "inbound_ack", bufferId });
  return frame;
}

describe("public stock app routes", () => {
  it("accepts V2 text with and without a rich profile, ignores old headers, and fences owners and devices", async () => {
    const f = await stockSetup();
    try {
      const body = { type: "send_text", channelId: f.channel.channelId,
        clientMessageId: "public-v2-rich", text: "Stock rich text" };
      const accepted = await f.request(`actions?${f.query}`, body,
        { "X-Unbound-Transfer-Binding": "not JSON and never parsed" });
      expect(accepted.status).toBe(201);
      const result = await accepted.json() as { bufferId: string };
      await receiveAndAck(f.hermes, result.bufferId);
      expect(await (await f.request(`actions?${f.query}`, body)).json()).toEqual(result);
      await expect(f.hermes.next(80)).rejects.toThrow("websocket_frame_timeout");
      const legacy = await f.request(`actions?protocolVersion=2&accept=${capabilities.slice(0, 3).join(",")}`,
        { ...body, clientMessageId: "public-v2-legacy" });
      expect(legacy.status).toBe(201);
      await receiveAndAck(f.hermes, (await legacy.json() as { bufferId: string }).bufferId);
      const stale = new URLSearchParams(f.query);
      stale.set("deviceGeneration", crypto.randomUUID());
      expect((await f.request(`actions?${stale}`, { ...body, clientMessageId: "stale" })).status).toBe(409);
      const staleRevision = new URLSearchParams(f.query);
      staleRevision.set("capabilityRevision", "0");
      const staleProfile = await f.request(`actions?${staleRevision}`, { ...body, clientMessageId: "stale-profile" });
      expect(staleProfile.status).toBe(409);
      expect(await staleProfile.json()).toMatchObject({ error: "stale_capability_profile" });
      const partial = new URLSearchParams(f.query);
      partial.delete("deviceGeneration");
      expect((await f.request(`actions?${partial}`, body)).status).toBe(422);
      expect((await f.request(`actions?${f.query}`, body,
        { authorization: `Bearer test-account:${crypto.randomUUID()}` })).status).toBe(404);
      await f.gateway.stub.deleteDevice({ ...f.gateway.access, deviceId: f.deviceId });
      await f.gateway.stub.registerDevice({ ...f.gateway.access, deviceId: f.deviceId });
      expect((await f.request(`actions?${f.query}`, { ...body, clientMessageId: "retired" })).status).toBe(409);
      await expect(f.hermes.next(80)).rejects.toThrow("websocket_frame_timeout");
    } finally { f.hermes.close(); }
  });

  it("checks the rich text device again after held encryption", async () => {
    const f = await stockSetup();
    try {
      await f.gateway.stub.testArmCryptoBarrier("submit");
      const pending = f.request(`actions?${f.query}`, { type: "send_text", channelId: f.channel.channelId,
        clientMessageId: "retired-during-encryption", text: "Held" });
      await f.gateway.stub.testWaitForCryptoBarrier();
      await f.gateway.stub.deleteDevice({ ...f.gateway.access, deviceId: f.deviceId });
      await f.gateway.stub.testReleaseCryptoBarrier();
      expect((await pending).status).toBe(404);
      expect(await f.gateway.stub.getStatus(f.gateway.access)).toMatchObject({ queuedMessageCount: 0 });
      await expect(f.hermes.next(80)).rejects.toThrow("websocket_frame_timeout");
    } finally { await f.gateway.stub.testReleaseCryptoBarrier(); f.hermes.close(); }
  });

  it("delivers reply, prompt answer and Stop with stock frames", async () => {
    const f = await stockSetup();
    try {
      const sent = await f.request("messages", { channelId: f.channel.channelId,
        clientMessageId: "reply-target", text: "Target" });
      expect(sent.status).toBe(201);
      const owner = await receiveAndAck(f.hermes, (await sent.json() as { bufferId: string }).bufferId);
      const reply = await f.request(`actions?${f.query}`, { type: "send_reply", channelId: f.channel.channelId,
        clientMessageId: "public-reply", text: "Quoted", replyToMessageId: "reply-target" });
      expect(reply.status).toBe(201);
      expect((await receiveAndAck(f.hermes, (await reply.json() as { bufferId: string }).bufferId)).event)
        .toMatchObject({ text: "Quoted", reply_to: { text: "Target" } });
      f.hermes.send({ type: "outbound", requestId: "11111111111111111111111111111111", action: { op: "prompt",
        chat_id: f.channel.channelId, content: "Allow?", prompt_kind: "approval", prompt_id: "abcdef.12345678",
        options: [{ id: "once", label: "Allow Once", style: "primary" }, { id: "deny", label: "Deny", style: "danger" }],
        reply_to: null, metadata: { user_id: owner.event.source.user_id } } });
      const promptResult = await f.hermes.next() as { result: { success: boolean; message_id: string } };
      expect(promptResult).toMatchObject({ result: { success: true } });
      const promptMessageId = promptResult.result.message_id;
      const answer = await f.request(`actions?${f.query}`, { type: "answer_prompt", channelId: f.channel.channelId,
        answerId: crypto.randomUUID(), promptMessageId, promptId: "abcdef.12345678", optionId: "once" });
      expect(answer.status).toBe(202);
      const answerResult = await answer.json() as { bufferId: string };
      expect((await receiveAndAck(f.hermes, answerResult.bufferId)).event).toMatchObject({ text: "/once", message_type: "command", prompt_response: { prompt_id: "abcdef.12345678", option_id: "once", prompt_message_id: promptMessageId } });
      const stop = await f.request(`actions?${f.query}`, { type: "stop_run", channelId: f.channel.channelId,
        clientActionId: crypto.randomUUID() }, { "X-Unbound-Transfer-Binding": "ignored" });
      expect(stop.status).toBe(202);
      const stopFrame = await f.hermes.next();
      expect(stopFrame).toMatchObject({ type: "inbound", event: { text: "/stop", message_type: "command" } });
      expect(stopFrame).not.toHaveProperty("transferControl");
    } finally { f.hermes.close(); }
  });

  it("downloads only submitted app bytes with stock bearer auth and returns gateway bytes to the app", async () => {
    const f = await stockSetup();
    try {
      const { bytes, mediaId, mediaActionId, clientMessageId } = await uploadStockMedia(f);
      const token = await hermesAuthToken(f.gateway.gatewayId, f.gateway.secret);
      const download = () => SELF.fetch(`https://relay.test/relay/media/${mediaId}`, {
        headers: { authorization: `Bearer ${token}`, "cf-connecting-ip": fixtureClientIp(f.gateway.accountId) } });
      expect((await download()).status).toBe(404);
      const sent = await f.request(`actions?${f.query}`, { type: "send_media", channelId: f.channel.channelId,
        clientMessageId, mediaActionId, mediaId, mediaKind: "document", caption: "Read file" });
      expect(sent.status).toBe(201);
      const bufferId = (await sent.json() as { bufferId: string }).bufferId;
      const inbound = await f.hermes.next() as { event: { source: { user_id: string } } };
      expect(inbound).toMatchObject({ type: "inbound", bufferId, event: { media_urls: [`https://relay.test/relay/media/${mediaId}`] } });
      expect(inbound).not.toHaveProperty("transferAuthority");
      const beforeAck = await download();
      expect(beforeAck.status).toBe(200);
      expect(new Uint8Array(await beforeAck.arrayBuffer())).toEqual(bytes);
      f.hermes.send({ type: "inbound_ack", bufferId });
      // Queue deletion has settled before the retained-custody download.
      await expect(f.hermes.next(80)).rejects.toThrow("websocket_frame_timeout");
      const afterAck = await download();
      expect(afterAck.status).toBe(200);
      expect(new Uint8Array(await afterAck.arrayBuffer())).toEqual(bytes);
      const output = Uint8Array.of(9, 8, 7, 0);
      const stockUpload = await SELF.fetch("https://relay.test/relay/media", { method: "POST",
        headers: { authorization: `Bearer ${token}`, "cf-connecting-ip": fixtureClientIp(f.gateway.accountId),
          "content-type": "application/pdf", "content-length": String(output.length), "x-media-filename": "out.pdf" }, body: output });
      expect(stockUpload.status).toBe(201);
      const outputId = (await stockUpload.json() as { id: string }).id;
      const ownDownload = await SELF.fetch(`https://relay.test/relay/media/${outputId}`, {
        headers: { authorization: `Bearer ${token}`, "cf-connecting-ip": fixtureClientIp(f.gateway.accountId) },
      });
      expect(ownDownload.status).toBe(200);
      expect(new Uint8Array(await ownDownload.arrayBuffer())).toEqual(output);
      f.hermes.send({ type: "outbound", requestId: "stock-media-output", action: { op: "send_media",
        chat_id: f.channel.channelId, content: "Output", media_kind: "document",
        source_url: `https://relay.test/relay/media/${outputId}`, filename: "out.pdf",
        metadata: { user_id: inbound.event.source.user_id } } });
      expect(await f.hermes.next()).toMatchObject({ result: { success: true } });
      const events = await f.request(`events?${f.query}&after=0`);
      expect(events.status).toBe(200);
      const page = await events.json() as { events: { messageId: string; eventId: string }[] };
      const event = page.events.find(e => e.messageId === "stock-media-output")!;
      const query = new URLSearchParams(f.query); query.set("eventId", event.eventId);
      const appDownload = await f.request(`media/${outputId}?${query}`);
      expect(appDownload.status).toBe(200);
      expect(new Uint8Array(await appDownload.arrayBuffer())).toEqual(output);
      await runInDurableObject(f.gateway.stub, (_instance, state) => {
        state.storage.sql.exec("UPDATE media_links SET expires_at=? WHERE media_id=?", Date.now() - 1, mediaId);
      });
      expect((await download()).status).toBe(404);
      await runInDurableObject(f.gateway.stub, (_instance, state) => {
        state.storage.sql.exec("UPDATE media_links SET expires_at=? WHERE media_id=?", Date.now() + 60_000, mediaId);
      });
      expect((await download()).status).toBe(200);
      await f.gateway.stub.deleteDevice({ ...f.gateway.access, deviceId: f.deviceId });
      await f.gateway.stub.registerDevice({ ...f.gateway.access, deviceId: f.deviceId });
      const afterRotation = await download();
      expect(afterRotation.status).toBe(200);
      expect(new Uint8Array(await afterRotation.arrayBuffer())).toEqual(bytes);
    } finally { f.hermes.close(); }
  });

  it("reconnects and drains legacy unbound content and an old governed envelope without a grant", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Old queue" });
    const first = await gateway.stub.submitUserMessage({ ...gateway.access, channelId: channel.channelId,
      clientMessageId: "legacy-unbound", text: "Legacy" });
    const second = await gateway.stub.submitUserMessage({ ...gateway.access, channelId: channel.channelId,
      clientMessageId: "legacy-governed", text: "Governed" });
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      const row = state.storage.sql.exec<Record<string, SqlStorageValue>>("SELECT * FROM inbound_queue WHERE buffer_id=?", second.bufferId).one();
      const oldPayload = JSON.stringify({ storageVersion: 3, contentKind: "governed_inbound",
        payload: { storageVersion: 1, fallbackText: "Governed", rich: null },
        transferBinding: { version: 1, manifestDigest: "0".repeat(64), deviceId: crypto.randomUUID(),
          deviceGeneration: crypto.randomUUID(), grantId: "0".repeat(64), grantRevision: 1,
          purpose: "agent", data: ["text"] } });
      const sealed = await encryptContent(oldPayload, { ...gateway.access, kind: "inbound", recordId: second.bufferId,
        direction: "app_to_hermes", channelId: channel.channelId, messageId: "legacy-governed",
        eventType: "inbound_message", createdAt: row.created_at as number, expiresAt: row.expires_at as number,
        revision: row.revision as number }, env, "rich_payload_v1");
      state.storage.sql.exec("UPDATE inbound_queue SET aad_version=?,key_version=?,nonce=?,ciphertext=? WHERE buffer_id=?",
        sealed.aadVersion, sealed.keyVersion, sealed.nonce, sealed.ciphertext, second.bufferId);
    });
    const original = await connectHermes(gateway.gatewayId, gateway.secret);
    original.send({ type: "hello", platform: "relay", botId: "" });
    await original.next();
    expect(await original.next()).toMatchObject({ type: "inbound", bufferId: first.bufferId });
    original.close(); await original.closed();
    const reconnected = await connectHermes(gateway.gatewayId, gateway.secret);
    try {
      reconnected.send({ type: "hello", platform: "relay", botId: "" });
      await reconnected.next();
      await receiveAndAck(reconnected, first.bufferId);
      expect((await receiveAndAck(reconnected, second.bufferId)).event).toMatchObject({ text: "Governed" });
      await expect(reconnected.next(80)).rejects.toThrow("websocket_frame_timeout");
      expect(await gateway.stub.getStatus(gateway.access)).toMatchObject({ queuedMessageCount: 0 });
    } finally { reconnected.close(); }
  });
  it.each(["unsubmitted", "expired", "forged"])("refuses %s app media with a stock bearer", async (custody) => {
    const f = await stockSetup();
    try {
      const media = await uploadStockMedia(f);
      if (custody !== "unsubmitted") {
        const sent = await f.request(`actions?${f.query}`, { type: "send_media", channelId: f.channel.channelId,
          clientMessageId: media.clientMessageId, mediaId: media.mediaId, mediaActionId: media.mediaActionId,
          mediaKind: "document", caption: "Custody control" });
        expect(sent.status).toBe(201);
        const bufferId = (await sent.json() as { bufferId: string }).bufferId;
        await f.hermes.next();
        await runInDurableObject(f.gateway.stub, (_instance, state) => {
          if (custody === "expired") {
            state.storage.sql.exec("UPDATE media_links SET expires_at=? WHERE media_id=?", Date.now() - 1, media.mediaId);
          } else {
            state.storage.sql.exec("UPDATE user_submissions SET client_message_id=? WHERE buffer_id=?", "forged-message", bufferId);
          }
        });
      }
      const token = await hermesAuthToken(f.gateway.gatewayId, f.gateway.secret);
      const response = await SELF.fetch(`https://relay.test/relay/media/${media.mediaId}`, {
        headers: { authorization: `Bearer ${token}`, "cf-connecting-ip": fixtureClientIp(f.gateway.accountId) } });
      expect(response.status).toBe(404);
      expect(await response.json()).toEqual({ error: "media_not_found" });
    } finally { f.hermes.close(); }
  });

  it("keeps submitted media custody after uploader revocation and re-registration", async () => {
    const f = await stockSetup();
    try {
      const media = await uploadStockMedia(f);
      const sent = await f.request(`actions?${f.query}`, { type: "send_media", channelId: f.channel.channelId,
        clientMessageId: media.clientMessageId, mediaId: media.mediaId, mediaActionId: media.mediaActionId,
        mediaKind: "document", caption: "Already handed off" });
      expect(sent.status).toBe(201);
      const bufferId = (await sent.json() as { bufferId: string }).bufferId;
      await f.hermes.next();
      const token = await hermesAuthToken(f.gateway.gatewayId, f.gateway.secret);
      const check = async () => {
        const response = await SELF.fetch(`https://relay.test/relay/media/${media.mediaId}`, {
          headers: { authorization: `Bearer ${token}`, "cf-connecting-ip": fixtureClientIp(f.gateway.accountId) } });
        expect(response.status).toBe(200);
        expect(new Uint8Array(await response.arrayBuffer())).toEqual(media.bytes);
      };
      await f.gateway.stub.deleteDevice({ ...f.gateway.access, deviceId: f.deviceId });
      await check();
      await f.gateway.stub.registerDevice({ ...f.gateway.access, deviceId: f.deviceId });
      await check();
      f.hermes.send({ type: "inbound_ack", bufferId });
      await expect(f.hermes.next(80)).rejects.toThrow("websocket_frame_timeout");
      await check();
    } finally { f.hermes.close(); }
  });

  it("drains an old governed media envelope and keeps stock custody after ack", async () => {
    const f = await stockSetup();
    f.hermes.close(); await f.hermes.closed();
    const media = await uploadStockMedia(f);
    const sent = await f.request(`actions?${f.query}`, { type: "send_media", channelId: f.channel.channelId,
      clientMessageId: media.clientMessageId, mediaId: media.mediaId, mediaActionId: media.mediaActionId,
      mediaKind: "document", caption: "Old photo" });
    expect(sent.status).toBe(201);
    const bufferId = (await sent.json() as { bufferId: string }).bufferId;
    await runInDurableObject(f.gateway.stub, async (_instance, state) => {
      const row = state.storage.sql.exec<Record<string, SqlStorageValue>>(
        "SELECT * FROM inbound_queue WHERE buffer_id=?", bufferId).one();
      const identity = { ...f.gateway.access, kind: "inbound" as const, recordId: bufferId,
        direction: "app_to_hermes" as const, channelId: f.channel.channelId, messageId: media.clientMessageId,
        eventType: "inbound_message", createdAt: row.created_at as number, expiresAt: row.expires_at as number,
        revision: row.revision as number };
      const decoded = await decryptContent({ aadVersion: row.aad_version as number,
        keyVersion: row.key_version as number, nonce: row.nonce as ArrayBuffer,
        ciphertext: row.ciphertext as ArrayBuffer }, identity, env);
      expect(decoded.storageFormat).toBe("media_payload_v1");
      const sealed = await encryptContent(JSON.stringify({ storageVersion: 3, contentKind: "governed_inbound",
        payload: JSON.parse(decoded.plaintext), transferBinding: { version: 1,
          manifestDigest: "0".repeat(64), deviceId: f.deviceId, deviceGeneration: f.device.deviceGeneration,
          grantId: "0".repeat(64), grantRevision: 1, purpose: "agent", data: ["document"] } }), identity, env, "media_payload_v1");
      state.storage.sql.exec("UPDATE inbound_queue SET aad_version=?,key_version=?,nonce=?,ciphertext=? WHERE buffer_id=?",
        sealed.aadVersion, sealed.keyVersion, sealed.nonce, sealed.ciphertext, bufferId);
    });
    const socket = await connectHermes(f.gateway.gatewayId, f.gateway.secret);
    try {
      socket.send({ type: "hello", platform: "relay", botId: "" });
      await socket.next();
      const inbound = await socket.next();
      expect(inbound).toMatchObject({ type: "inbound", bufferId, event: {
        media_urls: [`https://relay.test/relay/media/${media.mediaId}`] } });
      expect(inbound).not.toHaveProperty("transferAuthority");
      const token = await hermesAuthToken(f.gateway.gatewayId, f.gateway.secret);
      const check = async () => {
        const response = await SELF.fetch(`https://relay.test/relay/media/${media.mediaId}`, {
          headers: { authorization: `Bearer ${token}`, "cf-connecting-ip": fixtureClientIp(f.gateway.accountId) } });
        expect(response.status).toBe(200);
        expect(new Uint8Array(await response.arrayBuffer())).toEqual(media.bytes);
      };
      await check();
      socket.send({ type: "inbound_ack", bufferId });
      await expect(socket.next(80)).rejects.toThrow("websocket_frame_timeout");
      expect(await f.gateway.stub.getStatus(f.gateway.access)).toMatchObject({ queuedMessageCount: 0 });
      await check();
    } finally { socket.close(); }
  });

  it("returns quietly when queued media vanishes during the credential read", async () => {
    const f = await stockSetup();
    f.hermes.close(); await f.hermes.closed();
    const media = await uploadStockMedia(f);
    const sent = await f.request(`actions?${f.query}`, { type: "send_media", channelId: f.channel.channelId,
      clientMessageId: media.clientMessageId, mediaId: media.mediaId, mediaActionId: media.mediaActionId,
      mediaKind: "document", caption: "Gone during drain" });
    expect(sent.status).toBe(201);
    const bufferId = (await sent.json() as { bufferId: string }).bufferId;
    const socket = await connectHermes(f.gateway.gatewayId, f.gateway.secret);
    try {
      await withFixtureDrainCredentialBarrier(f.gateway, async () => {
        socket.send({ type: "hello", platform: "relay", botId: "" });
        expect(await socket.next()).toMatchObject({ type: "descriptor" });
        await f.gateway.stub.testWaitForCryptoBarrier();
        await runInDurableObject(f.gateway.stub, (_instance, state) => {
          state.storage.sql.exec("DELETE FROM inbound_queue WHERE buffer_id=?", bufferId);
          state.storage.sql.exec("DELETE FROM media_links WHERE link_kind='inbound_queue' AND link_id=?", bufferId);
        });
        await f.gateway.stub.testReleaseCryptoBarrier();
        await expect(socket.next(80)).rejects.toThrow("websocket_frame_timeout");
        // A fresh message proves the same socket is still usable after the vanished row.
        const next = await f.request("messages", { channelId: f.channel.channelId,
          clientMessageId: "after-vanished-row", text: "Still connected" });
        expect(next.status).toBe(201);
        await receiveAndAck(socket, (await next.json() as { bufferId: string }).bufferId);
      });
    } finally { await f.gateway.stub.testReleaseCryptoBarrier(); socket.close(); }
  });
});
