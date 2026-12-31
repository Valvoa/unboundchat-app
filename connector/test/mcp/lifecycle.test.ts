// SPDX-License-Identifier: MIT
import { assertReleased, rebind } from "../support/ports";
import { expect, test } from "bun:test";
import { mkdirSync, rmSync } from "node:fs";
import { join } from "node:path";
import { DeliveryStore } from "../../src/core/store";
import { startBindingPhoneMcp } from "../../src/mcp/index";
import { PhoneStore } from "../../src/mcp/store";
import type { AppTransport } from "../../src/core/app-transport";
import type { PhoneAppPort, PhoneAppTransport, PhoneRequestEvent } from "../../src/mcp/transport";

test("binding endpoints have separate secrets; closing and reopening SQLite preserves offline work", async () => {
  const root = join(import.meta.dir, `.data-${crypto.randomUUID()}`);
  mkdirSync(root, { mode: 0o700 });
  let store = new DeliveryStore(root);
  const first = store.createBinding("first").binding.id;
  const second = store.createBinding("second").binding.id;
  const ports = new Map<string, PhoneAppPort>();
  const events: PhoneRequestEvent[] = [];
  const transport: AppTransport & PhoneAppTransport = {
    attach() {}, publish() {}, transient() {}, async close() {},
    attachPhone(binding, port) { ports.set(binding, port); },
    detachPhone(binding) { ports.delete(binding); },
    publishPhone(event) { events.push(event); },
  };
  new PhoneStore(store, first).setEnabled("phone_calendar_list", true);
  let running = startBindingPhoneMcp(store, transport);
  try {
    expect(running.servers).toHaveLength(2);
    expect(ports.size).toBe(2);
    const a = running.servers.find(server => server.config.bindingId === first)!;
    const b = running.servers.find(server => server.config.bindingId === second)!;
    const token = a.config.token;
    expect(a.config.token).not.toBe(b.config.token);
    const call = (url: string, auth: string, args: unknown) => fetch(url, { method: "POST",
      headers: { authorization: `Bearer ${auth}`, "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: "call", method: "tools/call", params: { name: "phone_calendar_list", arguments: args } }) });
    const input = { operation_id: "9".repeat(32), phone_id: "8".repeat(32), conversation_id: null };
    expect((await call(b.url, token, input)).status).toBe(401);
    const queued = (await (await call(a.url, token, input)).json() as any).result.structuredContent;
    expect(queued.error.code).toBe("device_offline");
    expect(events).toHaveLength(0);
    await running.stop();
    assertReleased([a.url, b.url]);
    expect(ports.size).toBe(0);
    store.close();
    store = new DeliveryStore(root);
    running = await rebind(() => startBindingPhoneMcp(store, transport));
    const resumed = running.servers.find(server => server.config.bindingId === first)!;
    expect(resumed.config.token).toBe(token);
    expect(resumed.url).toBe(a.url);
    expect(new PhoneStore(store, first).enabled("phone_calendar_list")).toBe(true);
    ports.get(first)!.setOnline(first, input.phone_id, true);
    expect(events).toHaveLength(1);
    expect(events[0]!.request_id).toBe(queued.request_id);
    expect(events[0]!.arguments).toEqual(input);
    expect(() => ports.get(second)!.pending(first, input.phone_id, 0, 50)).toThrow();
  } finally {
    await running.stop();
    store.close();
    rmSync(root, { recursive: true, force: true });
  }
});
