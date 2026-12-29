// SPDX-License-Identifier: MIT
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import vectors from "../../protocol/vectors/trusted-add-code-v1.json";
import { AddCodeRendezvous, checkRendezvousRecord, checkTicketPacket, type AddCodePrincipal, type RecordHeader, type TicketPacket } from "../src/mailbox/add-code";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { C, digest, randomHex } from "../src/mailbox/wire";

const origin = "https://mailbox.example";
function setup() {
  let now = vectors.now;
  const store = new MemoryMailboxStorage(), box = new AddCodeRendezvous(store, () => now);
  const principal = (id = randomHex(8), account?: string): AddCodePrincipal => ({ binding: `gw-${id}`, endpoint: id, connector: true, admin: true, ip: id, account });
  function record(locator = "H4", skew = 0) {
    return { header: { ...vectors.record.header, locator, record_id: randomHex(16), record_salt: randomHex(16), issued: now + skew, expires: now + skew + 600_000 } as RecordHeader, nonce: randomHex(12), ciphertext: "ac".repeat(16400) };
  }
  async function register(r = record(), p = principal(), ticket = randomHex(16)) {
    await box.member({ type: "add_code_ticket_register", ticket_id: ticket, header: r.header }, p, origin);
    return { r, p, ticket };
  }
  const put = (r: ReturnType<typeof record>, p: AddCodePrincipal) => box.member({ type: "add_code_put", record: r }, p, origin);
  async function publish(r = record(), p = principal()) { const f = await register(r, p); await put(r, p); return f; }
  function packet(ticket: string, response = false, request = randomHex(16)): TicketPacket {
    return { header: { extension: "trusted_add_code_v1", revision: 6, origin, ticket_id: ticket, request_id: request }, enc: randomHex(32), ciphertext: "bd".repeat((response ? 32768 : 4096) + 16) };
  }
  const remove = (f: Awaited<ReturnType<typeof register>>) => box.member({ type: "add_code_ticket_close", ticket_id: f.ticket }, f.p, origin);
  return { box, store, record, register, publish, put, remove, principal, packet, now: () => now, advance(ms: number) { now += ms; } };
}
let logs: { mock: { calls: unknown[][] } };
beforeEach(() => { logs = vi.spyOn(console, "log").mockImplementation(() => {}); });
afterEach(() => vi.restoreAllMocks());
async function refused(work: Promise<unknown>, code: string) {
  await expect(work).rejects.toThrow(code);
  expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === code)).toBe(true);
}

describe("revision-6 sealed rendezvous", () => {
  it.each(["cancel", "expiry"])("%s releases live admission without reviving the old record or ticket", async terminal => {
    const f = setup(), a = await f.publish();
    if (terminal === "cancel") await f.remove(a);
    else f.advance(600_000);
    for (let i = 0; i < 3; i++) {
      const next = await f.publish(f.record(a.r.header.locator), a.p);
      expect(await f.box.fetch({ locator: a.r.header.locator }, "reader")).toEqual({ records: [next.r] });
      await refused(f.box.ticket(f.packet(a.ticket), origin, "reader"), "unavailable");
      await f.remove(next);
    }
    await refused(f.box.fetch({ locator: a.r.header.locator }, "reader"), "unavailable");
    await refused(f.put(a.r, a.p), terminal === "cancel" ? "unavailable" : "pair_expired");
  });
  it("consumes every sealed-record vector and rejects changed shapes before storage", async () => {
    const f = setup();
    for (const item of vectors.records) {
      checkRendezvousRecord(item.record, origin);
      const { r, p } = await f.register(item.record);
      expect(await f.put(r, p)).toEqual({ type: "add_code_stored", locator: r.header.locator, record_hash: await digest(C(item.record)) });
      expect(Object.keys(item.record.header).sort()).toEqual(["extension", "revision", "origin", "locator", "record_id", "record_salt", "issued", "expires"].sort());
    }
    const r = structuredClone(vectors.record);
    for (const malformed of [{ ...r, extra: true }, { ...r, nonce: "AB".repeat(12) }, { ...r, ciphertext: r.ciphertext.slice(2) }, { ...r, header: { ...r.header, revision: 5 } }, { ...r, header: { ...r.header, locator: "IO" } }, { ...r, header: { ...r.header, origin: `${origin}/` } }, { ...r, header: { ...r.header, record_salt: "00" } }, { ...r, header: { ...r.header, code: "CODE_CANARY" } }]) {
      await expect(f.box.member({ type: "add_code_put", record: malformed }, f.principal(), origin)).rejects.toThrow();
      expect(JSON.parse(String(logs.mock.calls.at(-1)![0]))).toMatchObject({ code: "add_code.failed" });
    }
    expect(f.store.scan("adc:record:", 10)).toHaveLength(vectors.records.length);
  });
  it("publishes, refetches after a lost response, and hides routing associations", async () => {
    const f = setup(), a = await f.publish();
    const first = await f.box.fetch({ locator: "H4" }, "reader");
    const reopened = new AddCodeRendezvous(f.store, f.now);
    expect(await reopened.fetch({ locator: "H4" }, "reader")).toEqual(first);
    expect(first).toEqual({ records: [a.r] });
    expect(JSON.stringify(first)).not.toContain(a.p.binding);
    expect(f.store.scan("pair:", 20)).toEqual([]);
    await f.remove(a);
    await refused(f.box.fetch({ locator: "H4" }, "reader"), "unavailable");
    await refused(f.put(a.r, a.p), "unavailable");
    expect(f.store.scan("adc:record:", 10)).toEqual([]);
  });
  it("deletes only the exact published hash, repeats safely and leaves the ticket and neighbors live", async () => {
    const f = setup(), a = await f.publish(), neighbor = await f.publish();
    const frame = { type: "add_code_delete", locator: a.r.header.locator, record_hash: await digest(C(a.r)) };
    await refused(f.box.member(frame, { ...a.p, connector: false, endpoint: "other-admin" }, origin), "forbidden");
    // Publication required admin; later cleanup remains scoped to its saved publisher.
    await f.box.member(frame, { ...a.p, connector: false, admin: false }, origin); await f.box.member(frame, a.p, origin);
    expect(await f.box.fetch({ locator: "H4" }, "B")).toEqual({ records: [neighbor.r] });
    await refused(f.put(a.r, a.p), "unavailable");
    expect(await f.box.ticket(f.packet(a.ticket), origin, "B")).toEqual({ pending: true });
  });
  it("does not let an administrator close ticket state and reserves cleanup capacity", async () => {
    const f = setup(), a = await f.publish();
    await refused(f.box.member({ type: "add_code_ticket_close", ticket_id: a.ticket }, { ...a.p, connector: false }, origin), "forbidden");
    for (let i = 0; i < 8192; i++) f.store.put(`adc:quota:seed-${i}`, [f.now()], f.now() + 60_000);
    await f.remove(a); await f.remove(a);
    expect(f.store.scan("adc:record:", 10)).toEqual([]);
  });
  it("returns the identical acknowledgment on exact retry and conflicts on all changed bytes", async () => {
    const f = setup(), a = await f.publish(), ack = await f.put(a.r, a.p);
    f.advance(120_000);
    expect(await f.put(a.r, a.p)).toEqual(ack);
    for (const changed of [{ ...a.r, nonce: randomHex(12) }, { ...a.r, ciphertext: "dc".repeat(16400) }, { ...a.r, header: { ...a.r.header, record_salt: randomHex(16) } }, { ...a.r, header: { ...a.r.header, locator: "AA" } }, { ...a.r, header: { ...a.r.header, expires: a.r.header.expires - 1 } }]) await refused(f.put(changed, a.p), "idempotency_conflict");
    await refused(f.put(a.r, { ...a.p, endpoint: "other-publisher" }), "idempotency_conflict");
    expect(f.store.get<{ expires: number }>(`adc:route:${a.ticket}`)).toMatchObject({ header: a.r.header });
  });
  it("atomically caps a locator at four distinct IDs and returns explicit overflow", async () => {
    const f = setup();
    for (let i = 0; i < 4; i++) await f.publish();
    const overflow = await f.register();
    await refused(f.put(overflow.r, overflow.p), "locator_capacity");
    await f.remove(overflow);
    expect(await f.box.fetch({ locator: "H4" }, "reader")).toMatchObject({ records: Array(4).fill({ header: { locator: "H4" } }) });
    expect(f.store.scan("adc:record:", 10)).toHaveLength(4);
    await f.publish(f.record("AA"));
  });
  it("serializes simultaneous publications into four live bucket slots", async () => {
    const f = setup(), drafts = await Promise.all(Array.from({ length: 5 }, () => f.register()));
    const outcomes = await Promise.allSettled(drafts.map(a => f.put(a.r, a.p)));
    expect(outcomes.filter(result => result.status === "fulfilled")).toHaveLength(4);
    expect(outcomes.filter(result => result.status === "rejected")).toHaveLength(1);
    expect(f.store.scan("adc:record:", 10)).toHaveLength(4);
    expect(logs.mock.calls.some(([line]) => JSON.parse(String(line)).errorCode === "locator_capacity")).toBe(true);
  });
  it.each([60_000, 60_001])("checks the exact peer-skew boundary at %i ms", async skew => {
    const f = setup(), r = f.record("H4", skew);
    if (skew === 60_000) await f.publish(r);
    else { await refused(f.register(r), "clock_skew"); expect(f.store.scan("adc:route:", 1)).toEqual([]); }
  });
  it("uses the connector deadline, without upload/fetch/retry lifetime renewal", async () => {
    const f = setup(), a = await f.register();
    f.advance(300_000); await f.put(a.r, a.p);
    const deadline = a.r.header.expires;
    f.advance(299_999); await f.box.fetch({ locator: "H4" }, "reader"); await f.put(a.r, a.p);
    expect(f.box.nextAlarm()).toBe(deadline);
    f.advance(1);
    await refused(f.box.fetch({ locator: "H4" }, "reader"), "unavailable");
    await refused(f.put(a.r, a.p), "pair_expired");
    await refused(f.register(a.r, a.p, a.ticket), "pair_expired");
    expect(f.store.scan("adc:record:", 10)).toEqual([]);
  });
  it.each([0, -1, 600_001])("rejects a signed lifetime of %i ms without allocating", async lifetime => {
    const f = setup(), r = f.record(); r.header.expires = r.header.issued + lifetime;
    await refused(f.register(r), "pair_expired");
    expect(f.store.scan("adc:route:", 1)).toEqual([]);
  });
  it("keeps the exact accepted future-issued deadline through repeat publication", async () => {
    const f = setup(), a = await f.register(f.record("H4", 60_000));
    f.advance(200_000); await f.put(a.r, a.p); f.advance(459_999); await f.put(a.r, a.p);
    f.advance(1); await refused(f.put(a.r, a.p), "pair_expired");
    expect(f.store.scan("adc:record:", 2)).toEqual([]);
  });
  it("requires current admin publication and an authenticated connector-fixed header", async () => {
    const f = setup(), a = await f.register();
    await refused(f.put(a.r, { ...a.p, admin: false }), "forbidden");
    await refused(f.put(a.r, f.principal()), "unavailable");
    await refused(f.box.member({ type: "add_code_ticket_register", ticket_id: randomHex(16), header: f.record().header }, { ...a.p, connector: false }, origin), "forbidden");
    await refused(f.put({ ...a.r, header: { ...a.r.header, issued: a.r.header.issued + 1 } }, a.p), "idempotency_conflict");
  });
  it("reserves at most two live slots per binding and eight per account", async () => {
    const f = setup(), p = f.principal(); await f.register(f.record(), p); await f.register(f.record(), p);
    await refused(f.register(f.record(), p), "quota_exceeded");
    for (let i = 0; i < 8; i++) await f.register(f.record(i < 4 ? "AA" : "AB"), f.principal(undefined, "shared-account"));
    await refused(f.register(f.record("AC"), f.principal(undefined, "shared-account")), "quota_exceeded");
  });
  it.each([false, true])("persists the twenty/day creation budget across cancellation and restart (account=%s)", async account => {
    const f = setup(), p = f.principal("creator", account ? "account" : undefined);
    for (let i = 0; i < 20; i++) await f.remove(await f.register(f.record(), p));
    const restarted = new AddCodeRendezvous(f.store, f.now);
    await refused(restarted.member({ type: "add_code_ticket_register", ticket_id: randomHex(16), header: f.record().header }, p, origin), "quota_exceeded");
    f.advance(86_400_000); await f.register(f.record(), p);
  });
  it("shares the no-account principal creation budget across bindings", async () => {
    const f = setup();
    for (let i = 0; i < 20; i++) {
      const p = { ...f.principal(), principal: "stable-endpoint-signing-key" };
      await f.remove(await f.register(f.record(), p));
    }
    await refused(f.register(f.record(), { ...f.principal(), principal: "stable-endpoint-signing-key" }), "quota_exceeded");
  });
  it("enforces sixty creations/hour per publication IP across principals", async () => {
    const f = setup();
    for (let i = 0; i < 60; i++) { const a = await f.publish(f.record(), { ...f.principal(), ip: "shared-ip" }); await f.remove(a); }
    await refused(f.register(f.record(), { ...f.principal(), ip: "shared-ip" }), "quota_exceeded");
    f.advance(3_600_000); await f.publish(f.record(), { ...f.principal(), ip: "shared-ip" });
  });
  it("meters registration-only reservations across bindings without charging exact creation retries twice", async () => {
    const f = setup();
    for (let i = 0; i < 60; i++) {
      const a = await f.register(f.record(), { ...f.principal(), ip: "shared-ip" });
      await f.register(a.r, a.p, a.ticket);
    }
    expect(f.store.get<number[]>("adc:quota:create-ip:shared-ip")).toHaveLength(60);
    await refused(new AddCodeRendezvous(f.store, f.now).member({ type: "add_code_ticket_register", ticket_id: randomHex(16), header: f.record().header }, { ...f.principal(), ip: "shared-ip" }, origin), "quota_exceeded");
    expect(f.store.scan("adc:route:", 100)).toHaveLength(60);
  });
  it("keeps publication-IP protection when a different IP reserved the ticket", async () => {
    const f = setup();
    for (let i = 0; i < 60; i++) {
      const a = await f.register();
      await f.put(a.r, { ...a.p, ip: "publisher-ip" });
      await f.put(a.r, { ...a.p, ip: "publisher-ip" });
      await f.remove(a);
    }
    const a = await f.register();
    await refused(f.put(a.r, { ...a.p, ip: "publisher-ip" }), "quota_exceeded");
    expect(f.store.get<number[]>("adc:quota:create-ip:publisher-ip")).toHaveLength(60);
  });
  it.each(["delete", "close"])("bounds sustained %s retries without sweeping or rewriting completed cleanup", async kind => {
    const f = setup(), a = await f.publish();
    const frame = kind === "close" ? { type: "add_code_ticket_close", ticket_id: a.ticket } : { type: "add_code_delete", locator: a.r.header.locator, record_hash: await digest(C(a.r)) };
    const ack = await f.box.member(frame, a.p, origin);
    const sweep = vi.spyOn(f.box, "sweep"), scan = vi.spyOn(f.store, "scan"), put = vi.spyOn(f.store, "put"), del = vi.spyOn(f.store, "delete");
    for (let i = 0; i < 300; i++) {
      if (i < 120) expect(await f.box.member(frame, a.p, origin)).toEqual(ack);
      else await refused(f.box.member(frame, a.p, origin), "quota_exceeded");
    }
    expect(sweep).not.toHaveBeenCalled();
    expect(scan.mock.calls.every(([prefix]) => !prefix.startsWith("adc:route:"))).toBe(true);
    expect(put.mock.calls.every(([key]) => key.startsWith("adc:cleanup-quota:"))).toBe(true);
    expect(del).not.toHaveBeenCalled();
    f.advance(-1);
    await refused(new AddCodeRendezvous(f.store, f.now).member(frame, a.p, origin), "quota_exceeded");
  });
  it("reserves first delete and close even with saturated ordinary and cleanup budgets", async () => {
    const f = setup(), p = f.principal(), a = await f.publish(f.record(), p), b = await f.publish(f.record(), p);
    await f.remove(a);
    for (let i = 0; i < 120; i++) await f.remove(a);
    await refused(f.remove(a), "quota_exceeded");
    for (let i = 0; i < 8192; i++) {
      f.store.put(`adc:quota:seed-${i}`, [f.now()], f.now() + 60_000);
      f.store.put(`adc:cleanup-quota:seed-${i}`, [f.now()], f.now() + 60_000);
    }
    await f.box.member({ type: "add_code_delete", locator: b.r.header.locator, record_hash: await digest(C(b.r)) }, p, origin);
    await f.remove(b);
    expect(f.store.scan("adc:record:", 10)).toEqual([]);
    await refused(f.box.member({ type: "add_code_ticket_close", ticket_id: randomHex(16) }, p, origin), "quota_exceeded");
  });
  it("backfills older public cleanup lookups once without relying on quota space", async () => {
    const f = setup(), a = await f.publish(), hash = await digest(C(a.r));
    for (const row of f.store.scan("adc:record-route:", 10)) f.store.delete(row.key);
    f.store.delete("add-code:record-index:v1");
    for (let i = 0; i < 8192; i++) f.store.put(`adc:cleanup-quota:seed-${i}`, [f.now()], f.now() + 60_000);
    const reopened = new AddCodeRendezvous(f.store, f.now), scan = vi.spyOn(f.store, "scan");
    await reopened.member({ type: "add_code_delete", locator: a.r.header.locator, record_hash: hash }, a.p, origin);
    await reopened.member({ type: "add_code_ticket_close", ticket_id: a.ticket }, a.p, origin);
    expect(scan).not.toHaveBeenCalled();
  });
  it.each(["delete", "close", "malformed"])("bounds %s cleanup misses before scans, and records each refusal", async kind => {
    const f = setup(), p = f.principal();
    const frame = kind === "close" ? { type: "add_code_ticket_close", ticket_id: randomHex(16) } : kind === "delete" ? { type: "add_code_delete", locator: "AA", record_hash: randomHex(32) } : { type: "add_code_ticket_close" };
    const sweep = vi.spyOn(f.box, "sweep"), scan = vi.spyOn(f.store, "scan");
    for (let i = 0; i < 120; i++) await refused(f.box.member(frame, p, origin), kind === "close" ? "unavailable" : kind === "delete" ? "forbidden" : "invalid_shape");
    await refused(f.box.member(frame, p, origin), "quota_exceeded");
    expect(f.store.get<number[]>(`adc:cleanup-quota:binding:${p.binding}`)).toHaveLength(120);
    expect(sweep).not.toHaveBeenCalled();
    expect(scan.mock.calls.every(([prefix]) => prefix === "adc:cleanup-quota:")).toBe(true);
  });
  it("shares cleanup IP work across bindings while reserving first cleanup", async () => {
    const f = setup(), drafts = [];
    for (let i = 0; i < 3; i++) drafts.push(await f.register(f.record(), { ...f.principal(), ip: "cleanup-ip" }));
    for (const a of drafts.slice(0, 2)) {
      await f.remove(a);
      for (let i = 0; i < 120; i++) await f.remove(a);
    }
    const last = drafts[2]!;
    await f.remove(last);
    await refused(f.remove(last), "quota_exceeded");
    expect(f.store.get<number[]>("adc:cleanup-quota:ip:cleanup-ip")).toHaveLength(240);
  });
  it("retains the cleanup hourly budget across minute windows and recreation", async () => {
    const f = setup(), a = await f.register(); await f.remove(a);
    for (let minute = 0; minute < 6; minute++) {
      for (let i = 0; i < 100; i++) await f.remove(a);
      f.advance(60_000);
    }
    await refused(new AddCodeRendezvous(f.store, f.now).member({ type: "add_code_ticket_close", ticket_id: a.ticket }, a.p, origin), "quota_exceeded");
  });
  it("refuses exhausted member work before sweeping, so another frame cannot bypass cleanup bounds", async () => {
    const f = setup(), p = f.principal();
    f.store.put(`adc:quota:member-binding:${p.binding}`, Array(120).fill(f.now()), f.now() + 3_600_000);
    const sweep = vi.spyOn(f.box, "sweep");
    await refused(f.box.member({ type: "add_code_ticket_poll", ticket_id: randomHex(16) }, p, origin), "quota_exceeded");
    expect(sweep).not.toHaveBeenCalled();
  });
  it.each([false, true])("caps fetches at thirty/minute across locators (account=%s)", async account => {
    const f = setup(); await f.publish();
    for (let i = 0; i < 30; i++) await f.box.fetch({ locator: "H4" }, account ? `ip-${i}` : "ip", account ? "account" : undefined);
    await refused(f.box.fetch({ locator: "AA" }, account ? "new-ip" : "ip", account ? "account" : undefined), "quota_exceeded");
    f.advance(60_000); await f.box.fetch({ locator: "H4" }, "ip", account ? "account" : undefined);
  });
  it("caps locator fetches at 120/minute and 600/sliding ten minutes", async () => {
    const f = setup(); await f.publish();
    for (let minute = 0; minute < 5; minute++) {
      for (let i = 0; i < 120; i++) await f.box.fetch({ locator: "H4" }, `ip-${minute}-${i}`);
      await refused(f.box.fetch({ locator: "H4" }, `excess-${minute}`), "quota_exceeded");
      f.advance(60_000);
    }
    await refused(f.box.fetch({ locator: "H4" }, "fresh"), "quota_exceeded");
  });
  it.each([false, true])("caps hourly fetches at 300 (account=%s)", async account => {
    const f = setup(); await f.publish();
    for (let minute = 0; minute < 10; minute++) {
      for (let i = 0; i < 30; i++) await f.box.fetch({ locator: "H4" }, account ? `ip-${minute}-${i}` : "shared", account ? "account" : undefined);
      if (minute < 9) f.advance(60_000);
    }
    // Keep the last minute below the original expiry while escaping its minute budget.
    f.advance(59_999);
    await refused(f.box.fetch({ locator: "AA" }, account ? "fresh" : "shared", account ? "account" : undefined), "quota_exceeded");
  });
  it("charges malformed and missing fetches and does not refill on clock rollback", async () => {
    const f = setup();
    for (let i = 0; i < 30; i++) await refused(f.box.fetch({ locator: "AA" }, "miss-ip"), "unavailable");
    f.advance(-1);
    await refused(new AddCodeRendezvous(f.store, f.now).fetch({ locator: "AA", code: "NEVER_LOG_THIS" }, "miss-ip"), "quota_exceeded");
    expect(JSON.stringify(logs.mock.calls)).not.toContain("NEVER_LOG_THIS");
  });
  it("diagnoses unsupported operations and ticket versions without logging bodies", async () => {
    const f = setup(), a = await f.register();
    await refused(f.box.member({ type: "add_code_unknown" }, a.p, origin), "unknown_operation");
    const packet = f.packet(a.ticket);
    await refused(f.box.ticket({ ...packet, header: { ...packet.header, revision: 5 } }, origin, "B"), "unsupported_version");
    await refused(f.box.member({ type: "add_code_ticket_result", packet_hash: randomHex(32), packet: f.packet(a.ticket, true) }, a.p, origin), "unavailable");
  });
  it("fences a delayed registration even if binding deletion arrives before its first route", async () => {
    const f = setup(), p = f.principal(), r = f.record();
    f.box.deleteBinding(p.binding);
    await refused(f.register(r, p), "pair_used");
    expect(f.store.scan("adc:route:", 1)).toEqual([]);
    f.advance(660_000); f.box.sweep();
    expect(f.store.scan("adc:revoked:", 1)).toEqual([]);
    await refused(f.register(r, p), "pair_expired");
  });
  it("reserves a bounded admission fence when revocation metadata is saturated", async () => {
    const f = setup(), a = await f.publish();
    for (let i = 0; i < 8192; i++) f.store.put(`adc:revoked:seed-${i}`, true, f.now() + 660_000);
    f.box.deleteBinding(a.p.binding);
    expect(f.store.scan("adc:record:", 1)).toEqual([]);
    expect(f.store.scan("adc:revoked:", 8193)).toHaveLength(8192);
    expect(f.store.get("adc:admission-fence")).toBe(f.now() + 660_000);
    await refused(f.register(), "quota_exceeded");
  });
  it("bounds quota-miss metadata and fails admission safely when full", async () => {
    const f = setup();
    for (let i = 0; i < 8192; i++) f.store.put(`adc:quota:seed-${i}`, [f.now()], f.now() + 60_000);
    await refused(f.box.fetch({ locator: "AA" }, "new-ip"), "quota_exceeded");
    expect(f.store.scan("adc:quota:", 9000)).toHaveLength(8192);
  });
});

describe("opaque ticket routing", () => {
  it("queues repeatable requests and returns only the exact connector-selected B-encrypted result", async () => {
    const f = setup(), a = await f.publish(), request = f.packet(a.ticket), hash = await digest(C(request));
    expect(await f.box.ticket(request, origin, "B")).toEqual({ pending: true });
    expect(await f.box.ticket(request, origin, "B")).toEqual({ pending: true });
    const poll = { type: "add_code_ticket_poll", ticket_id: a.ticket };
    expect(await f.box.member(poll, a.p, origin)).toEqual({ type: "add_code_ticket_packets", ticket_id: a.ticket, packets: [{ packet_hash: hash, packet: request }] });
    const response = f.packet(a.ticket, true, request.header.request_id), result = { type: "add_code_ticket_result", packet_hash: hash, packet: response };
    await f.box.member(result, a.p, origin); await f.box.member(result, a.p, origin);
    await refused(f.box.ticket({ ...request, enc: randomHex(32) }, origin, "E"), "pair_used");
    await refused(f.box.member({ ...result, packet: { ...response, enc: randomHex(32) } }, a.p, origin), "idempotency_conflict");
    await refused(f.box.member(poll, { ...a.p, connector: false }, origin), "forbidden");
    await refused(f.box.member(poll, f.principal(), origin), "forbidden");
    const reopened = new AddCodeRendezvous(f.store, f.now);
    expect(await reopened.ticket(request, origin, "B")).toEqual({ packet: response });
    expect(await reopened.ticket(request, origin, "B")).toEqual({ packet: response });
    expect(f.store.scan("pair:", 20)).toEqual([]);
  });
  it("does not let the first opaque packet reserve, replace or cancel the connector's offer", async () => {
    const f = setup(), a = await f.publish(), invalid = f.packet(a.ticket), valid = { ...invalid, enc: randomHex(32) };
    await f.box.ticket(invalid, origin, "E"); await f.box.ticket(valid, origin, "B");
    const response = f.packet(a.ticket, true, valid.header.request_id);
    await f.box.member({ type: "add_code_ticket_result", packet_hash: await digest(C(valid)), packet: response }, a.p, origin);
    await refused(f.box.ticket(invalid, origin, "E"), "pair_used");
    expect(f.store.scan("adc:packet:", 40)).toHaveLength(1);
    expect(await f.box.ticket(valid, origin, "B")).toEqual({ packet: response });
    await refused(f.box.ticket(invalid, origin, "E"), "pair_used");
  });
  it("enforces six attempts/minute and thirty/original lifetime including exact retries", async () => {
    const f = setup(), a = await f.publish(), packet = f.packet(a.ticket);
    for (let minute = 0; minute < 5; minute++) {
      for (let i = 0; i < 6; i++) await f.box.ticket(packet, origin, "B");
      await refused(f.box.ticket(packet, origin, "B"), "quota_exceeded"); f.advance(60_000);
    }
    await refused(f.box.ticket(packet, origin, "B"), "quota_exceeded");
    expect(f.store.scan("adc:packet:", 40)).toHaveLength(1);
  });
  it("bounds distinct unverified packets separately from the Pair budget", async () => {
    const f = setup(), a = await f.publish();
    for (let i = 0; i < 30; i++) {
      if (i && i % 6 === 0) f.advance(60_000);
      await f.box.ticket(f.packet(a.ticket), origin, `sender-${i}`);
    }
    expect(f.store.scan("adc:packet:", 40)).toHaveLength(30);
    f.advance(60_000); await refused(f.box.ticket(f.packet(a.ticket), origin, "fresh"), "quota_exceeded");
    expect(f.store.scan("adc:packet:", 40)).toHaveLength(30);
    expect(f.store.scan("pair:", 1)).toEqual([]);
  });
  it("retains the exact sealed result after close across retries and restart", async () => {
    const f = setup(), a = await f.publish(), packet = f.packet(a.ticket), other = f.packet(a.ticket);
    await f.box.ticket(packet, origin, "B"); await f.box.ticket(other, origin, "E");
    const response = f.packet(a.ticket, true, packet.header.request_id);
    const result = { type: "add_code_ticket_result", packet_hash: await digest(C(packet)), packet: response };
    await f.box.member(result, a.p, origin);
    f.advance(300_000);
    await f.remove(a); await f.remove(a);
    const reopened = new AddCodeRendezvous(f.store, f.now);
    for (const prefix of ["adc:record:", "adc:packet:"]) expect(f.store.scan(prefix, 40)).toEqual([]);
    expect(f.store.get(`adc:route:${a.ticket}`)).toMatchObject({ terminal: true, pending: [], accepted: result.packet_hash });
    await refused(reopened.ticket(other, origin, "E"), "unavailable");
    await refused(reopened.ticket({ ...packet, enc: randomHex(32) }, origin, "E"), "unavailable");
    await refused(reopened.fetch({ locator: "H4" }, "B"), "unavailable");
    await refused(f.put(a.r, a.p), "unavailable");
    await refused(f.register(a.r, a.p, a.ticket), "pair_used");
    await refused(reopened.member({ type: "add_code_ticket_poll", ticket_id: a.ticket }, a.p, origin), "unavailable");
    await refused(reopened.member(result, a.p, origin), "unavailable");
    f.advance(299_999);
    expect(reopened.nextAlarm()).toBe(a.r.header.expires);
    expect(await reopened.ticket(packet, origin, "B")).toEqual({ packet: response });
    expect(f.store.scan("adc:result:", 40)).toHaveLength(1);
    expect(f.store.get(`adc:route:${a.ticket}`)).toHaveProperty("accepted", result.packet_hash);
    expect(await reopened.ticket(packet, origin, "B")).toEqual({ packet: response });
    await f.remove(a);
    expect(await new AddCodeRendezvous(f.store, f.now).ticket(packet, origin, "B")).toEqual({ packet: response });
  });
  it("rejects malformed or unauthorized completion without erasing the accepted result", async () => {
    const f = setup(), a = await f.publish(), packet = f.packet(a.ticket);
    await f.box.ticket(packet, origin, "B");
    const response = f.packet(a.ticket, true, packet.header.request_id);
    await f.box.member({ type: "add_code_ticket_result", packet_hash: await digest(C(packet)), packet: response }, a.p, origin);
    const close = { type: "add_code_ticket_close", ticket_id: a.ticket };
    for (const completed of ["true", 1, null]) await refused(f.box.member({ ...close, completed }, a.p, origin), "invalid_shape");
    await refused(f.box.member({ ...close, completed: true, unknown: true }, a.p, origin), "invalid_shape");
    await refused(f.box.member({ ...close, completed: true }, { ...a.p, connector: false }, origin), "forbidden");
    await refused(f.box.member({ ...close, completed: true }, f.principal(), origin), "forbidden");
    await f.box.member({ ...close, completed: false }, a.p, origin);
    expect(await f.box.ticket(packet, origin, "B")).toEqual({ packet: response });
    expect(f.store.scan("adc:result:", 40)).toHaveLength(1);
  });
  it.each([false, true])("erases only the completed pair's result and never revives it (closed=%s)", async closed => {
    const f = setup(), a = await f.publish(), packet = f.packet(a.ticket);
    await f.box.ticket(packet, origin, "B");
    const result = { type: "add_code_ticket_result", packet_hash: await digest(C(packet)), packet: f.packet(a.ticket, true, packet.header.request_id) };
    await f.box.member(result, a.p, origin);
    expect(await f.box.ticket(packet, origin, "B")).toEqual({ packet: result.packet });
    if (closed) await f.remove(a);
    expect(await f.box.ticket(packet, origin, "B")).toEqual({ packet: result.packet });
    const next = await f.publish(f.record(), a.p), nextPacket = f.packet(next.ticket);
    await f.box.ticket(nextPacket, origin, "B");
    const nextResult = { type: "add_code_ticket_result", packet_hash: await digest(C(nextPacket)), packet: f.packet(next.ticket, true, nextPacket.header.request_id) };
    await f.box.member(nextResult, next.p, origin);
    const complete = { type: "add_code_ticket_close", ticket_id: a.ticket, completed: true };
    await f.box.member(complete, a.p, origin);
    await f.box.member(complete, a.p, origin);
    await f.remove(a);
    expect(f.store.get(`adc:result:${a.ticket}`)).toBeUndefined();
    expect(f.store.get(`adc:route:${a.ticket}`)).toMatchObject({ terminal: true, pending: [], accepted: result.packet_hash });
    const reopened = new AddCodeRendezvous(f.store, f.now);
    await refused(reopened.ticket(packet, origin, "B"), "unavailable");
    await refused(reopened.member(result, a.p, origin), "unavailable");
    await refused(f.register(a.r, a.p, a.ticket), "pair_used");
    expect(await reopened.ticket(nextPacket, origin, "B")).toEqual({ packet: nextResult.packet });
  });
  it.each([false, true])("returns the identical result to concurrent retries (closed=%s)", async closed => {
    const f = setup(), a = await f.publish(), packet = f.packet(a.ticket);
    await f.box.ticket(packet, origin, "B");
    const response = f.packet(a.ticket, true, packet.header.request_id);
    await f.box.member({ type: "add_code_ticket_result", packet_hash: await digest(C(packet)), packet: response }, a.p, origin);
    if (closed) await f.remove(a);
    expect(await Promise.all([f.box.ticket(packet, origin, "B"), new AddCodeRendezvous(f.store, f.now).ticket(packet, origin, "B")])).toEqual([{ packet: response }, { packet: response }]);
    expect(f.store.scan("adc:result:", 40)).toHaveLength(1);
  });
  it.each(["alarm", "ticket"])("erases an unread closed result at its original expiry via %s", async trigger => {
    const f = setup(), a = await f.publish(), packet = f.packet(a.ticket);
    await f.box.ticket(packet, origin, "B");
    await f.box.member({ type: "add_code_ticket_result", packet_hash: await digest(C(packet)), packet: f.packet(a.ticket, true, packet.header.request_id) }, a.p, origin);
    f.advance(300_000); await f.remove(a);
    f.advance(299_999); await f.remove(a);
    const reopened = new AddCodeRendezvous(f.store, f.now);
    expect(reopened.nextAlarm()).toBe(a.r.header.expires);
    expect(f.store.scan("adc:result:", 40)).toHaveLength(1);
    f.advance(1);
    if (trigger === "alarm") reopened.sweep();
    await refused(reopened.ticket(packet, origin, "B"), "unavailable");
    expect(f.store.scan("adc:result:", 40)).toEqual([]);
    expect(f.store.get(`adc:route:${a.ticket}`)).toHaveProperty("accepted");
    f.advance(-1);
    await refused(reopened.ticket(packet, origin, "B"), "unavailable");
  });
  it("cannot create an accepted result after a pending-only ticket has closed", async () => {
    const f = setup(), a = await f.publish(), packet = f.packet(a.ticket);
    await f.box.ticket(packet, origin, "B");
    await f.remove(a);
    await refused(f.box.member({ type: "add_code_ticket_result", packet_hash: await digest(C(packet)), packet: f.packet(a.ticket, true, packet.header.request_id) }, a.p, origin), "unavailable");
    await refused(f.box.ticket(packet, origin, "B"), "unavailable");
    for (const prefix of ["adc:record:", "adc:packet:", "adc:result:"]) expect(f.store.scan(prefix, 40)).toEqual([]);
  });
  it.each([6, 30])("keeps %i pre-close attempts in the result-retrieval quotas", async attempts => {
    const f = setup(), a = await f.publish(), packet = f.packet(a.ticket);
    for (let i = 0; i < attempts; i++) {
      if (i && i % 6 === 0) f.advance(60_000);
      expect(await f.box.ticket(packet, origin, "B")).toEqual({ pending: true });
    }
    await f.box.member({ type: "add_code_ticket_result", packet_hash: await digest(C(packet)), packet: f.packet(a.ticket, true, packet.header.request_id) }, a.p, origin);
    await f.remove(a);
    await refused(f.box.ticket(packet, origin, "B"), "quota_exceeded");
    expect(f.store.get(`adc:route:${a.ticket}`)).toMatchObject({ attempts, pending: [] });
    f.advance(60_000);
    const reopened = new AddCodeRendezvous(f.store, f.now);
    if (attempts === 30) await refused(reopened.ticket(packet, origin, "B"), "quota_exceeded");
    else {
      expect(await reopened.ticket(packet, origin, "B")).toHaveProperty("packet");
      expect(await reopened.ticket(packet, origin, "B")).toHaveProperty("packet");
    }
  });
  it("shares the thirty/minute IP quota across closed exact-result retrievals", async () => {
    const f = setup();
    for (let i = 0; i < 31; i++) {
      const a = await f.publish(), packet = f.packet(a.ticket);
      await f.box.ticket(packet, origin, `reserve-${i}`);
      await f.box.member({ type: "add_code_ticket_result", packet_hash: await digest(C(packet)), packet: f.packet(a.ticket, true, packet.header.request_id) }, a.p, origin);
      await f.remove(a);
      if (i < 30) expect(await f.box.ticket(packet, origin, "shared-result-ip")).toHaveProperty("packet");
      else {
        await refused(new AddCodeRendezvous(f.store, f.now).ticket(packet, origin, "shared-result-ip"), "quota_exceeded");
        expect(f.store.get(`adc:route:${a.ticket}`)).toMatchObject({ attempts: 1 });
      }
    }
    expect(f.store.get<number[]>("adc:quota:ticket-ip:shared-result-ip")).toHaveLength(30);
  });
  it("erases a retained closed result when its binding is deleted", async () => {
    const f = setup(), a = await f.publish(), packet = f.packet(a.ticket);
    await f.box.ticket(packet, origin, "B");
    await f.box.member({ type: "add_code_ticket_result", packet_hash: await digest(C(packet)), packet: f.packet(a.ticket, true, packet.header.request_id) }, a.p, origin);
    await f.remove(a); f.box.deleteBinding(a.p.binding);
    expect(f.store.scan("adc:result:", 40)).toEqual([]);
    await refused(f.box.ticket(packet, origin, "B"), "unavailable");
  });
  it("removes records, requests and cached results on expiry", async () => {
    const f = setup(), a = await f.publish(), packet = f.packet(a.ticket);
    await f.box.ticket(packet, origin, "B");
    await f.box.member({ type: "add_code_ticket_result", packet_hash: await digest(C(packet)), packet: f.packet(a.ticket, true, packet.header.request_id) }, a.p, origin);
    f.advance(600_000); f.box.sweep();
    for (const prefix of ["adc:record:", "adc:packet:", "adc:result:"]) expect(f.store.scan(prefix, 40)).toEqual([]);
    await refused(f.box.ticket(packet, origin, "B"), "unavailable");
    await refused(f.box.member({ type: "add_code_ticket_register", ticket_id: a.ticket, header: a.r.header }, a.p, origin), "pair_expired");
  });
  it("matches vector HPKE packet shapes and fixed request/result sizes", () => {
    const f = setup();
    for (const vector of vectors.hpke.filter(item => item.id === "ticket_request" || item.id === "ticket_result")) checkTicketPacket({ header: vector.header, enc: vector.enc, ciphertext: vector.ciphertext }, origin, vector.direction === "result");
    for (const response of [false, true]) {
      const packet = f.packet(randomHex(16), response);
      checkTicketPacket(packet, origin, response);
      expect(() => checkTicketPacket({ ...packet, ciphertext: packet.ciphertext.slice(2) }, origin, response)).toThrow();
      expect(() => checkTicketPacket({ ...packet, header: { ...packet.header, revision: 5 } }, origin, response)).toThrow();
    }
  });
  it("logs only allowed local identifiers, codes, states and timings across success and failure", async () => {
    const f = setup(), a = await f.publish(), packet = f.packet(a.ticket);
    await f.box.ticket(packet, origin, "B");
    await refused(f.box.member({ type: "add_code_put", record: { ...a.r, secret: "secret-canary" } }, a.p, origin), "invalid_shape");
    const canaries = [vectors.code, vectors.ticket.ticket_key, vectors.values.sas, vectors.ticket_result_mac, a.r.nonce, a.r.header.record_salt, a.r.header.record_id, a.r.ciphertext, packet.enc, packet.ciphertext, "secret-canary"].filter((x): x is string => typeof x === "string");
    const output = JSON.stringify(logs.mock.calls);
    for (const canary of canaries) expect(output).not.toContain(canary);
    for (const [line] of logs.mock.calls) {
      const event = JSON.parse(String(line));
      expect(Object.keys(event).every(key => ["code", "operation", "operationId", "errorType", "errorCode", "elapsedMs", "count"].includes(key))).toBe(true);
    }
  });
});
