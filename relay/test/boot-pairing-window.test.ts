// SPDX-License-Identifier: MIT
import { expect, test, vi } from "vitest";
import { env } from "cloudflare:test";
import { BootAllocationGrants } from "../src/mailbox/boot-grants";
import { BootPairingMailbox } from "../src/mailbox/boot-pairing";
import { DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { Mailbox } from "../src/mailbox/mailbox";
import { MailboxTransport } from "../src/mailbox/transport";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { canonical, randomHex, type Envelope } from "../src/mailbox/wire";
import { identity, signature } from "./mailbox-fixture";

const minute = 60_000;
async function fixture(lifetime = 30 * minute, skew = 0) {
  let now = Date.now();
  const store = new MemoryMailboxStorage(), ledger = new MemoryMailboxStorage();
  const grants = new BootAllocationGrants(ledger, () => now);
  const box = new BootPairingMailbox(store, () => now);
  const phone = await identity(), connector = await identity(), owner = await identity();
  phone.device.admin = true;
  const operation = randomHex(16);
  const setup = { extension: "boot_pairing_v1", mode: "e2e_v1", url: "wss://mailbox.example/e2e/v1", operation_id: operation, binding: `gw-byoc-${operation}`, pair_id: randomHex(16), issued: now + skew, expires: now + skew + lifetime, owner_key: owner.device.sign_key, device: phone.device, device_nonce: randomHex(32), provider: "hetzner" };
  const reservation = { setup, setup_signature: await signature(phone.signing, "boot-setup", setup) };
  const request = (operation: string, body: unknown) => box.request({ extension: "boot_pairing_v1", operation, body }, "https://mailbox.example", async (scope, grant) => {
    const owned = { ...scope, account: "window-account" };
    if (grant === undefined) return { account: owned.account, candidateHash: "", ...grants.mint(owned) };
    grants.check(owned, grant);
    return { account: owned.account, candidateHash: await grants.consume({ ...owned, check_only: true }, grant), commit: async () => { await grants.consume(owned, grant); } };
  });
  const issued = await request("grant", reservation) as { grant: string; candidate_token: string };
  await request("reserve", { ...reservation, grant: issued.grant });
  async function envelope(from = connector, to = phone): Promise<Envelope> {
    const unsigned = { header: { v: 1 as const, mode: "e2e_v1" as const, binding: setup.binding, epoch: 1, sender: from.device.id, seq: 1, id: randomHex(16), time: now, notify_class: "silent" as const, bucket: 1024, nonce: randomHex(12), recipients: [{ id: to.device.id, key_id: to.device.key_id }] }, wraps: [{ id: to.device.id, enc: randomHex(32), ct: randomHex(48) }], ciphertext: randomHex(1040) };
    return { ...unsigned, signature: await signature(from.signing, "envelope", unsigned) };
  }
  return { store, grants, setup, phone, connector, owner, request, envelope, issued, advance: (ms: number) => now += ms, now: () => now };
}

// Early selects matter: a 30-minute setup selected after 5 minutes still has
// 25 minutes left, past the 10-minute manual pairing cap.
test.each([[30, 1], [30, 5], [30, 25], [10, 1], [10, 9]])("%i-minute setup selected after %i minutes registers and returns its sealed receipt without extending expiry", async (lifetime, elapsed) => {
  const f = await fixture(lifetime * minute);
  f.advance(elapsed * minute);
  await f.request("announce", { connector: f.connector.device, envelope: await f.envelope(), candidate_token: f.issued.candidate_token });
  const select = { connector: f.connector.device, transcript_hash: randomHex(32), envelope: await f.envelope(f.phone, f.connector) };
  await f.request("select", { ...select, signature: await signature(f.phone.signing, "boot-select", select) });
  const auth = new DeviceKeyAuthProvider(f.store, f.now), mailbox = new Mailbox(f.store, f.now);
  const challenge = await auth.challenge("https://mailbox.example", f.setup.binding, f.connector.device.id);
  const session = await mailbox.authenticate({ type: "auth", provider: "device-key", challenge, token: null, signature: await signature(f.connector.signing, "transport-auth", challenge) }, randomHex(16), "https://mailbox.example", auth);
  const body = { v: 1 as const, binding: f.setup.binding, epoch: 1, previous: "00".repeat(32), owner_key: f.setup.owner_key, connector: f.connector.device, devices: [f.phone.device] };
  await mailbox.register(session.id, { body, signer: "owner", signature: await signature(f.owner.signing, "device-list", { body, signer: "owner" }) });
  const receipt = await f.envelope();
  await f.request("result", { envelope: receipt });
  expect(f.grants.liveAllocations()).toHaveLength(1);
  f.advance(31 * minute);
  f.grants.compact();
  expect(f.grants.liveAllocations()).toHaveLength(1);
  const poll = { endpoint: f.phone.device.id, expires: f.now() + minute };
  expect(await f.request("poll", { ...poll, signature: await signature(f.phone.signing, "boot-poll", poll) })).toMatchObject({ receipt });
  expect(f.grants.retire({ account: "window-account", binding: f.setup.binding })).toBe("retired");
  expect(f.grants.liveAllocations()).toHaveLength(0);
});

test("31-minute signed lifetime is refused before a grant or route allocation", async () => {
  await expect(fixture(31 * minute)).rejects.toThrow("pair_expired");
});

test.each([1, 59000, 60000])("boot setup %i ms ahead reaches grant, reserve, poll and selection without changing signed expiry", async skew => {
  const f = await fixture(30 * minute, skew);
  const poll = { endpoint: f.phone.device.id, expires: f.now() + minute + skew };
  expect(await f.request("poll", { ...poll, signature: await signature(f.phone.signing, "boot-poll", poll) })).toMatchObject({ type: "boot_state" });
  await f.request("announce", { connector: f.connector.device, envelope: await f.envelope(), candidate_token: f.issued.candidate_token });
  const select = { connector: f.connector.device, transcript_hash: randomHex(32), envelope: await f.envelope(f.phone, f.connector) };
  await expect(f.request("select", { ...select, signature: await signature(f.phone.signing, "boot-select", select) })).resolves.toEqual({ type: "selected" });
  expect(f.store.get<{ provisional: { expires: number } }>("registry")?.provisional.expires).toBe(f.setup.expires);
  f.advance(30 * minute + skew);
  await expect(f.request("challenge", {})).rejects.toThrow("pair_expired");
});

test.each([60001, 61000, -30 * minute, -30 * minute - 1])("boot setup offset %i ms remains refused", async skew => {
  await expect(fixture(30 * minute, skew)).rejects.toThrow("pair_expired");
});

test.each([minute + 60001, minute + 61000, 0, -1])("boot poll expiry offset %i ms remains refused", async offset => {
  const f = await fixture();
  const poll = { endpoint: f.phone.device.id, expires: f.now() + offset };
  await expect(f.request("poll", { ...poll, signature: await signature(f.phone.signing, "boot-poll", poll) })).rejects.toThrow("unauthenticated");
});

test("31-minute-old setup refuses new enrollment with a content-free pair_expired event", async () => {
  const f = await fixture();
  f.advance(31 * minute);
  const clock = vi.spyOn(Date, "now").mockImplementation(f.now);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    const transport = new MailboxTransport(f.store, { accept: () => { throw Error("no_socket"); }, sockets: () => [], alarm: async () => {}, sendWake: async () => true }, env);
    const response = await transport.fetch(new Request(`https://mailbox.example/e2e/v1?binding=${f.setup.binding}`, { method: "POST", body: canonical({ extension: "boot_pairing_v1", operation: "announce", body: { connector: f.connector.device, envelope: await f.envelope(), candidate_token: f.issued.candidate_token } }) }));
    expect(await response.json()).toEqual({ error: "pair_expired" });
    expect(log).toHaveBeenCalledWith(JSON.stringify({ code: "boot_pairing_mailbox_failed", errorType: "MailboxError", errorCode: "pair_expired" }));
    expect(JSON.stringify(log.mock.calls)).not.toContain(f.issued.candidate_token);
    expect(f.store.get("registry")).toBeUndefined();
  } finally { log.mockRestore(); clock.mockRestore(); }
});

test("unfinished route keeps only its original ten-minute cleanup grace", async () => {
  const f = await fixture();
  f.advance(30 * minute);
  expect(f.store.expired(f.now(), 100)).not.toContain("boot:route");
  await expect(f.request("challenge", {})).rejects.toThrow("pair_expired");
  f.advance(10 * minute);
  expect(f.store.expired(f.now(), 100)).toContain("boot:route");
});

test("an alarm failure after a boot write is unavailable, and the exact retry reconciles it", async () => {
  const f = await fixture();
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  let alarmUnavailable = true;
  const transport = new MailboxTransport(f.store, {
    accept: () => { throw Error("no_socket"); }, sockets: () => [],
    alarm: async () => { if (alarmUnavailable) throw Error("PRIVATE_INFRASTRUCTURE_CANARY"); },
    sendWake: async () => true,
  }, env);
  const body = canonical({ extension: "boot_pairing_v1", operation: "announce", body: { connector: f.connector.device, envelope: await f.envelope(), candidate_token: f.issued.candidate_token } });
  const request = () => new Request(`https://mailbox.example/e2e/v1?binding=${f.setup.binding}`, { method: "POST", body });
  try {
    const response = await transport.fetch(request());
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
    expect(f.store.scan("boot:candidate:", 9)).toHaveLength(1);
    expect(log).toHaveBeenCalledWith(JSON.stringify({ code: "boot_pairing_mailbox_failed", errorType: "Error", errorCode: "temporarily_unavailable" }));
    const exported = JSON.stringify(log.mock.calls);
    for (const secret of ["PRIVATE_INFRASTRUCTURE_CANARY", f.issued.candidate_token, f.setup.binding, f.connector.device.sign_key]) expect(exported).not.toContain(secret);
    alarmUnavailable = false;
    const retried = await transport.fetch(request());
    expect(retried.status).toBe(200);
    expect(await retried.json()).toEqual({ type: "announced" });
    expect(f.store.scan("boot:candidate:", 9)).toHaveLength(1);
  } finally { log.mockRestore(); }
});

test("a malformed signed setup URL stays a typed client refusal", async () => {
  const f = await fixture();
  f.setup.url = "PRIVATE_INVALID_URL_CANARY";
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    const transport = new MailboxTransport(f.store, { accept: () => { throw Error("no_socket"); }, sockets: () => [], alarm: async () => {}, sendWake: async () => true }, env);
    const body = { setup: f.setup, setup_signature: await signature(f.phone.signing, "boot-setup", f.setup) };
    const response = await transport.fetch(new Request(`https://mailbox.example/e2e/v1?binding=${f.setup.binding}`, { method: "POST", body: canonical({ extension: "boot_pairing_v1", operation: "grant", body }) }));
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_shape" });
    expect(log).toHaveBeenCalledWith(JSON.stringify({ code: "boot_pairing_mailbox_failed", errorType: "MailboxError", errorCode: "invalid_shape" }));
    expect(JSON.stringify(log.mock.calls)).not.toContain(f.setup.url);
  } finally { log.mockRestore(); }
});
