// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, statSync } from "node:fs";
import { join } from "node:path";
import { createConnectorCore } from "../../src/core";
import { DeliveryStore } from "../../src/core/store";
import { FakeGateway } from "../openclaw/fake-gateway";
import { capabilities, resetPhonePort, stopAndCheckPhones } from "./helpers";
import { runCli } from "../../src/cli/main";
import { openControl } from "../../src/cli/control";
import { PhoneStore } from "../../src/mcp/store";
import { phoneTokenVariable } from "../../src/mcp/config";

function scratch() {
  const base = join(import.meta.dir, ".integration");
  mkdirSync(base, { recursive: true, mode: 0o700 });
  return mkdtempSync(join(base, "run-"));
}
// The OpenClaw test needs ~4.5 s on an idle machine, against bun's default 5 s
// test timeout, and two to three times that on a loaded gate runner. `until` gives up
// well inside the test timeout, so a condition that never arrives fails with its
// own message instead of bun killing the test while its body keeps running.
const testTimeoutMs = 30_000, waitTimeoutMs = 10_000;
async function until(check: () => boolean | Promise<boolean>) {
  const end = Date.now() + waitTimeoutMs;
  while (!await check()) {
    if (Date.now() >= end) throw new Error("integration_wait_timed_out");
    await Bun.sleep(20);
  }
}

test("local identity is short lived, single use, binding scoped, browser denied and required on redeem", async () => {
  const dir = scratch(), core = createConnectorCore();
  const config = { devPlaintext: true, dataDir: dir, listen: { host: "127.0.0.1", port: 0 } };
  const a = await core.createBinding(config, "a"), b = await core.createBinding(config, "b");
  const running = await core.startConnector(config);
  const url = running.listenUrl + new URL(a.hermesEnrollEnv!.GATEWAY_RELAY_IDP_TOKEN_URL!).pathname;
  const enroll = (gatewayId: string, token: string, identity = "") => fetch(running.listenUrl + "/relay/enroll", { method: "POST", headers: { authorization: `Bearer ${identity}` }, body: JSON.stringify({ gatewayId, enrollmentToken: token }) });
  try {
    expect((await fetch(url, { method: "POST" })).status).toBe(405);
    expect((await fetch(url, { headers: { origin: "http://localhost" } })).status).toBe(403);
    expect((await fetch(url.replace(a.binding.id, b.binding.id))).status).toBe(403);
    const response = await fetch(url);
    expect(response.headers.get("cache-control")).toBe("no-store");
    const identity = (await response.json() as any).access_token;
    expect(typeof identity).toBe("string");
    expect((await fetch(url)).status).toBe(403);
    expect((await enroll(b.binding.id, a.enrollmentToken, identity)).status).toBe(403);
    expect((await enroll(a.binding.id, a.enrollmentToken)).status).toBe(403);
    expect((await enroll(a.binding.id, a.enrollmentToken, identity)).status).toBe(200);
    expect((await enroll(a.binding.id, a.enrollmentToken, identity)).status).toBe(403);
    const store = new DeliveryStore(dir);
    store.db.query("UPDATE enrollment_grants SET expires_at=0 WHERE binding_id=?").run(b.binding.id);
    store.close();
    const expired = running.listenUrl + new URL(b.hermesEnrollEnv!.GATEWAY_RELAY_IDP_TOKEN_URL!).pathname;
    expect((await fetch(expired)).status).toBe(403);
    expect((await enroll(b.binding.id, b.enrollmentToken)).status).toBe(403);
    const logs = (await core.readLog(dir, 1000)).join("");
    expect(logs.includes(identity)).toBe(false);
    expect(logs.includes(a.enrollmentToken)).toBe(false);
  } finally { await running.stop(); rmSync(dir, { recursive: true, force: true }); }
});

test("OpenClaw uses app authorization, common paging/ACKs, first-send identity and replay without duplicates", async () => {
  const dir = scratch(), gateway = new FakeGateway(), core = createConnectorCore();
  const config = { devPlaintext: true, dataDir: dir, listen: { host: "127.0.0.1", port: 0 } };
  const binding = await core.createOpenClawBinding!(config, "claw", gateway.url);
  let running = await core.startConnector(config);
  const token = readFileSync(join(dir, "dev-transport.token"), "utf8");
  const deviceId = crypto.randomUUID();
  let generation = "", revision = 0;
  const request = (path: string, method = "GET", body?: unknown, scoped = true) => fetch(`${running.listenUrl}/v1/relay/gateways/${binding.id}${path}${path.includes("?") ? "&" : "?"}protocolVersion=3&accept=${capabilities.join(",")}${scoped ? `&deviceId=${deviceId}&deviceGeneration=${generation}&capabilityRevision=${revision}` : ""}`, {
    method, headers: { authorization: `Bearer ${token}`, "content-type": "application/json" }, ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
  try {
    generation = (await (await request("/devices", "POST", { deviceId }, false)).json() as any).deviceGeneration;
    revision = (await (await request(`/devices/${deviceId}/capability-profile`, "PUT", { deviceGeneration: generation, expectedRevision: 0, capabilities }, false)).json() as any).capabilityRevision;
    let conversation: any;
    await until(async () => {
      conversation = (await (await request("/conversations?after=0")).json() as any).conversations?.[0];
      return !!conversation && running.status().bindings[0]?.openclawState === "connected";
    });
    expect((await core.listBindings(dir))[0]).toEqual(binding);
    const action = { type: "send_text", channelId: conversation.channelId, conversationId: crypto.randomUUID(), clientMessageId: crypto.randomUUID(), text: "private-integration" };
    const stale = generation; generation = crypto.randomUUID();
    expect((await request("/actions", "POST", action)).status).toBe(403);
    generation = stale;
    expect(gateway.requests.some(r => r.method === "chat.send")).toBe(false);
    const concurrent = await Promise.all([request("/actions", "POST", action), request("/actions", "POST", action)]);
    expect(concurrent.map(response => response.status)).toEqual([201, 201]);
    const accepted = await concurrent[0]!.json() as any;
    expect(await concurrent[1]!.json()).toEqual(accepted);
    expect(accepted.type).toBe("message_accepted");
    expect(await (await request("/actions", "POST", action)).json()).toEqual(accepted);
    expect(gateway.requests.filter(r => r.method === "chat.send")).toHaveLength(1);
    expect(gateway.requests.filter(r => r.method === "sessions.create")).toHaveLength(1);
    const session = gateway.sessions[1];
    gateway.chat(session.key, `run-${action.clientMessageId}`, "final", 1, { deltaText: "private-result" });
    await until(async () => (await (await request("/events?after=0&limit=100")).json() as any).events?.length === 2);
    const page = await (await request("/events?after=0&limit=100")).json() as any;
    expect(page.events.every((event: any) => event.conversationId === action.conversationId && event.channelId === conversation.channelId)).toBe(true);
    expect(page.events.map((event: any) => event.sequence)).toEqual([1, 2]);
    const ack = await request(`/devices/${deviceId}/ack`, "POST", { throughCursor: page.nextCursor });
    expect(ack.status).toBe(200);
    await stopAndCheckPhones(running);
    resetPhonePort(config.dataDir);
    running = await core.startConnector(config);
    await until(() => running.status().bindings[0]?.openclawState === "connected");
    expect((await (await request("/events?after=0&limit=100")).json() as any).events.map((e: any) => e.eventId)).toEqual(page.events.map((e: any) => e.eventId));
    expect(await (await request("/actions", "POST", action)).json()).toEqual(accepted);
    expect(running.status().bindings[0]!.queuedToApp).toBe(0);
    const routes = (await (await request("/conversations?after=0")).json() as any).conversations;
    const created = routes.find((r: any) => r.conversationId === action.conversationId);
    const renamed = await request(`/conversations/${created.conversationId}`, "PATCH", { channelId: created.channelId, expectedRevision: created.revision, clientActionId: crypto.randomUUID(), title: "New title" });
    expect(renamed.status).toBe(200);
    const updated = await renamed.json() as any;
    expect(updated.title).toBe("New title");
    expect((await request(`/conversations/${created.conversationId}`, "DELETE", { channelId: created.channelId, expectedRevision: updated.revision, clientActionId: crypto.randomUUID() })).status).toBe(200);
    expect((await request("/actions", "POST", { ...action, clientMessageId: crypto.randomUUID() })).status).toBe(410);
    await stopAndCheckPhones(running);
    resetPhonePort(config.dataDir);
    running = await core.startConnector(config);
    await until(() => running.status().bindings[0]?.openclawState === "connected");
    const afterHide = await (await request("/events?after=0&limit=100")).json() as any;
    expect(afterHide.events).toEqual([]);
    expect(afterHide.kind).toBe("gap");
  } finally { await running.stop(); await gateway.close(); rmSync(dir, { recursive: true, force: true }); }
}, testTimeoutMs);

test("running serve discovers/revokes bindings, reports pairing and MCP; CLI exports no MCP secret", async () => {
  const dir = scratch(), gateway = new FakeGateway(), core = createConnectorCore();
  gateway.paired = false;
  gateway.pairingRequestId = "local-connector-pair";
  const config = { devPlaintext: true, dataDir: dir, listen: { host: "127.0.0.1", port: 0 } };
  const running = await core.startConnector(config);
  // openControl first probes for a running connector and expects ENOENT. Under
  // `bun test` (1.3.14), node:net can raise that ENOENT synchronously inside
  // connect, before liveStatus attaches its error handler, while the call is
  // still in the task the runner started; bun then fails the test with
  // "connect ENOENT .../control.sock". From an event-loop task the error
  // reaches the handler as intended.
  await new Promise(resolve => setImmediate(resolve));
  const close = await openControl(dir, () => running.status());
  const output: string[] = [];
  const invoke = (args: string[]) => runCli([...args, "--data-dir", dir, "--listen", new URL(running.listenUrl).host], { core, stdout: line => output.push(line), stderr: line => output.push(line), which: () => null, execute: async () => ({ code: 0, stdout: "yes" }) });
  try {
    expect(await invoke(["bindings", "add", "--kind", "openclaw", "--url", gateway.url])).toBe(0);
    const binding = (await core.listBindings(dir))[0]!;
    expect(binding.kind).toBe("openclaw");
    await until(() => running.status().bindings[0]?.openclawState === "pairing_pending");
    expect(await invoke(["status"])).toBe(0);
    expect(output.join("\n")).toContain("OpenClaw pairing_pending");
    // This harness starts plaintext directly; its CLI config cannot start E2E.
    // Healthy engine/MCP status must not hide the missing production routing.
    expect(await invoke(["doctor"]), output.join("\n")).toBe(3);
    expect(output.join("\n")).toContain("FAIL e2e: e2e_tls_required");
    expect(output.join("\n")).toContain("openclaw devices approve local-connector-pair");
    expect((await core.readLog(dir, 1000)).join()).not.toContain("local-connector-pair");
    expect(output.join("\n")).toContain("OK mcp-1: MCP endpoint is reachable.");
    expect(await invoke(["bindings", "mcp", binding.id])).toBe(0);
    const store = new DeliveryStore(dir), phone = new PhoneStore(store, binding.id);
    const config = phone.config();
    expect(phone.tools().map(t => t.name).sort()).toEqual(["phone_capabilities", "phone_request_cancel", "phone_request_status"]);
    expect(output.join("\n")).toContain(`Bearer \${${phoneTokenVariable(binding.id)}}`);
    expect(output.join("\n").includes(config.token)).toBe(false);
    store.close();
    const envPath = output.find(line => line.startsWith("Private token export:"))!.split(" ")[3]!.replace(/\.$/, "");
    expect(statSync(envPath).mode & 0o777).toBe(0o600);
    const mcpUrl = running.status().bindings[0]!.mcpUrl!;
    await core.removeBinding(dir, binding.id);
    await until(() => gateway.sockets.size === 0);
    await until(async () => {
      try { const response = await fetch(mcpUrl); await response.body?.cancel(); return false; }
      catch (error) { return error instanceof Error; }
    });
    expect(running.status().bindings).toHaveLength(0);
  } finally { await close(); await running.stop(); await gateway.close(); rmSync(dir, { recursive: true, force: true }); }
}, testTimeoutMs);
