// SPDX-License-Identifier: MIT
import { env } from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { PairingMailbox } from "../src/mailbox/pairing";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { MailboxTransport } from "../src/mailbox/transport";
import { canonical, randomHex, type Envelope } from "../src/mailbox/wire";
import { fixture, identity, signature, type Identity } from "./mailbox-fixture";

async function setup() {
  const f = await fixture(), joined = await identity(), other = await identity();
  f.a.device.admin = true;
  const storage = new MemoryMailboxStorage(); storage.put("adc7-bind:control", { mode: "creation", pending: [] }); let now = Date.now();
  const box = new PairingMailbox(storage, () => now), pair = randomHex(16);
  async function packet(from: Identity, to: Identity, bucket = 1024, id = randomHex(16)) {
    const source = await f.envelope(from, 1, "silent");
    const unsigned = { header: { ...source.header, time: now, id, bucket, recipients: [{ id: to.device.id, key_id: to.device.key_id }] },
      wraps: [{ id: to.device.id, enc: randomHex(32), ct: randomHex(48) }], ciphertext: "42".repeat(bucket + 16) };
    const envelope: Envelope = { ...unsigned, signature: await signature(from.signing, "envelope", unsigned) };
    return { type: "pair" as const, pair_id: pair, envelope };
  }
  return { ...f, joined, other, box, storage, pair, packet, now: () => now, advance(ms: number) { now += ms; } };
}

describe("ciphertext bootstrap routing", () => {
  it("exports pair_expired for excessive peer skew at the transport boundary", async () => {
    const f = await setup();
    f.advance(61000);
    const offer = await f.packet(f.connector, f.a);
    f.advance(-61000);
    const clock = vi.spyOn(Date, "now").mockImplementation(f.now);
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      const transport = new MailboxTransport(f.storage, { accept() {}, sockets: () => [], async alarm() {}, async sendWake() { return true; } }, env);
      transport.box.provision({ binding: f.binding, connector: f.connector.device, expires: f.now() + 600000 });
      const provider = new DeviceKeyAuthProvider(f.storage), connection = randomHex(16);
      const login = async () => {
        const challenge = await provider.challenge("https://relay.test", f.binding, f.connector.device.id);
        return transport.box.authenticate({ type: "auth", provider: "device-key", challenge, token: null, signature: await signature(f.connector.signing, "transport-auth", challenge) }, connection, "https://relay.test", provider);
      };
      f.list.signature = await signature(f.owner.signing, "device-list", { body: f.list.body, signer: "owner" });
      await transport.box.register((await login()).id, f.list);
      const session = await login(), send = vi.fn();
      const socket = { deserializeAttachment: () => ({ role: "mailbox", connection, origin: "https://relay.test", session: session.id }), send } as unknown as WebSocket;
      await transport.message(socket, canonical(offer));
      expect(send).toHaveBeenCalledWith(canonical({ type: "error", code: "pair_expired" }));
      expect(log).toHaveBeenCalledWith(JSON.stringify({ code: "cloud.mailbox.failed", errorType: "MailboxError", errorCode: "pair_expired" }));
      expect(JSON.stringify(log.mock.calls)).not.toContain(offer.envelope.ciphertext);
      expect(f.storage.scan("pair:", 10)).toEqual([]);
    } finally { log.mockRestore(); clock.mockRestore(); }
  });
  it.each([1, 59000, 60000])("accepts a signed offer %i ms ahead without extending the relay's ten-minute route", async skew => {
    const f = await setup(), start = f.now();
    f.advance(skew);
    const offer = await f.packet(f.connector, f.a);
    f.advance(-skew);
    await expect(f.box.publish(offer, f.binding, f.connector.device.id, f.list, true)).resolves.toEqual(offer);
    expect(f.box.route(f.pair, f.binding).expires).toBe(start + 600000);
    f.advance(599999);
    expect(f.box.pending(f.pair, f.binding, f.a.device.id)).toEqual([offer]);
    f.advance(1);
    expect(() => f.box.route(f.pair, f.binding)).toThrow("pair_expired");
    expect(f.storage.expired(f.now(), 10)).toContain(`pair:${f.pair}`);
  });
  it.each([60001, 61000, -600000, -600001])("refuses an offer offset %i ms with pair_expired and allocates nothing", async skew => {
    const f = await setup();
    f.advance(skew);
    const offer = await f.packet(f.connector, f.a);
    f.advance(-skew);
    await expect(f.box.publish(offer, f.binding, f.connector.device.id, f.list, true)).rejects.toThrow("pair_expired");
    expect(f.storage.scan("pair:", 10)).toEqual([]);
  });
  it.each([1, 599999])("keeps the original deadline for an offer already %i ms old", async age => {
    const f = await setup(), start = f.now(), offer = await f.packet(f.connector, f.a);
    f.advance(age);
    await f.box.publish(offer, f.binding, f.connector.device.id, f.list, true);
    expect(f.box.route(f.pair, f.binding).expires).toBe(start + 600000);
    f.advance(600000 - age);
    expect(() => f.box.route(f.pair, f.binding)).toThrow("pair_expired");
  });
  it("persists private replies for only their recipient and pins one joining endpoint", async () => {
    const f = await setup(), offer = await f.packet(f.connector, f.a);
    await f.box.publish(offer, f.binding, f.connector.device.id, f.list, true);
    const reopened = new PairingMailbox(f.storage);
    expect(reopened.pending(f.pair, f.binding, f.a.device.id)).toEqual([offer]);
    expect(reopened.pending(f.pair, f.binding, f.b.device.id)).toEqual([]);
    const hello = await f.packet(f.joined, f.connector);
    await f.box.publish(hello, f.binding, f.joined.device.id, f.list, false);
    expect(reopened.pending(f.pair, f.binding, f.connector.device.id)).toEqual([hello]);
    expect(reopened.pendingConnector(f.binding, f.connector.device.id)).toEqual([hello]);
    await expect(f.box.publish(await f.packet(f.other, f.connector), f.binding, f.other.device.id, f.list, false)).rejects.toThrow("forbidden");
    await expect(f.box.publish(await f.packet(f.connector, f.other), f.binding, f.connector.device.id, f.list, true)).rejects.toThrow("forbidden");
    expect(() => reopened.pending(f.pair, "gw-wrong-binding", f.a.device.id)).toThrow("pair_used");
  });
  it("requires a signed connector offer to a current admin before creating a route", async () => {
    const f = await setup(), offer = await f.packet(f.connector, f.a);
    offer.envelope.signature = "00".repeat(64);
    await expect(f.box.publish(offer, f.binding, f.connector.device.id, f.list, true)).rejects.toThrow("invalid_envelope");
    await expect(f.box.publish(await f.packet(f.connector, f.b), f.binding, f.connector.device.id, f.list, true)).rejects.toThrow("forbidden");
    await expect(f.box.publish(await f.packet(f.joined, f.connector), f.binding, f.joined.device.id, f.list, false)).rejects.toThrow("forbidden");
    expect(f.storage.scan("pair:", 10)).toEqual([]);
  });
  it("replays exact packets without spending capacity and refuses changed IDs, expiry and overflow", async () => {
    const f = await setup(), offer = await f.packet(f.connector, f.a);
    const send = (value: unknown) => f.box.publish(value, f.binding, f.connector.device.id, f.list, true);
    await send(offer); await send(offer);
    await expect(send(await f.packet(f.connector, f.a, 1024, offer.envelope.header.id))).rejects.toThrow("idempotency_conflict");
    for (let i = 1; i < 16; i++) await send(await f.packet(f.connector, f.a));
    expect(f.box.pending(f.pair, f.binding, f.a.device.id)).toHaveLength(16);
    await expect(send(await f.packet(f.connector, f.a))).rejects.toThrow("limit_exceeded");
    f.advance(600000);
    expect(() => f.box.pending(f.pair, f.binding, f.a.device.id)).toThrow("pair_expired");
    await expect(send(offer)).rejects.toThrow("pair_expired");
  });
  it("enforces the aggregate byte budget and eight-route budget", async () => {
    const f = await setup(), offer = await f.packet(f.connector, f.a, 65536);
    const send = (value: unknown) => f.box.publish(value, f.binding, f.connector.device.id, f.list, true);
    await send(offer);
    for (let i = 1; i < 7; i++) await send(await f.packet(f.connector, f.a, 65536));
    await expect(send(await f.packet(f.connector, f.a, 65536))).rejects.toThrow("limit_exceeded");
    for (let i = 1; i < 8; i++) await send({ ...await f.packet(f.connector, f.a), pair_id: randomHex(16) });
    await expect(send({ ...await f.packet(f.connector, f.a), pair_id: randomHex(16) })).rejects.toThrow("quota_exceeded");
  });
});
it("does not replay queued grouped Pair packets after the durable close fence", async () => {
  const f = await setup();
  f.box.reserve(f.pair, randomHex(16), f.binding, f.connector.device, f.a.device, f.now() + 120000);
  f.box.select(f.pair, f.joined.device.id, f.joined.device);
  const hello = await f.packet(f.joined, f.connector);
  await f.box.publish(hello, f.binding, f.joined.device.id, f.list, false);
  f.box.fence(f.pair);
  expect(new PairingMailbox(f.storage, f.now).pendingConnector(f.binding, f.connector.device.id)).toEqual([]);
});
it("pins pre-hello C replies to the complete saved B recipient and selected route", async () => {
  const f = await setup();
  f.box.reserve(f.pair, randomHex(16), f.binding, f.connector.device, f.a.device, f.now() + 120000);
  f.box.select(f.pair, f.joined.device.id, f.joined.device);
  const changedKey = { ...f.joined, device: { ...f.joined.device, key_id: randomHex(16) } };
  await expect(f.box.publish(await f.packet(f.connector, changedKey), f.binding, f.connector.device.id, f.list, true)).rejects.toThrow("forbidden");
  const request = await f.packet(f.joined, f.connector), reply = await f.packet(f.connector, f.joined);
  await f.box.publish(request, f.binding, f.joined.device.id, f.list, false);
  await f.box.publish(reply, f.binding, f.connector.device.id, f.list, true);
  const restored = new PairingMailbox(f.storage, f.now);
  expect(restored.pendingConnector(f.binding, f.connector.device.id)).toEqual([request]);
  expect(restored.pending(f.pair, f.binding, f.joined.device.id)).toEqual([reply]);
  expect(restored.pending(f.pair, f.binding, f.a.device.id)).toEqual([]);
  await f.box.publish(request, f.binding, f.joined.device.id, f.list, false);
  expect(restored.route(f.pair, f.binding).packets).toHaveLength(2);
});
