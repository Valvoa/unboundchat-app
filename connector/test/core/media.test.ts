// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { createHash, createHmac } from "node:crypto";
import { readdirSync, statSync } from "node:fs";
import { join } from "node:path";
import { MAX_MEDIA_PLAINTEXT_BYTES } from "../../../relay/src/limits";
import { isV3Contract } from "../../../relay/src/conversation-protocol";
import { harness } from "./helpers";
const digest = (bytes: Uint8Array) => createHash("sha256").update(bytes).digest("hex");
function bearer(id: string, secret: string) {
  const signed = `${id}:${Math.floor(Date.now() / 1000) + 300}`;
  return Buffer.from(`${signed}:${createHmac("sha256", secret).update(signed).digest("hex")}`).toString("base64url");
}
test("stock media upload/download is private, bounded and uses local source references", async () => {
  const h = await harness("stock-media");
  try {
    await h.register();
    const root = await h.root(), hermes = await h.connect(), bytes = Buffer.from("private media canary");
    const headers = { authorization: `Bearer ${bearer(h.credentials.gatewayId, h.credentials.secret)}`, "content-type": "text/plain; charset=utf-8", "x-media-filename": "canary-file.txt" };
    const uploaded = await fetch(h.running.listenUrl + "/relay/media", { method: "POST", headers, body: bytes });
    expect(uploaded.status).toBe(200);
    const media = await uploaded.json() as any;
    const downloaded = await fetch(`${h.running.listenUrl}/relay/media/${media.id}`, { headers });
    expect(Buffer.from(await downloaded.arrayBuffer())).toEqual(bytes);
    expect(statSync(join(h.dir, "media", media.id + ".blob")).mode & 0o777).toBe(0o600);
    const result = await hermes.action({
      op: "send_media", chat_id: root.channelId, media_kind: "document", source_url: `${h.running.listenUrl}/relay/media/${media.id}`, content: "a caption", metadata: {}
    });
    expect(result.success).toBe(true);
    const page = await (await h.request("/events?after=0")).json() as any;
    expect(isV3Contract("EventPage", page)).toBe(true);
    expect(page.events[0].metadata.media).toMatchObject({ size: bytes.length, sha256: digest(bytes), filename: "canary-file.txt" });
    expect((await h.request(`/devices/${h.deviceId}/ack`, "POST", { throughCursor: page.nextCursor })).status).toBe(409);
    const disposition = {
      eventId: page.events[0].eventId, mediaId: media.id, disposition: "saved", size: bytes.length, sha256: digest(bytes)
    };
    const ack = await h.request(`/devices/${h.deviceId}/ack`, "POST", { throughCursor: page.nextCursor, mediaDispositions: [disposition] });
    expect(ack.status).toBe(200);
    expect(isV3Contract("AckResult", await ack.json())).toBe(true);
    const tooLarge = await fetch(h.running.listenUrl + "/relay/media", { method: "POST", headers: { ...headers, "content-type": "application/octet-stream" }, body: Buffer.alloc(MAX_MEDIA_PLAINTEXT_BYTES + 1) });
    expect(tooLarge.status).toBe(413);
    expect(await hermes.action({
      op: "send_media", chat_id: root.channelId, source_url: "file:///private/file", media_kind: "document", content: "", metadata: {}
    })).toEqual({ success: false, error: "unsupported_media_source" });
    expect((await h.core.readLog(h.dir, 1000)).join("\n")).not.toMatch(/private media canary|canary-file|a caption/);
  }
  finally {
    await h.cleanup();
  }
});
test("app media upload stays provisional; send and restart keep its exact scope and hash", async () => {
  const h = await harness("app-media");
  try {
    await h.register();
    const root = await h.root(), conversationId = crypto.randomUUID(), clientMessageId = crypto.randomUUID(), mediaActionId = crypto.randomUUID(), bytes = Buffer.from("media bytes");
    const upload = () => fetch(`${h.running.listenUrl}/v1/relay/gateways/${h.credentials.gatewayId}/media?${h.query()}`, {
      method: "POST", headers: {
        authorization: `Bearer ${h.token}`, "content-type": "text/plain", "x-hermes-channel-id": root.channelId, "x-hermes-conversation-id": conversationId, "x-client-message-id": clientMessageId, "x-media-action-id": mediaActionId, "x-media-kind": "document", "x-media-sha256": digest(bytes), "x-media-filename-utf8": Buffer.from("file.txt").toString("base64url")
      }, body: bytes
    });
    const first = await upload();
    expect(first.status).toBe(201);
    const status = await first.json() as any;
    expect(isV3Contract("MediaActionStatus", status)).toBe(true);
    expect((await h.running.status()).bindings[0]!.conversations).toBe(1);
    expect(await (await upload()).json()).toEqual(status);
    const action = {
      type: "send_media", channelId: root.channelId, conversationId, clientMessageId, mediaActionId, mediaId: status.mediaId, mediaKind: "document", caption: "caption"
    };
    expect((await h.request("/actions", "POST", action)).status).toBe(201);
    await h.restart();
    const hermes = await h.connect(), frame = await hermes.next();
    expect(frame.event.source.thread_id).toBe(conversationId);
    expect(frame.event.media[0]).toMatchObject({ mime: "text/plain", filename: "file.txt", size: bytes.length });
    const stock = await fetch(frame.event.media_urls[0], { headers: { authorization: `Bearer ${bearer(h.credentials.gatewayId, h.credentials.secret)}` } });
    expect(Buffer.from(await stock.arrayBuffer())).toEqual(bytes);
    const committed = await (await h.request(`/media-actions/${mediaActionId}`)).json();
    expect(isV3Contract("MediaActionStatus", committed)).toBe(true);
    const page = await (await h.request("/events?after=0")).json() as any;
    const own = await h.request(`/media/${status.mediaId}?eventId=${page.events[0].eventId}&channelId=${root.channelId}&conversationId=${conversationId}`);
    expect(own.status).toBe(200);
    expect(Buffer.from(await own.arrayBuffer())).toEqual(bytes);
    const wrong = await h.request(`/media/${status.mediaId}?eventId=${page.events[0].eventId}&channelId=${root.channelId}&conversationId=${root.conversationId}`);
    expect(wrong.status).toBe(403);
    expect(readdirSync(join(h.dir, "media"))).toHaveLength(1);
  }
  finally {
    await h.cleanup();
  }
});

test("stock HTTP media references are fetched without credentials and bounded before commit", async () => {
  const h = await harness("http-media");
  let reads = 0;
  const source = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    fetch(request) {
      expect(request.headers.has("authorization")).toBe(false);
      reads++;
      if (new URL(request.url).pathname === "/big")
        return new Response(Buffer.alloc(MAX_MEDIA_PLAINTEXT_BYTES + 1), { headers: { "content-type": "text/plain" } });
      return new Response("fetched media", { headers: { "content-type": "text/plain; charset=utf-8" } });
    },
  });
  try {
    await h.register(); const root = await h.root(), hermes = await h.connect();
    const action = { op: "send_media", chat_id: root.channelId, media_kind: "document", source_url: `http://127.0.0.1:${source.port}/asset`, filename: "result.txt", content: "", metadata: {} };
    const requestId = crypto.randomUUID();
    expect(await hermes.action(action, requestId)).toMatchObject({ success: true });
    expect(await hermes.action(action, requestId)).toMatchObject({ success: true });
    expect(reads).toBe(1);
    expect(await hermes.action({ ...action, source_url: `http://127.0.0.1:${source.port}/big` })).toEqual({ success: false, error: "media_too_large" });
    const page = await (await h.request("/events?after=0")).json() as any;
    expect(page.events).toHaveLength(1);
    expect(page.events[0].metadata.media).toMatchObject({ size: 13, mime: "text/plain", filename: "result.txt" });
  } finally { await h.cleanup(); await source.stop(true); }
});
