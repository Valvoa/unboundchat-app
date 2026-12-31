// SPDX-License-Identifier: MIT
import { assertReleased } from "../support/ports";
import { afterEach, expect, test } from "bun:test";
import { mkdirSync, rmSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { DeliveryStore } from "../../src/core/store";
import { startPhoneMcp } from "../../src/mcp/server";
import type { PhoneAppPort, PhoneRequestEvent } from "../../src/mcp/transport";
import { printHermesPhoneConfig, writeHermesPhoneConfig, phoneTokenVariable } from "../../src/mcp/config";
import { hash } from "../../src/shared/security";

const roots: string[] = [];
const stops: (() => Promise<void>)[] = [];
afterEach(async () => {
  for (const stop of stops.splice(0)) await stop();
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});
const phone = "1".repeat(32);
function args(extra = {}) {
  return { operation_id: crypto.randomUUID().replaceAll("-", ""), phone_id: phone,
    conversation_id: null, precision: "coarse", max_age_s: 0, ...extra };
}
async function fixture(online = true, clock = { now: Date.now() }, beforeCall?: () => Promise<void>) {
  const root = join(import.meta.dir, `.data-${crypto.randomUUID()}`);
  mkdirSync(root, { mode: 0o700 }); roots.push(root);
  const store = new DeliveryStore(root);
  const binding = store.createBinding("main").binding.id;
  const events: PhoneRequestEvent[] = [];
  let onPublished!: (event: PhoneRequestEvent) => void;
  const published = new Promise<PhoneRequestEvent>(resolve => { onPublished = resolve; });
  let app!: PhoneAppPort;
  const media = new Map<string, Uint8Array>();
  const transport = {
    attachPhone(_bindingId: string, port: PhoneAppPort) { app = port; },
    publishPhone(event: PhoneRequestEvent) { events.push(event); onPublished(event); },
    async readPhoneMedia(_binding: string, _phone: string, mediaId: string) { return media.get(mediaId)!; },
  };
  let server = startPhoneMcp({ store, bindingId: binding, transport, waitMs: 35, now: () => clock.now });
  server.setToolEnabled("phone_location_get", true);
  if (online) app.setOnline(binding, phone, true);
  stops.push(async () => { await server.stop(); store.close(); });
  const token = server.config.token;
  async function rpc(method: string, params = {}, id: string | number = crypto.randomUUID(), secret = token) {
    if (method === "tools/call" && beforeCall) await beforeCall();
    const response = await fetch(server.url, { method: "POST", headers: {
      authorization: `Bearer ${secret}`, "content-type": "application/json",
      accept: "application/json, text/event-stream",
    }, body: JSON.stringify({ jsonrpc: "2.0", id, method, params }) });
    return { response, body: await response.json() as any };
  }
  return { root, store, binding, events, published, get app() { return app; }, get server() { return server; }, rpc, media, clock,
    async restart() {
      const oldUrl = server.url;
      await server.stop();
      assertReleased([oldUrl]);
      server = startPhoneMcp({ port: 0, store, bindingId: binding, transport, waitMs: 35, now: () => clock.now });
    },
  };
}

test("MCP client lists tools, saves one phone request, returns the phone answer", async () => {
  // Keep the HTTP send behind the old 5 ms guess; publication is the real signal.
  const f = await fixture(true, undefined, () => Bun.sleep(15));
  const init = await f.rpc("initialize", { protocolVersion: "2025-03-26", capabilities: {}, clientInfo: { name: "test", version: "1" } });
  expect(init.body.result.protocolVersion).toBe("2025-03-26");
  const listed = await f.rpc("tools/list");
  expect(listed.body.result.tools.map((t: any) => t.name)).toContain("phone_location_get");
  const input = args();
  const calling = f.rpc("tools/call", { name: "phone_location_get", arguments: input });
  try {
    const event = await f.published;
    expect(f.events).toHaveLength(1);
    expect(event.type).toBe("phone_request");
    expect(event.arguments).toEqual(input);
    expect(f.app.pending(f.binding, phone, 0, 50).items).toHaveLength(1);
    const answer = { lat_e7: 123, lon_e7: 456, accuracy_mm: 1000, sampled_at_ms: Date.now(), cached: false, precision: "coarse" };
    f.app.complete(f.binding, phone, event.request_id, { state: "succeeded", effect: "confirmed", result: answer, error: null });
    const result = (await calling).body.result;
    expect(result.isError).toBe(false);
    expect(result.structuredContent.result).toEqual(answer);
    expect(JSON.parse(result.content[0].text)).toEqual(result.structuredContent);
  } finally { await calling; }
});

test("timeout and offline return not available, never success", async () => {
  const f = await fixture();
  const timed = (await f.rpc("tools/call", { name: "phone_location_get", arguments: args() })).body.result;
  expect(timed.isError).toBe(true);
  expect(timed.structuredContent.error.code).toBe("timed_out");
  expect(timed.structuredContent.effect).toBe("unknown");
  expect(timed.content.map((c: any) => c.text).join("\n")).toContain("not available right now");
  f.app.setOnline(f.binding, phone, false);
  const offline = (await f.rpc("tools/call", { name: "phone_location_get", arguments: args() })).body.result;
  expect(offline.isError).toBe(true);
  expect(offline.structuredContent.error.code).toBe("device_offline");
  expect(offline.structuredContent.state).toBe("queued");
  expect(f.events).toHaveLength(1);
});

test("duplicate call ids and operation ids dispatch once; changed payload conflicts", async () => {
  const f = await fixture();
  const input = args();
  const first = f.rpc("tools/call", { name: "phone_location_get", arguments: input }, "same-call");
  const second = f.rpc("tools/call", { name: "phone_location_get", arguments: input }, "same-call");
  await f.published;
  expect(f.events).toHaveLength(1);
  const event = f.events[0]!;
  f.app.complete(f.binding, phone, event.request_id, { state: "denied", effect: "none", result: null,
    error: { code: "approval_denied", retryable: false, retry_after_ms: 0 } });
  expect((await first).body.result).toEqual((await second).body.result);
  expect((await f.rpc("tools/call", { name: "phone_location_get", arguments: input }, "new-call")).body.result.structuredContent.request_id).toBe(event.request_id);
  const conflict = (await f.rpc("tools/call", { name: "phone_location_get", arguments: { ...input, max_age_s: 1 } })).body.result;
  expect(conflict.structuredContent.error.code).toBe("idempotency_conflict");
  expect(f.events).toHaveLength(1);
});

test("wrong secret is refused; disabled tool is hidden and refused", async () => {
  const f = await fixture();
  expect((await f.rpc("tools/list", {}, "wrong", "wrong")).response.status).toBe(401);
  f.server.setToolEnabled("phone_location_get", false);
  expect((await f.rpc("tools/list")).body.result.tools.map((t: any) => t.name)).not.toContain("phone_location_get");
  expect((await f.rpc("tools/call", { name: "phone_location_get", arguments: args() })).body.result.isError).toBe(true);
  expect(f.events).toHaveLength(0);
});

test("operational log excludes canary arguments, results and credentials", async () => {
  const f = await fixture();
  f.server.setToolEnabled("phone_contacts_search", true);
  const input = { operation_id: "2".repeat(32), phone_id: phone, conversation_id: null, query: "CANARY_PRIVATE_QUERY", cursor: null, limit: 1 };
  const calling = f.rpc("tools/call", { name: "phone_contacts_search", arguments: input });
  await f.published;
  f.app.complete(f.binding, phone, f.events[0]!.request_id, { state: "succeeded", effect: "confirmed", result: { items: ["CANARY_PRIVATE_RESULT"] }, error: null });
  await calling;
  const log = f.store.logs(1000).join("\n");
  expect(log).toContain("phone_request_saved");
  for (const value of [input.query, "CANARY_PRIVATE_RESULT", f.server.config.token, input.operation_id]) expect(log).not.toContain(value);
});

test("queued offline work is sent once on reconnect; restart retains receipt and dedup key", async () => {
  const f = await fixture(false);
  const input = args();
  const first = (await f.rpc("tools/call", { name: "phone_location_get", arguments: input })).body.result;
  expect(f.events).toHaveLength(0);
  await f.restart();
  f.app.setOnline(f.binding, phone, true);
  f.app.setOnline(f.binding, phone, true);
  expect(f.events).toHaveLength(1);
  expect(f.events[0]!.request_id).toBe(first.structuredContent.request_id);
  const answer = { state: "succeeded" as const, effect: "confirmed" as const, result: { cached: true }, error: null };
  f.app.complete(f.binding, phone, f.events[0]!.request_id, answer);
  f.app.complete(f.binding, phone, f.events[0]!.request_id, answer);
  await f.restart();
  const retry = (await f.rpc("tools/call", { name: "phone_location_get", arguments: input })).body.result;
  expect(retry.structuredContent.request_id).toBe(first.structuredContent.request_id);
  expect(retry.structuredContent.result).toEqual(answer.result);
  expect(f.events).toHaveLength(1);
});

test("expired offline work is not delivered; retries keep the saved request", async () => {
  const f = await fixture(false);
  f.server.setToolEnabled("phone_geofence_set", true);
  const input = { operation_id: "3".repeat(32), phone_id: phone, conversation_id: null, geofence_id: "home",
    lat_e7: 0, lon_e7: 0, radius_m: 100, transitions: ["enter"], expires_at_ms: f.clock.now + 1000 };
  const first = (await f.rpc("tools/call", { name: "phone_geofence_set", arguments: input })).body.result;
  f.clock.now += 1001;
  f.app.setOnline(f.binding, phone, true);
  expect(f.events).toHaveLength(0);
  const retry = (await f.rpc("tools/call", { name: "phone_geofence_set", arguments: input })).body.result;
  expect(retry.structuredContent.request_id).toBe(first.structuredContent.request_id);
  expect(retry.structuredContent.state).toBe("expired");
});

test("status and cancellation are binding scoped; cancellation after dispatch is too late", async () => {
  const f = await fixture(false);
  const first = (await f.rpc("tools/call", { name: "phone_location_get", arguments: args() })).body.result.structuredContent;
  const cancelled = (await f.rpc("tools/call", { name: "phone_request_cancel", arguments: { request_id: first.request_id } })).body.result.structuredContent;
  expect(cancelled.state).toBe("cancelled");
  f.app.setOnline(f.binding, phone, true);
  expect(f.events).toHaveLength(0);
  await f.rpc("tools/call", { name: "phone_location_get", arguments: args() });
  const event = f.events[0]!;
  const tooLate = (await f.rpc("tools/call", { name: "phone_request_cancel", arguments: { request_id: event.request_id } })).body.result.structuredContent;
  expect(tooLate.error.code).toBe("too_late");
  const other = await fixture();
  expect((await other.rpc("tools/call", { name: "phone_request_status", arguments: { request_id: event.request_id } })).body.result.structuredContent.error.code).toBe("not_found");
  expect(() => f.app.complete(f.binding, "2".repeat(32), event.request_id, { state: "succeeded", effect: "confirmed", result: {}, error: null })).toThrow();
  expect(() => f.app.pending(other.binding, phone, 0, 50)).toThrow();
});

test("phone wait can end at approval; disabling a tool fences a late answer", async () => {
  const f = await fixture();
  const calling = f.rpc("tools/call", { name: "phone_location_get", arguments: args() });
  await f.published;
  const requestId = f.events[0]!.request_id;
  f.app.complete(f.binding, phone, requestId, { state: "awaiting_user", effect: "none", result: null, error: null });
  const waiting = (await calling).body.result;
  expect(waiting.isError).toBe(false);
  expect(waiting.structuredContent.state).toBe("awaiting_user");
  f.server.setToolEnabled("phone_location_get", false);
  expect(() => f.app.complete(f.binding, phone, requestId, { state: "succeeded", effect: "confirmed", result: {}, error: null })).toThrow();
  const status = (await f.rpc("tools/call", { name: "phone_request_status", arguments: { request_id: requestId } })).body.result;
  expect(status.structuredContent.effect).toBe("unknown");
});

test("browser origins, rebound hosts, bad JSON and bad arguments are refused", async () => {
  const f = await fixture();
  const headers = { authorization: `Bearer ${f.server.config.token}`, "content-type": "application/json" };
  expect((await fetch(f.server.url, { method: "POST", headers: { ...headers, origin: "http://localhost" }, body: "{}" })).status).toBe(403);
  expect((await fetch(f.server.url, { method: "POST", headers: { ...headers, host: "attacker.test" }, body: "{}" })).status).toBe(403);
  expect((await fetch(f.server.url, { headers })).status).toBe(405);
  expect((await fetch(f.server.url, { method: "HEAD", headers })).headers.get("content-type")).toBe("application/json");
  const malformed = await fetch(f.server.url, { method: "POST", headers, body: "{" });
  expect((await malformed.json() as any).error.code).toBe(-32700);
  expect((await f.rpc("tools/call", { name: "phone_location_get", arguments: args({ surprise: true }) })).body.error.code).toBe(-32602);
  expect((await f.rpc("tools/call", { name: "phone_location_get", arguments: args({ conversation_id: crypto.randomUUID() }) })).body.result.structuredContent.error.code).toBe("context_unverified");
  expect(f.events).toHaveLength(0);
});

test("a known conversation is carried as a claim; it never proves authority", async () => {
  const f = await fixture();
  const conversation = f.store.binding(f.binding).root_id;
  await f.rpc("tools/call", { name: "phone_location_get", arguments: args({ conversation_id: conversation }) });
  expect(f.events[0]!.conversation_id).toBe(conversation);
  expect(f.events[0]!.context_verified).toBe(false);
});

test("media returns a scoped resource link; reading checks hash, scope and revocation", async () => {
  const f = await fixture();
  f.server.setToolEnabled("phone_camera_capture", true);
  const input = { operation_id: "4".repeat(32), phone_id: phone, conversation_id: null, facing: "world" };
  const calling = f.rpc("tools/call", { name: "phone_camera_capture", arguments: input });
  await f.published;
  const data = new Uint8Array([1, 2, 3]);
  f.media.set("image-one", data);
  const blob = { media_id: "image-one", mime: "image/png", size_bytes: data.byteLength, sha256: hash(data), expires_at_ms: f.clock.now + 60000 };
  f.app.complete(f.binding, phone, f.events[0]!.request_id, { state: "succeeded", effect: "confirmed", result: blob, error: null });
  const result = (await calling).body.result;
  const uri = result.content.find((item: any) => item.type === "resource_link").uri;
  expect(uri).toStartWith("unbound-phone://");
  expect((await f.rpc("resources/read", { uri })).body.result.contents[0].blob).toBe(Buffer.from(data).toString("base64"));
  f.media.set("image-one", new Uint8Array([3, 2, 1]));
  expect((await f.rpc("resources/read", { uri })).body.error.message).toBe("invalid_phone_media");
  const other = await fixture();
  expect((await other.rpc("resources/read", { uri })).body.error).toBeDefined();
  f.server.setToolEnabled("phone_camera_capture", false);
  expect((await f.rpc("resources/read", { uri })).body.error).toBeDefined();
});

test("Hermes export prints no secret and writes private per-binding config and env files", async () => {
  const f = await fixture();
  const printed: string[] = [];
  printHermesPhoneConfig(f.root, f.binding, line => printed.push(line));
  const config = JSON.parse(printed.join(""));
  expect(config.mcp_servers.unbound_phone.url).toBe(f.server.url);
  expect(config.mcp_servers.unbound_phone.headers.Authorization).toBe(`Bearer \${${phoneTokenVariable(f.binding)}}`);
  expect(printed.join("")).not.toContain(f.server.config.token);
  const paths = writeHermesPhoneConfig(f.root, f.binding);
  expect(readFileSync(paths.envPath, "utf8")).toContain(f.server.config.token);
  expect(JSON.parse(readFileSync(paths.configPath, "utf8"))).toEqual(config);
  for (const path of Object.values(paths)) expect(statSync(path).mode & 0o777).toBe(0o600);
});
