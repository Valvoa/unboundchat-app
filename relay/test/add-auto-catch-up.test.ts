// SPDX-License-Identifier: MIT
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import core from "../../protocol/vectors/trusted-add-auto-v1-r7.json";
import vectors from "../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json";
import { AddAutoBinding, type AutoReadJob } from "../src/mailbox/add-auto-binding";
import { MailboxTransport } from "../src/mailbox/transport";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import type { Device } from "../src/mailbox/wire";

beforeEach(() => { vi.spyOn(console, "log").mockImplementation(() => {}); });
afterEach(() => vi.restoreAllMocks());

it("rotates pending full pages across reconstruction without changing admission, response or expiry", () => {
  const store = new MemoryMailboxStorage(), now = vectors.route.issued;
  for (let i = 1; i <= 17; i++) {
    const request = structuredClone(vectors.historical[0]!.request);
    request.body.request_id = i.toString(16).padStart(32, "0");
    store.put("adc7-bind:job:" + request.body.request_id, { endpoint: request.body.device_id,
      request: { ...request, body: { ...request.body, recipient: "predecessor" } }, group: vectors.route.group_id,
      admission: "historical", channel: "status", expires: now + 60000 } satisfies AutoReadJob, now + 60000);
  }
  const original = store.scan("adc7-bind:job:", 64), seen = new Set<string>();
  for (let turn = 0; turn < 3; turn++) {
    const page = new AddAutoBinding(store, () => now).poll("status", 8) as { requests: { request: { body: { request_id: string } } }[] };
    for (const job of page.requests) seen.add(job.request.body.request_id);
  }
  expect(seen.size).toBe(17); expect(store.scan("adc7-bind:job:", 64)).toEqual(original);
  expect(new AddAutoBinding(store, () => now + 60000).poll("status", 8)).toMatchObject({ requests: [] });
});

function noticeFixture() {
  const store = new MemoryMailboxStorage(), device = vectors.route.requester as Device;
  store.put("adc7-bind:group:" + vectors.route.group_id, { route: vectors.route, phase: "registered", connector: core.predecessor.body.connector });
  const frames = Array.from({ length: 10 }, (_, i) => {
    const frame = structuredClone(vectors.frames.find(f => f.value.type === "add_auto_notice")!.value) as any;
    frame.envelope.header.id = (i + 1).toString(16).padStart(32, "0");
    frame.envelope.header.recipients = [{ id: device.id, key_id: device.key_id }];
    store.put(`adc7-bind:notice:${vectors.route.group_id}:${frame.envelope.header.id}`, frame, vectors.route.expires + 600000);
    return frame;
  });
  return { store, device, frames };
}

it("replays only the saved signing identity and exact decrypting key, within original grace and deletion fences", () => {
  const { store, device, frames } = noticeFixture(), now = vectors.route.issued;
  const open = () => new AddAutoBinding(store, () => now);
  expect([...open().notices(device)].map(row => row.frame)).toEqual(frames);
  expect([...open().notices({ ...device, id: "00".repeat(16) })]).toEqual([]);
  expect([...open().notices({ ...device, key_id: "00".repeat(16) })]).toEqual([]);
  expect([...open().notices({ ...device, sign_key: "00".repeat(32) })]).toEqual([]);
  expect([...new AddAutoBinding(store, () => vectors.route.expires + 600000).notices(device)]).toEqual([]);
  store.put("deleted", true);
  expect(() => [...open().notices(device)]).toThrow("unavailable");
});

it("batches reconnect catch-up, retries a failed send, and never sends a duplicate on subsequent fetches", () => {
  const { store, device, frames } = noticeFixture();
  const capture = vi.spyOn(console, "log").mockImplementation(() => {});
  vi.spyOn(Date, "now").mockReturnValue(vectors.route.issued);
  const sent: unknown[] = []; let attachment: any = { role: "mailbox" }, fail = true;
  const socket = {
    deserializeAttachment: () => structuredClone(attachment), serializeAttachment: (value: unknown) => { attachment = structuredClone(value); },
    send: (wire: string) => { if (fail) throw Error("PRIVATE_SEND_SENTINEL"); sent.push(JSON.parse(wire)); },
  };
  const replay = () => (MailboxTransport.prototype as any).replayAutoNotices.call({ store }, socket, device);
  replay(); expect(sent).toHaveLength(0); expect(attachment.autoNoticeDone).toBeUndefined();
  const logs = capture.mock.calls.map(([line]) => String(line));
  expect(logs.some(line => line.includes('"code":"add_auto.notice.degraded"') && line.includes('"errorCode":"delivery_unknown"'))).toBe(true);
  expect(logs.join(" ")).not.toContain("PRIVATE_SEND_SENTINEL");
  fail = false; replay(); expect(sent).toHaveLength(8); expect(attachment.autoNoticeDone).toBeUndefined();
  // A hibernated transport continues from the socket attachment, not memory.
  replay(); expect(sent).toEqual(frames); expect(attachment.autoNoticeDone).toBe(true);
  replay(); expect(sent).toHaveLength(10);
  // A new connection has no consumption ACK: replay exact bytes; receiver
  // verification/deduplication owns the single logical ready installation.
  attachment = { role: "mailbox" }; replay(); expect(sent.slice(10)).toEqual(frames.slice(0, 8));
});
