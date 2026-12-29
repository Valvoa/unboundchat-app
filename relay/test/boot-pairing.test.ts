// SPDX-License-Identifier: MIT
import { expect, test, vi } from "vitest";
import { env } from "cloudflare:test";
import { Mailbox } from "../src/mailbox/mailbox";
import { DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { MailboxTransport } from "../src/mailbox/transport";
import { BootPairingMailbox } from "../src/mailbox/boot-pairing";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { C, canonical, digest, randomHex, unhex, type Envelope } from "../src/mailbox/wire";
import { identity, signature, type Identity } from "./mailbox-fixture";
async function fixture(guest = false) {
  const store = new MemoryMailboxStorage(); let now = Date.now();
  const box = new BootPairingMailbox(store, () => now);
  const phone = await identity(), connector = await identity(), owner = await identity(); phone.device.admin = true;
  const setup = { extension: "boot_pairing_v1", mode: "e2e_v1", url: "wss://mailbox.example/e2e/v1", operation_id: randomHex(16), binding: `gw-${randomHex(16)}`, pair_id: randomHex(16), issued: now, expires: now + 600000, owner_key: owner.device.sign_key, device: phone.device, device_nonce: randomHex(32), provider: "hetzner" };
  const candidateToken = randomHex(32), candidateHash = await digest(unhex(candidateToken));
  const request = (operation: string, body: unknown) => box.request({ extension: "boot_pairing_v1", operation, body: operation === "announce" ? { ...(body as object), candidate_token: candidateToken } : body }, "https://mailbox.example", async () => ({ ...(guest ? { principal: { kind: "device" as const, key: owner.device.sign_key } } : { account: "account-1" }), candidateHash }));
  const reservation = { grant: randomHex(32), setup, setup_signature: await signature(phone.signing, "boot-setup", setup) };
  await request("reserve", reservation);
  async function envelope(from = connector, to = phone, bucket = 1024): Promise<Envelope> {
    const unsigned = { header: { v: 1 as const, mode: "e2e_v1" as const, binding: setup.binding, epoch: 1, sender: from.device.id, seq: 1, id: randomHex(16), time: now, notify_class: "silent" as const, bucket, nonce: randomHex(12), recipients: [{ id: to.device.id, key_id: to.device.key_id }] }, wraps: [{ id: to.device.id, enc: randomHex(32), ct: randomHex(48) }], ciphertext: "ab".repeat(bucket + 16) };
    return { ...unsigned, signature: await signature(from.signing, "envelope", unsigned) };
  }
  return { box, store, candidateToken, setup, phone, connector, owner, request, reservation, envelope, advance: (ms: number) => now += ms, now: () => now };
}
test("boot route requires a signed admitted setup and accepts no secret field", async () => {
  const f = await fixture();
  await expect(f.box.request({ extension: "boot_pairing_v1", operation: "reserve", body: f.reservation }, "https://mailbox.example", async () => null)).rejects.toThrow("unauthenticated");
  await expect(f.request("reserve", { ...f.reservation, secret: "secret-must-never-reach-mailbox" })).rejects.toThrow("invalid_shape");
  const wrong = { ...f.reservation, setup: { ...f.setup, provider: "manual" } };
  await expect(f.request("reserve", wrong)).rejects.toThrow();
  expect(JSON.stringify(f.store.scan("", 100))).not.toContain("secret-must-never-reach-mailbox");
});
test("first candidate cannot claim a route; phone locks one exact signed selection", async () => {
  const f = await fixture(); const thief = await identity();
  await f.request("announce", { connector: thief.device, envelope: await f.envelope(thief) });
  const announcement = await f.envelope();
  await f.request("announce", { connector: f.connector.device, envelope: announcement });
  expect(f.store.get<{ selected?: string }>("boot:route")?.selected).toBeUndefined();
  const select = { connector: f.connector.device, transcript_hash: randomHex(32), envelope: await f.envelope(f.phone, f.connector) };
  const selection = { ...select, signature: await signature(f.phone.signing, "boot-select", select) };
  await f.request("select", selection); await f.request("select", selection);
  expect(f.store.get<{ list?: unknown }>("registry")?.list).toBeUndefined();
  const changed = { connector: thief.device, transcript_hash: randomHex(32), envelope: await f.envelope(f.phone, thief) };
  await expect(f.request("select", { ...changed, signature: await signature(f.phone.signing, "boot-select", changed) })).rejects.toThrow("pair_used");
});
test("quotas, expiry, cancellation and phone signatures fail closed", async () => {
  const f = await fixture();
  for (let i = 0; i < 8; i++) { const who = await identity(); await f.request("announce", { connector: who.device, envelope: await f.envelope(who) }); }
  await expect(f.request("announce", { connector: f.connector.device, envelope: await f.envelope() })).rejects.toThrow("quota_exceeded");
  const poll = { endpoint: f.phone.device.id, expires: f.now() + 60000 };
  await expect(f.request("poll", { ...poll, signature: await signature(f.connector.signing, "boot-poll", poll) })).rejects.toThrow("invalid_envelope");
  expect(f.store.get<{ selected?: string }>("boot:route")?.selected).toBeUndefined();
  await f.request("cancel", { signature: await signature(f.phone.signing, "boot-cancel", { pair_id: f.setup.pair_id }) });
  await expect(f.request("announce", { connector: f.connector.device, envelope: await f.envelope() })).rejects.toThrow("pair_used");
  expect(f.store.scan("boot:candidate:", 10)).toHaveLength(0);
  const g = await fixture(); g.advance(600000);
  await expect(g.request("announce", { connector: g.connector.device, envelope: await g.envelope() })).rejects.toThrow("pair_expired");
});

test("maximum boot poll fits the app bound and a full candidate pool returns JSON quota refusal", async () => {
  const f = await fixture();
  for (let i = 0; i < 8; i++) {
    const who = await identity();
    await f.request("announce", { connector: who.device, envelope: await f.envelope(who, f.phone, 65536) });
  }
  const transport = new MailboxTransport(f.store, {
    accept: () => { throw Error("no_socket"); }, sockets: () => [],
    alarm: async () => {}, sendWake: async () => true,
  }, env);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  const post = (operation: string, body: unknown) => transport.fetch(new Request(`https://mailbox.example/e2e/v1?binding=${f.setup.binding}`, {
    method: "POST", body: canonical({ extension: "boot_pairing_v1", operation, body }),
  }));
  try {
    const poll = { endpoint: f.phone.device.id, expires: f.now() + 60000 };
    const response = await post("poll", { ...poll, signature: await signature(f.phone.signing, "boot-poll", poll) });
    expect(response.status).toBe(200);
    expect(response.headers.get("content-type")).toContain("application/json");
    const state = await response.json() as { type: string; candidates: unknown[]; receipt: unknown };
    expect(state).toMatchObject({ type: "boot_state", receipt: null });
    expect(state.candidates).toHaveLength(8);
    // A maximum receipt can coexist with all eight retained candidates.
    expect(C({ ...state, receipt: await f.envelope(f.connector, f.phone, 65536) }).length).toBeLessThanOrEqual(1500000);
    const refused = await post("announce", { connector: f.connector.device, envelope: await f.envelope(), candidate_token: f.candidateToken });
    expect(refused.status).toBe(429);
    expect(refused.headers.get("content-type")).toContain("application/json");
    expect(refused.headers.get("cache-control")).toBe("no-store");
    expect(await refused.json()).toEqual({ error: "quota_exceeded" });
    expect(log).toHaveBeenCalledWith(JSON.stringify({ code: "boot_pairing_mailbox_failed", errorType: "MailboxError", errorCode: "quota_exceeded" }));
    expect(JSON.stringify(log.mock.calls)).not.toContain(f.candidateToken);
  } finally { log.mockRestore(); }
});

test("phone rejection frees full candidate slots and blocks the rejected packet", async () => {
  const f = await fixture();
  const junk = [];
  for (let i = 0; i < 8; i++) {
    const who = await identity(), candidate = { connector: who.device, envelope: await f.envelope(who) };
    await f.request("announce", candidate); junk.push(candidate);
  }
  const rejected = { candidate_hash: await digest(C(junk[0])) };
  const proof = { ...rejected, signature: await signature(f.phone.signing, "boot-reject", rejected) };
  await f.request("reject", proof);
  await f.request("reject", proof);
  await expect(f.request("announce", junk[0])).rejects.toThrow("candidate_rejected");
  await f.request("announce", { connector: f.connector.device, envelope: await f.envelope() });
  expect(f.store.scan("boot:candidate:", 9)).toHaveLength(8);
  expect(f.store.get<{ selected?: string }>("boot:route")?.selected).toBeUndefined();
});

test("public binding knowledge cannot upload candidates or reject another phone's packet", async () => {
  const f = await fixture(), candidate = { connector: f.connector.device, envelope: await f.envelope() };
  for (const token of [undefined, randomHex(32)]) {
    await expect(f.box.request({ extension: "boot_pairing_v1", operation: "announce", body: {
      ...candidate, ...(token ? { candidate_token: token } : {}),
    } }, "https://mailbox.example", async () => null)).rejects.toThrow(token ? "unauthenticated" : "invalid_shape");
  }
  expect(f.store.scan("boot:candidate:", 9)).toHaveLength(0);
  await f.request("announce", candidate);
  const reject = { candidate_hash: await digest(C(candidate)) };
  await expect(f.request("reject", { ...reject, signature: await signature(f.connector.signing, "boot-reject", reject) })).rejects.toThrow("invalid_envelope");
  expect(f.store.scan("boot:candidate:", 9)).toHaveLength(1);
  const poll = { endpoint: f.phone.device.id, expires: f.now() + 60000 };
  const state = await f.request("poll", { ...poll, signature: await signature(f.phone.signing, "boot-poll", poll) });
  expect(state).toMatchObject({ candidates: [candidate] });
  expect(JSON.stringify(state)).not.toContain(f.candidateToken);
});

test.each(["signature", "quota", "selected"])("rejection %s failures log fixed codes and preserve the candidate", async kind => {
  const f = await fixture(), candidate = { connector: f.connector.device, envelope: await f.envelope() };
  await f.request("announce", candidate);
  const body = { candidate_hash: await digest(C(candidate)) };
  if (kind === "quota") for (let i = 0; i < 64; i++) f.store.put(`boot:rejected:${i.toString(16).padStart(64, "0")}`, true, f.setup.expires);
  if (kind === "selected") {
    const selection = { connector: f.connector.device, transcript_hash: randomHex(32), envelope: await f.envelope(f.phone, f.connector) };
    await f.request("select", { ...selection, signature: await signature(f.phone.signing, "boot-select", selection) });
  }
  const signatureValue = await signature(kind === "signature" ? f.connector.signing : f.phone.signing, "boot-reject", body);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    const transport = new MailboxTransport(f.store, {
      accept: () => { throw Error("no_socket"); }, sockets: () => [],
      alarm: async () => {}, sendWake: async () => true,
    }, env);
    const response = await transport.fetch(new Request(`https://mailbox.example/e2e/v1?binding=${f.setup.binding}`, {
      method: "POST", body: canonical({ extension: "boot_pairing_v1", operation: "reject", body: { ...body, signature: signatureValue } }),
    }));
    const errorCode = kind === "quota" ? "quota_exceeded" : kind === "selected" ? "pair_used" : "invalid_envelope";
    expect(response.status).toBe(kind === "quota" ? 429 : 400);
    expect(await response.json()).toEqual({ error: errorCode });
    expect(log).toHaveBeenCalledWith(JSON.stringify({ code: "boot_pairing_mailbox_failed", errorType: "MailboxError", errorCode }));
    expect(log.mock.calls.flat().join("\n")).not.toContain(f.candidateToken);
    expect(f.store.scan("boot:candidate:", 9).map(r => r.value)).toEqual([candidate]);
  } finally { log.mockRestore(); }
});

test('boot HTTP failures emit stable, content-free events', async () => {
  const f = await fixture();
  const log = vi.spyOn(console, 'log').mockImplementation(() => {});
  try {
    const transport = new MailboxTransport(f.store, {
      accept: () => { throw Error('no_socket'); }, sockets: () => [],
      alarm: async () => {}, sendWake: async () => true,
    }, env);
    const response = await transport.fetch(new Request(`https://mailbox.example/e2e/v1?binding=${f.setup.binding}`, {
      method: 'POST', body: canonical({ extension: 'boot_pairing_v1', operation: 'reserve', body: { setup: null, setup_signature: 'invalid', secret: 'private-canary-not-for-logs' } }),
    }));
    expect(response.status).toBe(400);
    expect(log).toHaveBeenCalledWith(JSON.stringify({ code: 'boot_pairing_mailbox_failed', errorType: 'MailboxError', errorCode: 'invalid_shape' }));
    expect(log.mock.calls.flat().join('\n')).not.toContain('private-canary-not-for-logs');
  } finally { log.mockRestore(); }
});


test('selected connector cannot substitute another owner or first phone at genesis', async () => {
  const f = await fixture();
  await f.request('announce', { connector: f.connector.device, envelope: await f.envelope() });
  const select = { connector: f.connector.device, transcript_hash: randomHex(32), envelope: await f.envelope(f.phone, f.connector) };
  const selection = { ...select, signature: await signature(f.phone.signing, 'boot-select', select) };
  await f.request('select', selection);
  const provider = new DeviceKeyAuthProvider(f.store, f.now), mailbox = new Mailbox(f.store, f.now);
  const challenge = await provider.challenge('https://mailbox.example', f.setup.binding, f.connector.device.id);
  const session = await mailbox.authenticate({ type: 'auth', provider: 'device-key', challenge, token: null,
    signature: await signature(f.connector.signing, 'transport-auth', challenge) }, randomHex(16), 'https://mailbox.example', provider);
  const thief = await identity();
  const body = { v: 1 as const, binding: f.setup.binding, epoch: 1, previous: '00'.repeat(32), owner_key: thief.device.sign_key, connector: f.connector.device, devices: [f.phone.device] };
  await expect(mailbox.register(session.id, { body, signer: 'owner', signature: await signature(thief.signing, 'device-list', { body, signer: 'owner' }) })).rejects.toThrow('untrusted_signer');
  const validBody = { ...body, owner_key: f.setup.owner_key };
  await mailbox.register(session.id, { body: validBody, signer: 'owner', signature: await signature(f.owner.signing, 'device-list', { body: validBody, signer: 'owner' }) });
  const receipt = await f.envelope();
  await f.request('select', selection);
  f.advance(1200001);
  for (const key of f.store.expired(f.now(), 100)) f.store.delete(key);
  expect(f.store.get('boot:route')).toBeDefined();
  await f.request('result', { envelope: receipt });
  const poll = { endpoint: f.phone.device.id, expires: f.now() + 60000 };
  const recovered = await f.request('poll', { ...poll, signature: await signature(f.phone.signing, 'boot-poll', poll) });
  expect(recovered).toMatchObject({ receipt });
});


test("a saved route cannot be used before its charge commits; exact reserve retries finish admission", async () => {
  const f = await fixture();
  // Model a new route whose charge RPC failed after the route was persisted.
  const route = f.store.get<Record<string, unknown>>("boot:route")!;
  f.store.put("boot:route", { ...route, admitted: false });
  await expect(f.request("announce", { connector: f.connector.device, envelope: await f.envelope() })).rejects.toThrow("temporarily_unavailable");
  let commits = 0;
  await expect(f.box.request({ extension: "boot_pairing_v1", operation: "reserve", body: f.reservation }, "https://mailbox.example", async () => ({ account: "account-1", candidateHash: route.candidate_hash as string,
    commit: async () => { commits++; throw Error("charge_unavailable"); } }))).rejects.toThrow("charge_unavailable");
  expect(f.store.get<{ admitted: boolean }>("boot:route")?.admitted).toBe(false);
  await f.box.request({ extension: "boot_pairing_v1", operation: "reserve", body: f.reservation }, "https://mailbox.example", async () => ({ account: "account-1", candidateHash: route.candidate_hash as string,
    commit: async () => { expect(f.store.get("boot:route")).toBeDefined(); commits++; } }));
  expect(commits).toBe(2);
  expect(f.store.get<{ admitted: boolean }>("boot:route")?.admitted).toBe(true);
  await expect(f.request("announce", { connector: f.connector.device, envelope: await f.envelope() })).resolves.toEqual({ type: "announced" });
});


test.each([false, true])("selection provisions the exact account/Guest registry shape (guest=%s)", async guest => {
  const f = await fixture(guest);
  await f.request("announce", { connector: f.connector.device, envelope: await f.envelope() });
  const body = { connector: f.connector.device, transcript_hash: randomHex(32), envelope: await f.envelope(f.phone, f.connector) };
  const selection = { ...body, signature: await signature(f.phone.signing, "boot-select", body) };
  const provision = vi.spyOn(Mailbox.prototype, "provision");
  try {
    await expect(f.request("select", selection)).resolves.toEqual({ type: "selected" });
    const expected = { binding: f.setup.binding, connector: f.connector.device, expires: f.setup.expires, ...guest ? {} : { accountId: "account-1" } };
    expect(provision).toHaveBeenCalledExactlyOnceWith(expected, 30 * 60_000);
    expect(f.store.get("registry")).toEqual({ provisional: expected });
    expect(Object.hasOwn(provision.mock.calls[0]![0], "accountId")).toBe(!guest);
    await expect(f.request("select", selection)).resolves.toEqual({ type: "selected" });
    expect(provision).toHaveBeenCalledTimes(1);
  } finally { provision.mockRestore(); }
});
