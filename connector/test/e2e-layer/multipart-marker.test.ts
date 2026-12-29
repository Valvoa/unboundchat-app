// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { eventPageMembers } from "../../src/core/app-transport";
import { offerInOneCommit } from "../../src/core/hermes-actions";
import { splitStockText } from "../../src/core/long-text";
import { MULTIPART_SERIES_LIMIT, type MultipartMember } from "../../src/core/multipart";
import { startServer } from "../../src/core/server";
import type { RunningConnector } from "../../src/core/api";
import { DeliveryStore } from "../../src/core/store";
import { C, hex, publicKey, random } from "../../src/e2e/crypto";
import { encodeMultipartPreview, sealAppPacket } from "../../src/e2e/multipart-preview";
import { createIdentity } from "../../src/e2e/pairing";
import { queuePendingOutbound } from "../../src/e2e/pending-outbound";
import { queueAppSnapshot } from "../../src/e2e/state-snapshot";
import { buildEnvelope, newHeader, openEnvelope, signList, validateHeader, type Envelope } from "../../src/e2e/wire";
import { stableJson } from "../../src/shared/wire";
import { MAX_APP_RESPONSE_BYTES } from "../../../relay/src/limits";
import { Hermes } from "../core/helpers";
import { longAnswer } from "../core/long-text-fixtures";
import { fixture, type Fixture } from "../hardening/fixtures";

const head = (number: number): ReturnType<typeof crypto.randomUUID> => `a0123456-1234-4567-8123-${number.toString(16).padStart(12, "0")}`;
const prefix = "uc-multipart/1\n";
const shortTailAnswer = "x".repeat(9800) + "\n\n" + "y".repeat(500) + "\n\ntail";
const buttons = '```buttons\n[[{"text":"Yes","send":"yes"}]]\n```';
const action = (f: Fixture, content: string, messageId: string = head(1)) =>
  ({ op: "send", chat_id: f.channel, message_id: messageId, content, metadata: {} });
const receive = (f: Fixture, envelope: Envelope) => openEnvelope(envelope, f.phone.device.id, f.phone.encryption, f.store.list(f.binding));
const outbox = (f: Fixture, after = 0) => f.store.outgoing(f.binding, f.self.device.id, after);
const cursor = (f: Fixture) => f.store.through(f.binding, f.store.list(f.binding).body.epoch, f.self.device.id);
const publish = (f: Fixture, deliveries: ReturnType<ReturnType<Fixture["hermes"]>["handle"]>["deliveries"]) =>
  offerInOneCommit(f.core, d => f.transport.publish(d), deliveries);
const page = (f: Fixture, after = 0, limit = 100) => f.send("events", { query: { ...f.queryScope, after, limit } });

/** Independent unpacking both verifies layout and compares page and live claims. */
function unpack(preview: string) {
  expect(preview.startsWith(prefix)).toBe(true);
  const encoded = preview.slice(prefix.length), raw = Buffer.from(encoded, "base64url");
  expect(raw.toString("base64url")).toBe(encoded);
  const [series, members] = raw;
  expect(raw.length).toBe(2 + 17 * series! + 6 * members!);
  const dictionary = Array.from({ length: series! }, (_, k) => {
    const offset = 2 + k * 17, id = raw.subarray(offset, offset + 16).toString("hex");
    return { head: [id.slice(0, 8), id.slice(8, 12), id.slice(12, 16), id.slice(16, 20), id.slice(20)].join("-"), count: raw[offset + 16]! };
  });
  const result = new Map<number, MultipartMember>();
  for (let offset = 2 + 17 * series!; offset < raw.length; offset += 6) {
    const first = raw.readUInt16BE(offset), second = raw.readUInt32BE(offset + 2);
    const index = first >>> 9;
    expect(result.has(index)).toBe(false);
    expect(second & 31).toBe(0);
    result.set(index, { ...dictionary[(first >>> 6) & 7]!, ordinal: (first & 63) + 1,
      opener: second >>> 20, closer: (second >>> 8) & 4095, separator: (second >>> 5) & 7 });
  }
  return result;
}

function recordFixture(name: string, binding: string, connector: string, endpoint: string, packets: readonly unknown[]) {
  if (Bun.env.WRITE_MULTIPART_FIXTURES !== "1") return;
  const directory = join(import.meta.dir, "../fixtures/multipart");
  mkdirSync(directory, { recursive: true });
  writeFileSync(join(directory, name + ".json"), JSON.stringify({ binding, connector, endpoint, packets }) + "\n");
}

test("marked_split_matches_0313_parts_sizes_count_and_near_quota_admission", async () => {
  const f = await fixture();
  try {
    const samples = [longAnswer(), (longAnswer() + "\n\n" + buttons).replaceAll("\n", "\r\n"), longAnswer() + "\n\n" + buttons];
    for (const [k, source] of samples.entries()) {
      const stock = splitStockText(source)!;
      const input = action(f, source, head(10 + k));
      const routed = k === 2 ? { ...input, op: "follow_up", session_key: `agent:main:relay:group:${f.channel}` } : input;
      const deliveries = f.hermes().handle(f.binding, head(100 + k), routed).deliveries;
      expect(deliveries.map(d => d.event.content)).toEqual(stock);
      expect(deliveries.map(d => Buffer.byteLength(d.event.content))).toEqual(stock.map(part => Buffer.byteLength(part)));
      expect(deliveries).toHaveLength(stock.length);
      expect(deliveries.every(d => d.multipart !== undefined)).toBe(true);
      const separators = ["", " ", "\t", "\n", "\r\n", "\n\n", "\r\n\r\n"];
      expect(deliveries.map(({ event, multipart: m }) =>
        separators[m!.separator] + event.content.slice(m!.opener, event.content.length - m!.closer)).join("")).toBe(source);
      if (source.includes("buttons")) expect(stock.at(-1)).toEndWith(buttons.replaceAll("\n", source.includes("\r\n") ? "\r\n" : "\n"));
    }
    const nearQuota = action(f, shortTailAnswer, head(9));
    const stock = splitStockText(nearQuota.content)!;
    const { used_bytes } = f.core.db.query<{ used_bytes: number }, [string]>("SELECT used_bytes FROM counters WHERE binding_id=?").get(f.binding)!;
    f.core.limits.maxBytes = used_bytes + Buffer.byteLength(stableJson(nearQuota)) * 4 + stock.length * 8192 + 1;
    const near = f.hermes().handle(f.binding, head(99), nearQuota);
    expect(near.deliveries.map(d => d.event.content)).toEqual(stock);
    expect(near.deliveries.every(d => d.multipart === undefined)).toBe(true);
    expect(f.core.logs(100).join()).toContain("hermes_multipart_fallback_space");
  } finally { await f.close(); }
}, 30_000);

test("ineligible_answer_is_byte_identical_to_0313", async () => {
  const f = await fixture();
  const now = spyOn(Date, "now").mockReturnValue(Date.now());
  let nextId = 200;
  const ids = spyOn(crypto, "randomUUID").mockImplementation(() => head(nextId++));
  try {
    const unsupported = Array.from({ length: 130 }, () => "A sentence." + " ".repeat(100)).join("") + "end.";
    for (const input of [action(f, unsupported), action(f, longAnswer() + "  "), action(f, longAnswer(), "not-a-uuid")]) {
      const run = (enabled: boolean) => {
        Object.defineProperty(f.transport, "supportsMultipartPreview", { value: enabled });
        nextId = 200;
        const rollback = Error("fixture_rollback");
        let saved: string[] = [], diagnostics: string[] = [];
        expect(() => f.core.transaction(() => {
          f.hermes().handle(f.binding, head(99), input);
          saved = f.core.db.query<{ delivery: string }, []>("SELECT delivery FROM events ORDER BY sequence").all().map(row => row.delivery);
          diagnostics = f.core.logs(100);
          throw rollback;
        })).toThrow(rollback);
        if (enabled) expect(diagnostics.join()).toContain("hermes_multipart_fallback_boundary");
        expect(saved.length).toBeGreaterThan(1);
        return saved;
      };
      expect(run(true)).toEqual(run(false));
    }
  } finally { ids.mockRestore(); now.mockRestore(); await f.close(); }
}, 30_000);

test("same_marker_on_live_page_catchup_startup_and_pairing", async () => {
  const f = await fixture();
  try {
    const deliveries = f.hermes().handle(f.binding, head(99), action(f, longAnswer())).deliveries;
    const before = cursor(f);
    publish(f, deliveries);
    const seals = outbox(f, before);
    const live = seals.map(envelope => receive(f, envelope));
    const claims = live.map(packet => unpack(packet.preview).get(0)!);
    expect(deliveries.map(d => d.multipart)).toEqual(claims);
    const requested = await page(f);
    const tailOnly = await page(f, 1, 1);
    expect(tailOnly.preview).toBe(live[1].preview);
    expect(unpack(requested.preview)).toEqual(new Map(claims.map((claim, i) => [i, claim])));

    // A reconnect reads the actual relay/mailbox envelopes, retaining the seal.
    await f.transport.flushBootstrapSnapshot();
    const phoneMailbox = await f.mailbox.connect(f.binding, f.phone);
    let catchup: unknown[];
    try {
      await phoneMailbox.send({ type: "fetch", epoch: 1, sender: f.self.device.id, after: before, limit: 100 });
      const fetched = await phoneMailbox.receive() as { envelopes: Envelope[] };
      expect(fetched.envelopes.slice(0, seals.length)).toEqual(seals);
      catchup = fetched.envelopes.slice(0, seals.length).map(envelope => receive(f, envelope));
      expect(catchup).toEqual(live);
    } finally { await phoneMailbox.close(); }

    await f.reopen();
    const beforeStartup = cursor(f);
    queuePendingOutbound(f.core, f.binding, f.transport);
    expect(cursor(f)).toBe(beforeStartup);
    expect(outbox(f, before).slice(0, seals.length)).toEqual(seals);
    queueAppSnapshot(f.store, f.binding, f.self, f.transport, f.app);
    const startup = outbox(f, beforeStartup).map(e => receive(f, e)).filter(p => p.operation === "events_result" && p.preview);
    expect(startup.map(packet => packet.preview)).toContain(requested.preview);
    const afterStartup = cursor(f);
    queueAppSnapshot(f.store, f.binding, f.self, f.transport, f.app);
    expect(cursor(f)).toBe(afterStartup);
    expect((await page(f)).preview).toBe(requested.preview);

    // New member activation uses the same production snapshot entrypoint.
    const newPhone = createIdentity(), previous = f.store.list(f.binding);
    const rotateKey = (identity: typeof f.self) => {
      const encryption = random(32);
      return { encryption, device: { ...identity.device, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", encryption)) } };
    };
    const updatedSelf = rotateKey(f.self), updatedPhone = rotateKey(f.phone);
    const next = signList({ ...previous.body, epoch: 2, previous: f.store.fingerprint(previous), connector: updatedSelf.device,
      devices: [updatedPhone.device, newPhone.device].sort((a, b) => a.id.localeCompare(b.id)) }, "owner", f.owner);
    f.store.install(next, next.body.owner_key);
    const registration = await f.mailbox.connect(f.binding, f.self);
    try { await registration.send({ type: "register", list: next }); await registration.receive(); }
    finally { await registration.close(); }
    Object.assign(f.self, updatedSelf);
    Object.assign(f.phone, updatedPhone);
    await f.reopen();
    f.transport.reconcileScopes();
    const beforePairing = cursor(f);
    queueAppSnapshot(f.store, f.binding, f.self, f.transport, f.app);
    const pairing = outbox(f, beforePairing).map(e => openEnvelope(e, newPhone.device.id, newPhone.encryption, next))
      .filter(p => p.operation === "events_result" && p.preview);
    expect(pairing.map(p => p.preview)).toContain(requested.preview);
    for (const [name, endpoint, packets] of [
      ["live", f.phone.device.id, live], ["requested-page", f.phone.device.id, [requested, tailOnly]],
      ["catch-up", f.phone.device.id, catchup!], ["startup", f.phone.device.id, startup],
      ["pairing", newPhone.device.id, pairing],
    ] as const) recordFixture(name, f.binding, f.self.device.id, endpoint, packets);
  } finally { await f.close(); }
}, 30_000);

for (const route of ["startup", "pairing"] as const) {
  for (const [kind, malformedHead] of Object.entries({
    number: 123,
    non_uuid: "not-a-uuid",
    uppercase: head(1).toUpperCase(),
    object: { "bad-key": 1 },
    array: [{ "bad-key": 1 }],
    oversized: "x".repeat(2 ** 21),
  })) {
    test(`${route}_snapshot_stages_${kind}_retained_head_as_unmarked`, async () => {
      const f = await fixture();
      try {
        const deliveries = f.hermes().handle(f.binding, head(99), action(f, "x".repeat(9800) + "\n\n" + "y".repeat(9800) + "\n\ntail")).deliveries;
        expect(deliveries).toHaveLength(3);
        expect(deliveries.every(d => d.multipart !== undefined)).toBe(true);
        const originalPage = f.app.events(f.binding, f.queryScope, 0, deliveries.length);
        const expectedPage = f.transport.projectPage(originalPage);
        const expectedClaims = new Map([[0, deliveries[0]!.multipart!], [2, deliveries[2]!.multipart!]]);
        f.core.db.query("UPDATE events SET delivery=json_set(delivery,'$.multipart.head',json(?)) WHERE binding_id=? AND sequence=?")
          .run(JSON.stringify(malformedHead), f.binding, deliveries[1]!.event.sequence);

        let recipient = f.phone;
        if (route === "pairing") {
          recipient = createIdentity();
          const previous = f.store.list(f.binding);
          const rotateKey = (identity: typeof f.self) => {
            const encryption = random(32);
            return { encryption, device: { ...identity.device, key_id: hex(random(16)), enc_key: hex(publicKey("X25519", encryption)) } };
          };
          const updatedSelf = rotateKey(f.self), updatedPhone = rotateKey(f.phone);
          const next = signList({ ...previous.body, epoch: 2, previous: f.store.fingerprint(previous), connector: updatedSelf.device,
            devices: [updatedPhone.device, recipient.device].sort((a, b) => a.id.localeCompare(b.id)) }, "owner", f.owner);
          f.store.install(next, next.body.owner_key);
          const registration = await f.mailbox.connect(f.binding, f.self);
          try { await registration.send({ type: "register", list: next }); await registration.receive(); }
          finally { await registration.close(); }
          Object.assign(f.self, updatedSelf);
          Object.assign(f.phone, updatedPhone);
        }
        await f.reopen();
        f.transport.reconcileScopes();
        const before = cursor(f);
        f.store.transaction(() => queueAppSnapshot(f.store, f.binding, f.self, f.transport, f.app));
        const list = f.store.list(f.binding);
        const results = outbox(f, before).map(e => openEnvelope(e, recipient.device.id, recipient.encryption, list))
          .filter(packet => packet.operation === "events_result" && packet.body.kind === "events");
        expect(results).toHaveLength(route === "pairing" ? 2 : 1);
        for (const result of results) {
          expect(result.body).toEqual({ ...(expectedPage as object), deviceGeneration: result.body.deviceGeneration });
          expect(result.body.nextCursor).toBe(deliveries.at(-1)!.event.sequence);
          expect(result.preview).toBeString();
          expect(unpack(result.preview)).toEqual(expectedClaims);
        }
        expect(f.codes).toContain("hermes_multipart_invalid_descriptor");
        expect(f.codes).toContain("app_snapshot_queued");
      } finally { await f.close(); }
    }, 30_000);
  }
}

test("pending_stock_delivery_seals_the_saved_marker_after_restart", async () => {
  const f = await fixture();
  try {
    const ordinary = f.hermes().handle(f.binding, head(98), action(f, "ordinary", head(2))).deliveries;
    const marked = f.hermes().handle(f.binding, head(99), action(f, shortTailAnswer)).deliveries;
    const before = cursor(f);
    expect(outbox(f, before)).toHaveLength(0);
    await f.reopen();
    queuePendingOutbound(f.core, f.binding, f.transport);
    const seals = outbox(f, before);
    expect(seals).toHaveLength(ordinary.length + marked.length);
    expect(receive(f, seals[0]!).preview).toBe(ordinary[0]!.preview);
    for (const [k, delivery] of marked.entries()) {
      expect(receive(f, seals[k + 1]!).preview).toBe(encodeMultipartPreview([delivery.multipart!])!.preview);
    }
    const requested = await page(f);
    expect(unpack(requested.preview)).toEqual(new Map(marked.map((d, k) => [k + 1, d.multipart!])));
    await f.reopen();
    queuePendingOutbound(f.core, f.binding, f.transport);
    expect(outbox(f, before).slice(0, seals.length)).toEqual(seals);
  } finally { await f.close(); }
}, 30_000);

test("marker_never_exceeds_999_bytes", async () => {
  const f = await fixture();
  try {
    const template = f.hermes().handle(f.binding, head(99), action(f, "fixture")).deliveries[0]!.event;
    // A page of short reaction revisions can fill all 100 original indices.
    const members = Array.from({ length: 100 }, (_, i): MultipartMember =>
      ({ head: head(8 - i % 8), count: 64, ordinal: 64, opener: 0, closer: 0, separator: 6 }));
    const { preview, heads } = encodeMultipartPreview(members)!;
    expect(Buffer.byteLength(preview)).toBe(999);
    expect(heads).toEqual(Array.from({ length: 8 }, (_, k) => head(k + 1)));
    expect(unpack(preview)).toEqual(new Map(members.entries()));
    const body = {
      protocolVersion: 3, deviceGeneration: f.scope.deviceGeneration, kind: "events", nextCursor: 100,
      events: members.map((m, i) => ({ ...template, type: "message_edited", eventId: head(100 + i), sequence: i + 1, messageId: m.head + ":64" })),
    };
    const envelope = sealAppPacket(f.store, f.binding, f.self, { operation: "events_result", request_id: "01".repeat(16), body, preview: null },
      "silent", members, code => f.codes.push(code));
    const packet = receive(f, envelope);
    expect(packet.preview).toBe(preview);
    expect(C(packet).length - C({ ...packet, preview: null }).length).toBe(998);
    recordFixture("maximum-page", f.binding, f.self.device.id, f.phone.device.id, [packet]);
  } finally { await f.close(); }
}, 30_000);

test("reaction_revisions_copy_only_the_immediately_preceding_marked_source_and_tail_edits_invalidate", async () => {
  const f = await fixture();
  try {
    const first = f.hermes().handle(f.binding, head(99), action(f, longAnswer())).deliveries;
    const revise = (k: number, op: string, target: string) => f.hermes().handle(f.binding, head(k), {
      op, message_id: target, chat_id: f.channel, ...(op === "react" ? { emoji: "👍" } : { content: "edited tail" }),
    }).deliveries[0]!;
    const tail = first.at(-1)!;
    const headReact = revise(100, "react", first[0]!.event.messageId);
    const tailReact = revise(101, "react", tail.event.messageId);
    for (const [original, revised] of [[first[0]!, headReact], [tail, tailReact]]) {
      expect(revised!.event.content).toBe(original!.event.content);
      expect(revised!.multipart).toEqual(original!.multipart);
      expect(revised!.multipart).toBeDefined();
    }
    expect(revise(102, "edit", tail.event.messageId).multipart).toBeUndefined();
    expect(revise(103, "react", tail.event.messageId).multipart).toBeUndefined();
    publish(f, [headReact, tailReact]);
    expect(unpack((await page(f, first.length, 2)).preview)).toEqual(new Map([[0, headReact.multipart!], [1, tailReact.multipart!]]));
    expect((await page(f, first.length + 2)).preview).toBeNull();
    expect(unpack((await page(f, first.length - 1, 1)).preview).get(0)).toEqual(tail.multipart);
  } finally { await f.close(); }
}, 30_000);

test("series_slots_wait_for_retained_revisions_and_pending_seals", async () => {
  const f = await fixture();
  try {
    const first = [];
    for (let k = 1; k <= 8; k++) {
      const deliveries = f.hermes().handle(f.binding, head(100 + k), action(f, shortTailAnswer, head(k))).deliveries;
      expect(deliveries.every(d => d.multipart !== undefined)).toBe(true);
      first.push(...deliveries);
    }
    const tryNew = (k: number) => f.hermes().handle(f.binding, head(100 + k), action(f, shortTailAnswer, head(k))).deliveries;
    expect(tryNew(9).every(d => d.multipart === undefined)).toBe(true);
    const before = cursor(f);
    publish(f, first.filter(d => d.multipart?.head === head(1)));
    const last = outbox(f, before).at(-1)!;
    f.core.db.query("DELETE FROM events WHERE binding_id=? AND json_extract(delivery,'$.multipart.head')=?").run(f.binding, head(1));
    await f.reopen();
    expect(tryNew(10).every(d => d.multipart === undefined)).toBe(true);
    const payload = { kind: "delivery_ack", epoch: 1, sender: f.self.device.id, through: last.header.seq,
      envelope_id: last.header.id, envelope_hash: f.store.fingerprint(last) };
    await f.transport.receive(buildEnvelope(newHeader(f.list, f.phone.device.id, 1, payload), payload, f.list, f.phone.signing));
    expect(tryNew(11).every(d => d.multipart !== undefined)).toBe(true);
    expect(f.core.logs(100).join()).toContain("hermes_multipart_fallback_series_limit");
  } finally { await f.close(); }
}, 30_000);

test("numeric_retained_multipart_head_does_not_reject_the_next_stock_answer", async () => {
  const f = await fixture();
  try {
    const retainedParts = f.hermes().handle(f.binding, head(98), action(f, shortTailAnswer)).deliveries;
    const [retained] = retainedParts;
    expect(retained!.multipart).toBeDefined();
    f.core.db.query("UPDATE events SET delivery=json_set(delivery,'$.multipart.head',?) WHERE binding_id=? AND sequence=?")
      .run(123, f.binding, retained!.event.sequence);
    await f.closeEndpoint();

    const reopened = new DeliveryStore(f.dir);
    let server: RunningConnector | undefined;
    let stock: Hermes | undefined;
    try {
      // Surface a hash type error directly before the socket can mask it.
      expect(reopened.hasMultipartSlot(f.binding)).toBe(true);
      server = await startServer({ dataDir: f.dir, listen: { host: "127.0.0.1", port: 0 }, devPlaintext: true },
        reopened, { transport: () => ({
          supportsMultipartPreview: true, attach() {}, publish() {}, transient() {}, async close() {},
        }) });
      const client = stock = new Hermes(server.listenUrl, f.binding, f.credentials.secret);
      const closed = new Promise<string>(resolve => {
        client.ws.addEventListener("close", event => resolve(event.reason), { once: true });
      });
      expect((await client.next()).type).toBe("descriptor");
      const messageId = head(2);
      const outcome = await Promise.race([
        client.action(action(f, shortTailAnswer, messageId), head(99)),
        closed.then(reason => ({ reason })),
      ]);
      expect(outcome).toMatchObject({ success: true });
      const rows = reopened.db.query<{ sequence: number }, [string, number]>(
        "SELECT sequence FROM events WHERE binding_id=? AND sequence>? ORDER BY sequence"
      ).all(f.binding, retainedParts.length);
      expect(rows).toHaveLength(retainedParts.length);
      expect(rows.map(({ sequence }) => reopened.multipartMember(f.binding, sequence)?.head))
        .toEqual(rows.map(() => messageId));
      expect(reopened.logs(100).join()).not.toContain("hermes_frame_rejected");
    } finally {
      stock?.ws.close();
      if (server) await server.stop();
      else reopened.close();
    }
  } finally { await f.close(); }
}, 30_000);

test("no_added_send_read_or_receipt", async () => {
  async function run(enabled: boolean) {
    const f = await fixture();
    Object.defineProperty(f.transport, "supportsMultipartPreview", { value: enabled });
    try {
      const delivered = f.hermes().handle(f.binding, head(99), action(f, longAnswer())).deliveries;
      const begin = cursor(f);
      publish(f, delivered);
      const requested = await page(f);
      expect(Boolean(requested.preview)).toBe(enabled);
      expect((await f.send("app_ack", { throughCursor: requested.body.nextCursor })).operation).toBe("app_ack_result");
      // Force the existing delivery ACK timer past its deadline, then flush once.
      for (const row of f.store.entries<any>(f.binding, "ack_pending")) {
        f.store.put(f.binding, "ack_pending", row.id, { ...row.value, wait: { ...row.value.wait, remaining: 0 } });
      }
      await f.transport.flushForeground();
      const operationCounts = outbox(f, begin).map(e => {
        const packet = receive(f, e);
        return packet.operation ?? packet.kind;
      });
      expect(operationCounts).toContain("delivery_ack");
      return { operationCounts, frames: f.frames.map(frame => frame.type), cursorEvidence: f.core.db.query("SELECT start,finish,kind FROM pages WHERE binding_id=? ORDER BY start,finish").all(f.binding),
        stockReceipts: f.core.count("receipts", f.binding) };
    } finally { await f.close(); }
  }
  expect(await run(true)).toEqual(await run(false));
}, 30_000);

test("multipart_logs_are_content_free", async () => {
  const f = await fixture();
  try {
    const bodySentinel = "private-multipart-body-canary", idSentinel = head(0xbeef);
    const deliveries = f.hermes().handle(f.binding, head(99), action(f, bodySentinel + " " + longAnswer(), idSentinel)).deliveries;
    publish(f, deliveries);
    const markerSentinel = encodeMultipartPreview([deliveries[0]!.multipart!])!.preview;
    const malformed = { ...deliveries[0]!.multipart!, head: markerSentinel };
    const packet = sealAppPacket(f.store, f.binding, f.self, { operation: "event", request_id: hex(random(16)), body: deliveries[0]!.event, preview: null },
      "silent", [malformed], code => f.codes.push(code));
    expect(receive(f, packet).preview).toBeNull();
    const logs = [...f.core.logs(1000), ...f.codes].join("\n");
    expect(logs).toContain("hermes_multipart_marked");
    expect(logs).toContain("hermes_multipart_invalid_descriptor");
    for (const sentinel of [bodySentinel, idSentinel, markerSentinel.slice(prefix.length)]) expect(logs).not.toContain(sentinel);
  } finally { await f.close(); }
}, 30_000);

test("marker_bucket_promotion_can_add_one_ordinary_fetch", async () => {
  async function readPages(marked: boolean) {
    const f = await fixture();
    try {
      const base = f.hermes().handle(f.binding, head(99), action(f, "fixture")).deliveries[0]!.event;
      const events = Array.from({ length: 8 }, (_, index) => ({
        ...base, eventId: head(100 + index), messageId: index === 0 ? head(1) : head(100 + index),
        sequence: index + 1, content: "x".repeat(6900),
      }));
      const body = { protocolVersion: 3, deviceGeneration: f.scope.deviceGeneration, kind: "events", nextCursor: events.length, events };
      const packet = { kind: "app_v3", operation: "events_result", scope: null, request_id: "12".repeat(16), body, preview: null };
      // Leave two bytes free in the unmarked 64 KiB padded plaintext.
      const last = events.at(-1)!;
      last.content += "x".repeat(65530 - C(packet).length);
      expect(C(packet)).toHaveLength(65530);
      const member: MultipartMember = { head: head(1), count: 2, ordinal: 1, opener: 0, closer: 0, separator: 0 };
      const before = cursor(f);
      for (let i = 0; i < 3; i++) {
        const bigger = structuredClone(packet);
        bigger.body.events.at(-1)!.content += "x".repeat(512);
        f.store.enqueue(f.binding, f.self, bigger);
      }
      sealAppPacket(f.store, f.binding, f.self, packet, "silent", marked ? [member, ...Array<null>(7).fill(null)] : undefined,
        code => f.codes.push(code));
      const seals = outbox(f, before);
      expect(seals.map(seal => seal.header.bucket)).toEqual([131072, 131072, 131072, marked ? 131072 : 65536]);
      await f.transport.flushBootstrapSnapshot();

      const mailbox = await f.mailbox.connect(f.binding, f.phone);
      try {
        let after = before, fetches = 0, more: boolean;
        const received: string[] = [];
        do {
          await mailbox.send({ type: "fetch", epoch: 1, sender: f.self.device.id, after, limit: 100 });
          const batch = await mailbox.receive() as { envelopes: Envelope[]; more: boolean };
          expect(batch.envelopes.length).toBeGreaterThan(0);
          fetches++;
          received.push(...batch.envelopes.map(seal => seal.header.id));
          after = batch.envelopes.at(-1)!.header.seq;
          more = batch.more;
        } while (more);
        expect(received).toEqual(seals.map(seal => seal.header.id));
        return fetches;
      } finally { await mailbox.close(); }
    } finally { await f.close(); }
  }
  expect(await readPages(false)).toBe(1);
  expect(await readPages(true)).toBe(2);
}, 60_000);

test("three_promoted_reaction_pages_take_three_connector_mailbox_batch_fetches", async () => {
  const f = await fixture();
  try {
    const pageLength = 100, pageCount = 3;
    const handler = f.hermes();
    const split = handler.handle(f.binding, head(99), action(f, "x".repeat(9800) + "\n\n" + "x".repeat(407))).deliveries;
    const tail = split.at(-1)!;
    expect(tail.multipart).toBeDefined();
    expect(tail.event.content).toBe("x".repeat(407));
    for (let i = 0; i < pageCount * pageLength; i++) {
      handler.handle(f.binding, head(100 + i), {
        op: "react", message_id: tail.event.messageId, chat_id: f.channel, emoji: "👍",
      });
    }

    async function readPages(marked: boolean) {
      const before = cursor(f);
      let next = tail.event.sequence;
      const pages = [];
      for (let i = 0; i < pageCount; i++) {
        const body = f.app.events(f.binding, f.queryScope, next, pageLength);
        const seal = sealAppPacket(f.store, f.binding, f.self,
          { operation: "events_result", request_id: hex(random(16)), body, preview: null },
          "silent", body[eventPageMembers], code => f.codes.push(code));
        const result = receive(f, seal);
        expect(result.body.events).toHaveLength(pageLength);
        expect(result.body.nextCursor).toBe(next + pageLength);
        expect(Boolean(result.preview)).toBe(marked);
        if (marked) expect(unpack(result.preview)).toEqual(new Map(
          Array.from({ length: pageLength }, (_, index) => [index, tail.multipart!])
        ));
        pages.push(result);
        next = result.body.nextCursor;
      }
      const seals = outbox(f, before);
      expect(seals.map(seal => seal.header.bucket))
        .toEqual(pages.map(() => MAX_APP_RESPONSE_BYTES * (marked ? 2 : 1)));
      await f.transport.flushBootstrapSnapshot();

      const mailbox = await f.mailbox.connect(f.binding, f.phone);
      try {
        let after = before, fetches = 0, more: boolean;
        const received: string[] = [];
        do {
          await mailbox.send({ type: "fetch", epoch: 1, sender: f.self.device.id, after, limit: pageLength });
          const batch = await mailbox.receive() as { envelopes: Envelope[]; more: boolean };
          expect(batch.envelopes.length).toBeGreaterThan(0);
          fetches++;
          received.push(...batch.envelopes.map(seal => seal.header.id));
          after = batch.envelopes.at(-1)!.header.seq;
          await mailbox.send({ type: "erase", epoch: 1, sender: f.self.device.id, through: after });
          expect(await mailbox.receive()).toEqual({ type: "erased" });
          more = batch.more;
        } while (more);
        expect(received).toEqual(seals.map(seal => seal.header.id));
        return { fetches, pages };
      } finally { await mailbox.close(); }
    }
    const marked = await readPages(true);
    // Replay the same event rows through the packer without membership.
    f.core.db.query("UPDATE events SET delivery=json_remove(delivery,'$.multipart') WHERE binding_id=? AND sequence>?")
      .run(f.binding, tail.event.sequence);
    const unmarked = await readPages(false);
    expect(unmarked.fetches).toBe(1);
    expect(marked.fetches).toBe(3);
    expect(marked.pages.map(page => page.body)).toEqual(unmarked.pages.map(page => page.body));

    // With room for another row in the request, exceed the byte budget
    // using the packer's actual stored event JSON.
    const rows = f.core.db.query<{ sequence: number; json: string }, [string, number, number]>(
      "SELECT sequence,json FROM events WHERE binding_id=? AND sequence>? ORDER BY sequence LIMIT ?",
    ).all(f.binding, tail.event.sequence, pageLength);
    const inputBytes = rows.reduce((total, row) => total + Buffer.byteLength(row.json) + 1, 0);
    const boundary = rows.at(-1)!;
    const overflow = "x".repeat(MAX_APP_RESPONSE_BYTES - inputBytes + 1);
    f.core.db.query("UPDATE events SET json=json_set(json,'$.content',json_extract(json,'$.content') || ?) WHERE binding_id=? AND sequence=?")
      .run(overflow, f.binding, boundary.sequence);
    expect(inputBytes + Buffer.byteLength(overflow)).toBeGreaterThan(MAX_APP_RESPONSE_BYTES);

    const packed = f.app.events(f.binding, f.queryScope, tail.event.sequence, pageLength);
    expect(packed.events).toHaveLength(pageLength - 1);
    expect(packed.nextCursor).toBe(boundary.sequence - 1);
    const following = f.app.events(f.binding, f.queryScope, packed.nextCursor, pageLength);
    expect(following.events[0]?.sequence).toBe(boundary.sequence);
    const pages = [{ after: tail.event.sequence, page: packed }, { after: packed.nextCursor, page: following }];
    for (let after = following.nextCursor; ; ) {
      const page = f.app.events(f.binding, f.queryScope, after, pageLength);
      if (page.nextCursor === after) break;
      pages.push({ after, page });
      after = page.nextCursor;
    }
    const largest = pages.reduce((largest, candidate) =>
      C(f.transport.projectPage(candidate.page)).length > C(f.transport.projectPage(largest.page)).length ? candidate : largest);

    // Keep the packed byte count fixed while exercising projection of a legacy
    // prompt, which adds its version after the packer has counted the row.
    const event = largest.page.events[0]!;
    const prompt = { promptId: "ceiling.prompt", options: [{ id: "yes", label: "Yes" }] };
    const promptEvent = { ...event, metadata: { version: 2, contentKind: "prompt", textFormat: "plain", prompt } };
    const metadataGrowth = C(promptEvent).length - C(event).length;
    promptEvent.content = event.content.slice(0, event.content.length - metadataGrowth);
    const storedJSON = stableJson(promptEvent);
    expect(Buffer.byteLength(storedJSON)).toBe(Buffer.byteLength(stableJson(event)));
    const version = f.transport.reviewPrompt({ ...prompt, binding: f.binding, channelId: event.channelId,
      conversationId: event.conversationId, promptMessageId: event.messageId, action: { op: "prompt" },
      owner: f.scope.deviceId, body: promptEvent.content });
    f.core.db.query("UPDATE events SET json=? WHERE binding_id=? AND sequence=?")
      .run(storedJSON, f.binding, event.sequence);
    const mixed = f.app.events(f.binding, f.queryScope, largest.after, pageLength);
    expect(mixed.nextCursor).toBe(largest.page.nextCursor);
    const body = f.transport.projectPage(mixed);
    expect(body).toMatchObject({ events: [{ metadata: { prompt: { promptVersion: version } } }, ...mixed.events.slice(1)] });

    // Apply the protocol's largest marker to this packet as an upper bound.
    const maxMembers = mixed.events.map((_, i): MultipartMember => ({
      head: head(1 + i % MULTIPART_SERIES_LIMIT), count: 64, ordinal: 64, opener: 0, closer: 0, separator: 0,
    }));
    const ceilingSeal = sealAppPacket(f.store, f.binding, f.self,
      { operation: "events_result", request_id: hex(random(16)), body, preview: null },
      "silent", maxMembers, code => f.codes.push(code));
    // The production wire validator enforces the fixed 256 KiB ceiling.
    expect(() => validateHeader(ceilingSeal.header)).not.toThrow();
    const ceilingPacket = receive(f, ceilingSeal);
    expect(C(ceilingPacket).length - C({ ...ceilingPacket, preview: null }).length).toBe(998);
  } finally { await f.close(); }
}, 60_000);
