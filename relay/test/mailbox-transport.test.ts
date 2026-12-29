// SPDX-License-Identifier: MIT
import { setCloudMode } from "./cloud-mode-fixture";
import { env, SELF, runInDurableObject, evictDurableObject, reset } from "cloudflare:test";
import { afterAll, describe, expect, it, vi } from "vitest";
import * as contentCrypto from "../src/crypto";
import * as preview from "../src/notification-preview";
import * as classifier from "../src/notify-classifier";
import { PairingMailbox } from "../src/mailbox/pairing";
import { MailboxTransport } from "../src/mailbox/transport";
import { Mailbox } from "../src/mailbox/mailbox";
import { SqlMailboxStorage } from "../src/mailbox/storage";
import { C, canonical, decode, digest, randomHex, type AuthChallenge, type Envelope } from "../src/mailbox/wire";
import { fixture, identity, signature, type Identity } from "./mailbox-fixture";
import { enrollGateway, SocketDriver } from "./helpers";
import { fixtureRpcOutcome } from "./stock-fixture";
import { FcmClient, wakeCollapseKey } from "../src/fcm";
import { serviceAccountJson, testFid } from "./fcm-test-helpers";
import { SupabaseAuthProvider, DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { paidCloudGrant, signCloudGrant } from "./cloud-grant-fixture";
import { encode64 } from "../src/grants/service-grant";
import grantVector from "../../test/fixtures/cloud_grant_v1.json";
async function hosted(mode: "off" | "on" = "off", admin = false, extraMembers = 0) {
  const f = await fixture(), stub = env.GATEWAY_RELAY.getByName(f.binding);
  for (let i = 0; i < extraMembers; i++) f.list.body.devices.push((await identity()).device);
  if (extraMembers) {
    f.list.body.devices.sort((a, b) => a.id.localeCompare(b.id));
    f.list.signature = await signature(f.owner.signing, "device-list", { body: f.list.body, signer: "owner" });
  }
  if (admin) { f.a.device.admin = true; f.list.signature = await signature(f.owner.signing, "device-list", { body: f.list.body, signer: "owner" }); }
  await stub.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  await setCloudMode(stub, mode);
  async function connect(who: Identity = f.connector, publishRefusal?: string) {
    const headers = new Headers({ upgrade: "websocket" });
    if (publishRefusal !== undefined) headers.set("Unbound-Publish-Refusal", publishRefusal);
    const response = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${who.device.id}`, { headers });
    expect(response.status).toBe(101); response.webSocket!.accept();
    const socket = new SocketDriver(response.webSocket!), first = await socket.next() as { type: string; body: AuthChallenge };
    expect(first.type).toBe("challenge");
    socket.socket.send(canonical({ type: "auth", provider: "device-key", challenge: first.body, token: null, signature: await signature(who.signing, "transport-auth", first.body) }));
    const auth = await socket.next() as { type: string; session: string; expires: number };
    expect(auth.type).toBe("authenticated"); return { socket, session: auth.session, auth };
  }
  const boot = await connect(f.connector, "1");
  expect(boot.auth).toEqual({ type: "authenticated", session: boot.session, expires: expect.any(Number) });
  boot.socket.socket.send(canonical({ type: "register", list: f.list }));
  await boot.socket.closed();
  return { ...f, stub, connect };
}

async function hostedBootstrap() {
  const f = await hosted("off", true), issued = Date.now();
  const source = await f.envelope(f.connector, 1, "silent");
  const unsigned = { header: { ...source.header, time: issued, recipients: [{ id: f.a.device.id, key_id: f.a.device.key_id }] },
    wraps: [{ id: f.a.device.id, enc: randomHex(32), ct: randomHex(48) }], ciphertext: source.ciphertext };
  const envelope = { ...unsigned, signature: await signature(f.connector.signing, "envelope", unsigned) };
  return { ...f, issued,
    async route() {
      const pair = randomHex(16);
      await runInDurableObject(f.stub, async (_instance, state) => {
        const storage = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
        await new PairingMailbox(storage).publish({ type: "pair", pair_id: pair, envelope }, f.binding, f.connector.device.id, f.list, true);
      });
      return pair;
    },
    upgrade(pair: string) {
      // Vary endpoints so an invitation holder cannot evade a route-wide cap.
      return f.stub.fetch(new Request(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${randomHex(16)}&pair_id=${pair}`, { headers: { upgrade: "websocket" } }));
    },
  };
}

async function publishHostedSeal(socket: SocketDriver, envelope: Envelope) {
  const wire = canonical({ type: "publish", envelope });
  const hash = await digest(C(envelope));
  socket.socket.send(wire);
  const stored = await socket.next() as Awaited<ReturnType<Mailbox["publish"]>>;
  expect(stored).toEqual({ type: "stored", id: envelope.header.id, hash, expires: expect.any(Number) });
  return { wire, hash, stored };
}

async function expiredHostedPublication(offer: string | undefined) {
  const f = await hosted();
  const envelope = await f.envelope(f.connector, 1, "silent");
  const { sender, id, epoch, seq } = envelope.header;
  const { socket } = await f.connect(f.connector, offer);
  const publication = await publishHostedSeal(socket, envelope).finally(async () => {
    socket.close();
    await socket.closed();
  });
  await runInDurableObject(f.stub, (_instance, state) => {
    const storage = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
    const receipt = `receipt:${sender}:${id}`;
    const stream = `stream:${String(epoch).padStart(16, "0")}:${sender}`;
    expect(storage.get(receipt)).toMatchObject({ hash: publication.hash, expires: publication.stored.expires });
    expect(storage.get(stream)).toBe(seq);
    new Mailbox(storage, () => publication.stored.expires + 1).sweep();
    expect(storage.get(receipt)).toBeUndefined();
    expect(storage.get(stream)).toBe(seq);
  });
  return { f, id, wire: publication.wire, hash: publication.hash };
}

describe("hosted publish refusal compatibility", () => {
  // The Worker test runtime shares its bindings across cases in this file.
  // Release this suite's state before the existing ingress capacity cases.
  afterAll(() => reset());

  it("attributes a post-expiry publish refusal to the submitted seal", async () => {
    const { f, id, wire, hash } = await expiredHostedPublication("1");
    const { socket } = await f.connect(f.connector, "1");
    try {
      // The setup accepts a legacy authenticated frame so the refusal is tested on older relays.
      socket.socket.send(wire);
      expect(await socket.next()).toEqual({ type: "publish_refused", code: "idempotency_conflict", id, hash });
    } finally {
      socket.close();
      await socket.closed();
    }
  });

  it("acknowledges the supported publish refusal offer after authentication", async () => {
    const f = await hosted();
    const { socket, session, auth } = await f.connect(f.connector, "1");
    try {
      expect(auth).toEqual({ type: "authenticated", session, expires: expect.any(Number), publish_refusal: 1 });
    } finally {
      socket.close();
      await socket.closed();
    }
  });

  it("returns the exact live receipt for a negotiated publish replay", async () => {
    const f = await hosted();
    const envelope = await f.envelope(f.connector, 1, "silent");
    const { socket } = await f.connect(f.connector, "1");
    try {
      const { wire, stored } = await publishHostedSeal(socket, envelope);
      socket.socket.send(wire);
      expect(await socket.next()).toEqual(stored);
    } finally {
      socket.close();
      await socket.closed();
    }
  });

  it.each([
    { offer: "2", label: "an unsupported offer" },
    { offer: undefined, label: "no offer" },
  ])("keeps legacy authentication and post-expiry publish errors with $label", async ({ offer }) => {
    const { f, wire } = await expiredHostedPublication(offer);
    const { socket, session, auth } = await f.connect(f.connector, offer);
    try {
      expect(auth).toEqual({ type: "authenticated", session, expires: expect.any(Number) });
      socket.socket.send(wire);
      expect(await socket.next()).toEqual({ type: "error", code: "idempotency_conflict" });
    } finally {
      socket.close();
      await socket.closed();
    }
  });

  it("keeps a retained receipt identity mismatch on the legacy error frame", async () => {
    const f = await hosted();
    const envelope = await f.envelope(f.connector, 1, "silent");
    const other = await f.envelope(f.connector, 1, "silent");
    const unsigned = { header: { ...other.header, id: envelope.header.id }, wraps: other.wraps, ciphertext: other.ciphertext };
    const mismatch = { ...unsigned, signature: await signature(f.connector.signing, "envelope", unsigned) };
    const { socket } = await f.connect(f.connector, "1");
    try {
      const { hash } = await publishHostedSeal(socket, envelope);
      expect(await digest(C(mismatch))).not.toBe(hash);
      socket.socket.send(canonical({ type: "publish", envelope: mismatch }));
      expect(await socket.next()).toEqual({ type: "error", code: "idempotency_conflict" });
    } finally {
      socket.close();
      await socket.closed();
    }
  });

  it("retains publish refusal through hibernation and negotiates again after session expiry", async () => {
    const { f, id: expiredId } = await expiredHostedPublication("1");
    const envelope = await f.envelope(f.connector, 1, "silent");
    const { id } = envelope.header;
    expect(id).not.toBe(expiredId);
    const canonicalEnvelope = canonical(envelope);
    const hash = await digest(C(envelope));
    const wire = canonical({ type: "publish", envelope });
    const refused = { type: "publish_refused", code: "idempotency_conflict", id, hash };
    const { socket, session, auth } = await f.connect(f.connector, "1");
    try {
      expect(auth).toMatchObject({ publish_refusal: 1 });
      await evictDurableObject(f.stub, { webSockets: "hibernate" });
      await setCloudMode(f.stub, "off");
      const digests = vi.spyOn(crypto.subtle, "digest");
      const logs = vi.spyOn(console, "log").mockImplementation(() => {});
      try {
        socket.socket.send(wire);
        expect(await socket.next()).toEqual(refused);
        const envelopeDigests = digests.mock.calls.filter(([algorithm, bytes]) =>
          algorithm === "SHA-256" && bytes instanceof Uint8Array && new TextDecoder().decode(bytes) === canonicalEnvelope);
        expect(envelopeDigests).toHaveLength(1);
        expect(logs.mock.calls).toContainEqual([JSON.stringify({
          code: "cloud.mailbox.failed", errorType: "MailboxError", errorCode: "idempotency_conflict",
        })]);
      } finally {
        logs.mockRestore();
        digests.mockRestore();
      }
      await runInDurableObject(f.stub, (_instance, state) => {
        const storage = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
        new Mailbox(storage, () => auth.expires + 1).sweep();
        expect(storage.get(`session:${session}`)).toBeUndefined();
      });
      socket.socket.send(wire);
      expect(await socket.next()).toEqual({ type: "error", code: "unauthenticated" });
      expect(await socket.closed()).toEqual({ code: 4401, reason: "unauthenticated" });
    } finally {
      socket.close();
      await socket.closed();
    }

    for (const offer of [undefined, "1"]) {
      const reconnect = await f.connect(f.connector, offer);
      try {
        expect(reconnect.session).not.toBe(session);
        expect(reconnect.auth).toEqual({ type: "authenticated", session: reconnect.session,
          expires: expect.any(Number), ...(offer === "1" ? { publish_refusal: 1 } : {}) });
        reconnect.socket.socket.send(wire);
        expect(await reconnect.socket.next()).toEqual(offer === "1" ? refused : { type: "error", code: "idempotency_conflict" });
      } finally {
        reconnect.socket.close();
        await reconnect.socket.closed();
      }
    }
  });

  it("keeps other publish failures, blob conflicts and live frames on their existing wire after opt-in", async () => {
    const f = await hosted();
    const envelope = await f.envelope(f.connector, 2, "silent");
    const publish = { type: "publish", envelope };
    const reserve = { type: "blob_reserve", file_id: randomHex(16), chunks: 1,
      recipients: f.list.body.devices.map(device => device.id) };
    const { socket } = await f.connect(f.connector, "1");
    try {
      socket.socket.send(canonical({ ...publish, envelope: { ...envelope, signature: "00".repeat(64) } }));
      expect(await socket.next()).toEqual({ type: "error", code: "invalid_envelope" });
      socket.socket.send(canonical(publish));
      expect(await socket.next()).toEqual({ type: "error", code: "sequence_gap" });
      socket.socket.send(canonical(reserve));
      expect(await socket.next()).toEqual({ type: "blob_reserved" });
      socket.socket.send(canonical({ ...reserve, chunks: 2 }));
      expect(await socket.next()).toEqual({ type: "error", code: "idempotency_conflict" });
      socket.socket.send(canonical({ type: "live_open", extension: "desktop_stream_v1" }));
      expect(await socket.next()).toEqual({ type: "live_ready", extension: "desktop_stream_v1" });
      socket.socket.send(canonical(publish));
      expect(await socket.next()).toEqual({ type: "error", code: "downgrade_refused" });
    } finally {
      socket.close();
      await socket.closed();
    }
  });

  it("ignores a publish refusal offer on a bootstrap upgrade", async () => {
    const f = await hostedBootstrap();
    const pair = await f.route();
    const response = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${randomHex(16)}&pair_id=${pair}`, {
      headers: { upgrade: "websocket", "Unbound-Publish-Refusal": "1" },
    });
    expect(response.status).toBe(101);
    response.webSocket!.accept();
    const socket = new SocketDriver(response.webSocket!);
    try {
      socket.socket.send(canonical({ type: "publish", envelope: await f.envelope(f.connector, 1, "silent") }));
      expect(await socket.next()).toEqual({ type: "error", code: "forbidden" });
      expect(await socket.closed()).toEqual({ code: 4401, reason: "unauthenticated" });
    } finally {
      socket.close();
      await socket.closed();
    }
  });

  it("keeps a deletion-only reconnect on legacy authentication despite a fresh offer", async () => {
    const f = await hosted();
    const body = { binding: f.binding, epoch: 1, list_hash: await digest(C(f.list)), time: Date.now(), nonce: randomHex(16) };
    const wire = canonical({ type: "binding_delete", body, signature: await signature(f.owner.signing, "binding-delete", body) });
    const { socket, auth } = await f.connect(f.a, "1");
    try {
      expect(auth).toMatchObject({ publish_refusal: 1 });
      socket.socket.send(wire);
      expect(await socket.next()).toEqual({ type: "binding_delete_ok" });
    } finally {
      socket.close();
      await socket.closed();
    }
    const retry = await f.connect(f.a, "1");
    try {
      expect(retry.auth).toEqual({ type: "authenticated", session: retry.session, expires: expect.any(Number) });
      retry.socket.socket.send(wire);
      expect(await retry.socket.next()).toEqual({ type: "binding_delete_ok" });
    } finally {
      retry.socket.close();
      await retry.socket.closed();
    }
  });

  it("keeps an invalid signature at a fenced sequence on the bare invalid_envelope frame", async () => {
    const { f } = await expiredHostedPublication("1");
    const envelope = await f.envelope(f.connector, 1, "silent");
    const { socket, auth } = await f.connect(f.connector, "1");
    try {
      expect(auth).toMatchObject({ publish_refusal: 1 });
      socket.socket.send(canonical({ type: "publish", envelope: { ...envelope, signature: "00".repeat(64) } }));
      expect(await socket.next()).toEqual({ type: "error", code: "invalid_envelope" });
      const { id } = envelope.header;
      const hash = await digest(C(envelope));
      socket.socket.send(canonical({ type: "publish", envelope }));
      expect(await socket.next()).toEqual({ type: "publish_refused", code: "idempotency_conflict", id, hash });
    } finally {
      socket.close();
      await socket.closed();
    }
  });

});

describe("mailbox Worker boundary", () => {
  it("bounds unproved member sockets across restore and preserves same-endpoint reconnects", async () => {
    const f = await hosted(), sockets: SocketDriver[] = [];
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      const authenticated = await f.connect(); sockets.push(authenticated.socket);
      for (let i = 0; i < 64; i++) {
        const response = await f.stub.fetch(new Request(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${f.connector.device.id}`, { headers: { upgrade: "websocket" } }));
        expect(response.status).toBe(101); response.webSocket!.accept();
        const socket = new SocketDriver(response.webSocket!); sockets.push(socket);
        expect(await socket.next()).toMatchObject({ type: "challenge" });
      }
      await runInDurableObject(f.stub, (instance, state) => {
        Reflect.set(Reflect.get(instance, "mailboxPersonalityValue"), "mailboxTransport", null);
        const open = state.getWebSockets().filter(s => s.readyState === WebSocket.OPEN);
        expect(open).toHaveLength(3);
        expect(open.filter(s => (s.deserializeAttachment() as { session: string | null }).session)).toHaveLength(1);
      });
      for (const who of [f.a, f.connector]) sockets.push((await f.connect(who)).socket);
      authenticated.socket.socket.send(canonical({ type: "lists", after_epoch: 0, limit: 1 }));
      expect(await authenticated.socket.next()).not.toMatchObject({ type: "error" });
      expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
        expect.objectContaining({ code: "mailbox.auth.pending_retired", reason: "endpoint_socket_limit" }));
    } finally {
      logs.mockRestore();
      for (const socket of sockets) { socket.close(); await socket.closed(); }
    }
  });
  it("caps binding-wide unproved sockets and reclaims them for reconnects at the shared ceiling", async () => {
    const f = await hosted("off", false, 8), sockets: SocketDriver[] = [];
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    async function pending(endpoint: string) {
      const response = await f.stub.fetch(new Request(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${endpoint}`, { headers: { upgrade: "websocket" } }));
      if (response.webSocket) {
        response.webSocket.accept(); const socket = new SocketDriver(response.webSocket); sockets.push(socket);
        expect(await socket.next()).toMatchObject({ type: "challenge" });
      }
      return response;
    }
    try {
      for (const device of [f.connector.device, ...f.list.body.devices]) for (let i = 0; i < 2; i++) expect((await pending(device.id)).status).toBe(101);
      await runInDurableObject(f.stub, (instance, state) => {
        Reflect.set(Reflect.get(instance, "mailboxPersonalityValue"), "mailboxTransport", null);
        expect(state.getWebSockets().filter(s => s.readyState === WebSocket.OPEN)).toHaveLength(16);
      });
      // Pending sockets must yield at the total ceiling even when the next
      // real endpoint has not already spent its own pending allowance.
      for (let i = 0; i < 64; i++) sockets.push((await f.connect()).socket);
      expect((await pending(f.a.device.id)).status).toBe(429);
      await runInDurableObject(f.stub, (_instance, state) => {
        const open = state.getWebSockets().filter(s => s.readyState === WebSocket.OPEN);
        expect(open).toHaveLength(64);
        expect(open.every(s => Boolean((s.deserializeAttachment() as { session: string | null }).session))).toBe(true);
      });
      for (const reason of ["binding_socket_limit", "reconnect_capacity"]) expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
        expect.objectContaining({ code: "mailbox.auth.pending_retired", reason }));
    } finally {
      logs.mockRestore(); for (const socket of sockets) { socket.close(); await socket.closed(); }
    }
  }, 30_000);
  it("admits only two of 64 bootstrap attempts for one route and leaves members and connector room", async () => {
    const f = await hostedBootstrap(), pair = await f.route(), sockets: SocketDriver[] = [];
    const statuses: number[] = [], logs = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      for (let i = 0; i < 64; i++) {
        const response = await f.upgrade(pair);
        statuses.push(response.status);
        if (response.webSocket) { response.webSocket.accept(); sockets.push(new SocketDriver(response.webSocket)); }
        else expect(await response.json()).toEqual({ error: "quota_exceeded" });
      }
      await runInDurableObject(f.stub, async (instance, state) => {
        // Admission must derive counts from durable socket attachments after restore.
        Reflect.set(Reflect.get(instance, "mailboxPersonalityValue"), "mailboxTransport", null);
        const clock = vi.spyOn(Date, "now").mockReturnValue(f.issued + 61000);
        try { await instance.alarm(); } finally { clock.mockRestore(); }
        expect(state.getWebSockets().filter(socket => socket.readyState === WebSocket.OPEN)).toHaveLength(2);
      });
      expect(statuses.filter(status => status === 101)).toHaveLength(2);
      expect(statuses.filter(status => status === 429)).toHaveLength(62);
      expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual({
        code: "cloud.mailbox_pair_socket.blocked", errorType: "MailboxError", errorCode: "quota_exceeded", reason: "pair_socket_limit",
      });
      const restored = await f.upgrade(pair);
      if (restored.webSocket) { restored.webSocket.accept(); sockets.push(new SocketDriver(restored.webSocket)); }
      expect(restored.status).toBe(429);
      for (const who of [f.a, f.connector]) sockets.push((await f.connect(who)).socket);
      const disconnected = sockets.shift()!;
      disconnected.close(); await disconnected.closed();
      const reconnect = await f.upgrade(pair);
      expect(reconnect.status).toBe(101); reconnect.webSocket!.accept(); sockets.push(new SocketDriver(reconnect.webSocket!));
    } finally {
      logs.mockRestore();
      for (const socket of sockets) { socket.close(); await socket.closed(); }
    }
  });
  it("caps all bootstrap sockets at 16 even when old routes retire before their next alarm", async () => {
    const f = await hostedBootstrap(), sockets: SocketDriver[] = [], routes: string[] = [];
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      for (let i = 0; i < 8; i++) {
        const pair = await f.route(); routes.push(pair);
        for (let overlap = 0; overlap < 2; overlap++) {
          const response = await f.upgrade(pair);
          expect(response.status).toBe(101); response.webSocket!.accept(); sockets.push(new SocketDriver(response.webSocket!));
        }
      }
      // A retired route's sockets still consume the global share until cleanup.
      // The replacement route has no sockets, isolating this from the per-route cap.
      await runInDurableObject(f.stub, (instance, state) => {
        const storage = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
        storage.delete(`pair:${routes[0]}`);
        Reflect.set(Reflect.get(instance, "mailboxPersonalityValue"), "mailboxTransport", null);
      });
      const replacement = await f.route(), refused = await f.upgrade(replacement);
      if (refused.webSocket) { refused.webSocket.accept(); sockets.push(new SocketDriver(refused.webSocket)); }
      expect(refused.status).toBe(429);
      expect(await refused.json()).toEqual({ error: "quota_exceeded" });
      expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual({
        code: "cloud.mailbox_pair_socket.blocked", errorType: "MailboxError", errorCode: "quota_exceeded", reason: "bootstrap_socket_limit",
      });
      for (const who of [f.a, f.connector]) sockets.push((await f.connect(who)).socket);
      const retired = sockets.slice(0, 2);
      await runInDurableObject(f.stub, instance => instance.alarm());
      for (const socket of retired) expect(await socket.closed()).toEqual({ code: 4401, reason: "unauthenticated" });
      sockets.splice(0, 2);
      const admitted = await f.upgrade(replacement);
      expect(admitted.status).toBe(101); admitted.webSocket!.accept(); sockets.push(new SocketDriver(admitted.webSocket!));
    } finally {
      logs.mockRestore();
      for (const socket of sockets) { socket.close(); await socket.closed(); }
    }
  });
  it("alarms keep bootstrap sockets for the pair lifetime and retire absent or expired routes", async () => {
    const f = await fixture(), storage = new MemoryMailboxStorage(), joined = await identity();
    f.a.device.admin = true;
    const pairId = randomHex(16), issued = Date.now(), source = await f.envelope(f.connector, 1, "silent");
    const unsigned = { header: { ...source.header, time: issued, recipients: [{ id: f.a.device.id, key_id: f.a.device.key_id }] },
      wraps: [{ id: f.a.device.id, enc: randomHex(32), ct: randomHex(48) }], ciphertext: source.ciphertext };
    await new PairingMailbox(storage).publish({ type: "pair", pair_id: pairId, envelope: { ...unsigned, signature: await signature(f.connector.signing, "envelope", unsigned) } }, f.binding, f.connector.device.id, f.list, true);
    const attachment = { role: "mailbox", connection: randomHex(16), session: null, pair: { binding: f.binding, endpoint: joined.device.id, id: pairId } };
    const close = vi.fn(), socket = { deserializeAttachment: () => attachment, close } as unknown as WebSocket;
    const transport = new MailboxTransport(storage, { accept() {}, sockets: () => [socket], alarm: async () => {}, sendWake: async () => true }, env);
    const clock = vi.spyOn(Date, "now"), logs = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      clock.mockReturnValue(issued + 61000);
      await transport.alarm(); expect(close).not.toHaveBeenCalled();
      const route = storage.get(`pair:${pairId}`);
      // A removed route cannot keep its bootstrap socket alive.
      storage.delete(`pair:${pairId}`);
      await transport.alarm(); expect(close).toHaveBeenCalledWith(4401, "unauthenticated");
      close.mockClear(); storage.put(`pair:${pairId}`, route);
      attachment.pair.binding = "gw-another-binding";
      await transport.alarm(); expect(close).toHaveBeenCalledWith(4401, "unauthenticated");
      attachment.pair.binding = f.binding; close.mockClear();
      clock.mockReturnValue(issued + 600000);
      await transport.alarm(); expect(close).toHaveBeenCalledWith(4401, "unauthenticated");
      expect(JSON.stringify(logs.mock.calls)).toContain("cloud.mailbox_pair_socket.blocked");
    } finally { clock.mockRestore(); logs.mockRestore(); }
  });
  it("routes private offers and joining bootstrap packets without granting app authority", async () => {
    const f = await hosted("off", true), connector = await f.connect(), admin = await f.connect(f.a);
    const joined = await identity(), pairId = randomHex(16);
    const logs = vi.spyOn(console, "log");
    async function packet(from: Identity, to: Identity): Promise<Envelope> {
      const raw = await f.envelope(from, 1, "silent");
      const unsigned = { header: { ...raw.header, recipients: [{ id: to.device.id, key_id: to.device.key_id }] }, wraps: [{ id: to.device.id, enc: randomHex(32), ct: randomHex(48) }], ciphertext: raw.ciphertext };
      return { ...unsigned, signature: await signature(from.signing, "envelope", unsigned) };
    }
    let bootstrap: SocketDriver | undefined;
    try {
      const offer = { type: "pair", pair_id: pairId, envelope: await packet(f.connector, f.a) };
      connector.socket.socket.send(canonical(offer));
      expect(await admin.socket.next()).toEqual(offer);
      const response = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${joined.device.id}&pair_id=${pairId}`, { headers: { upgrade: "websocket" } });
      expect(response.status).toBe(101); response.webSocket!.accept(); bootstrap = new SocketDriver(response.webSocket!);
      const hello = { type: "pair", pair_id: pairId, envelope: await packet(joined, f.connector) };
      bootstrap.socket.send(canonical(hello)); expect(await connector.socket.next()).toEqual(hello);
      const challenge = { type: "pair", pair_id: pairId, envelope: await packet(f.connector, joined) };
      connector.socket.socket.send(canonical(challenge)); expect(await bootstrap.next()).toEqual(challenge);
      bootstrap.socket.send(canonical({ type: "fetch", epoch: 1, sender: f.connector.device.id, after: 0, limit: 1 }));
      expect(await bootstrap.next()).toEqual({ type: "error", code: "forbidden" });
      expect(JSON.stringify(logs.mock.calls)).toContain("mailbox_pair_forwarded");
      expect(JSON.stringify(logs.mock.calls)).not.toContain(offer.envelope.ciphertext);
    } finally { logs.mockRestore(); bootstrap?.close(); admin.socket.close(); connector.socket.close(); }
  });
  it("uses the authenticated device's signed grant for Paid retention and falls back on expiry", async () => {
    const f = await hosted("on"), peer = await f.connect(f.a), grant = paidCloudGrant();
    grant.device_key = encode64(Uint8Array.from(f.a.device.sign_key.match(/../g)!, byte => parseInt(byte, 16)));
    await runInDurableObject(f.stub, instance => {
      const environment = Reflect.get(instance, "env") as Env;
      Reflect.set(environment, "CLOUD_GRANT_PUBLIC_KEYS", JSON.stringify({ "test-v1": grantVector.publicKey }));
      Reflect.set(environment, "UNBOUND_SUPABASE_SECRET_KEY", "synthetic-authority");
    });
    const fetcher = vi.spyOn(globalThis, "fetch").mockImplementation(async () => Response.json([{ revoked: false,
      cloud_members: { id: grant.member_id, family_id: grant.family_id, revoked: false,
        cloud_subscriptions: { id: grant.family_id, grant_version: grant.grant_version, plan: grant.plan, paid_until: grant.paid_until, revoked_at: 0 } } }]));
    const logs = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      const before = Date.now();
      peer.socket.socket.send(canonical({ type: "publish", envelope: await f.envelope(f.a, 1, "silent"), service_grant: await signCloudGrant(grant) }));
      const stored = await peer.socket.next() as { type: string; expires: number };
      expect(stored.type).toBe("stored"); expect(stored.expires).toBeGreaterThanOrEqual(before + 365 * 86400000);
      grant.exp = Math.floor(Date.now() / 1000) - 1;
      peer.socket.socket.send(canonical({ type: "publish", envelope: await f.envelope(f.a, 2, "silent"), service_grant: await signCloudGrant(grant) }));
      const free = await peer.socket.next() as { type: string; expires: number };
      expect(free.type).toBe("stored"); expect(free.expires).toBeLessThanOrEqual(Date.now() + 7 * 86400000);
      expect(JSON.stringify(logs.mock.calls)).toContain("cloud.grant.expired");
    } finally { fetcher.mockRestore(); logs.mockRestore(); peer.socket.close(); await peer.socket.closed(); }
  });
  it("keeps A and the shared connector route alive after B leaves before its reply", async () => {
    const f = await hosted(), connector = await f.connect(), a = await f.connect(f.a), b = await f.connect(f.b);
    const sockets = [connector.socket, a.socket, b.socket];
    const log = vi.spyOn(console, "log");
    const packet = (from: Identity, to: Identity) => canonical({ header: { v: 1, extension: "desktop_stream_v1", binding: f.binding, epoch: 1, list_hash: "00".repeat(32), sender: from.device.id, recipient: to.device.id }, enc: "00".repeat(32), ciphertext: "42".repeat(16), signature: "00".repeat(64) });
    try {
      for (const socket of sockets) {
        socket.socket.send(canonical({ type: "live_open", extension: "desktop_stream_v1" }));
        expect(await socket.next()).toEqual({ type: "live_ready", extension: "desktop_stream_v1" });
      }
      const request = packet(f.b, f.connector);
      b.socket.socket.send(canonical({ type: "live_send", recipient: f.connector.device.id, packet: request }));
      expect(await b.socket.next()).toEqual({ type: "live_sent" });
      b.socket.close(); await b.socket.closed();
      connector.socket.socket.send(canonical({ type: "live_pull" }));
      expect(await connector.socket.next()).toEqual({ type: "live_packet", packet: request });
      connector.socket.socket.send(canonical({ type: "live_send", recipient: f.b.device.id, packet: packet(f.connector, f.b) }));
      expect(await connector.socket.next()).toEqual({ type: "error", code: "live_offline" });
      expect(log).toHaveBeenCalledWith(JSON.stringify({ code: "desktop_live_io_blocked", errorType: "LivePeerOfflineError", errorCode: "live_offline" }));
      for (let i = 0; i < 2; i++) {
        const reply = packet(f.connector, f.a);
        connector.socket.socket.send(canonical({ type: "live_send", recipient: f.a.device.id, packet: reply }));
        expect(await connector.socket.next()).toEqual({ type: "live_sent" });
        a.socket.socket.send(canonical({ type: "live_pull" }));
        expect(await a.socket.next()).toEqual({ type: "live_packet", packet: reply });
        const next = packet(f.a, f.connector);
        a.socket.socket.send(canonical({ type: "live_send", recipient: f.connector.device.id, packet: next }));
        expect(await a.socket.next()).toEqual({ type: "live_sent" });
        connector.socket.socket.send(canonical({ type: "live_pull" }));
        expect(await connector.socket.next()).toEqual({ type: "live_packet", packet: next });
      }
      // Invalid packets must still retire the sender, even after a recoverable reply failure.
      connector.socket.socket.send(canonical({ type: "live_send", recipient: f.b.device.id, packet: "{}" }));
      expect(await connector.socket.next()).toEqual({ type: "error", code: "limit_exceeded" });
      expect(log).toHaveBeenCalledWith(JSON.stringify({ code: "desktop_live_io_blocked", errorType: "Error", errorCode: "live_io_rejected" }));
      connector.socket.socket.send(canonical({ type: "live_pull" }));
      expect(await connector.socket.next()).toEqual({ type: "error", code: "unauthenticated" });
      await connector.socket.closed();
    } finally {
      log.mockRestore();
      for (const socket of sockets) { socket.close(); await socket.closed(); }
    }
  });
  it("uses the real DO without content keys, decryption, previews or classification", async () => {
    const f = await hosted();
    await runInDurableObject(f.stub, async (instance, state) => {
      const encrypt = vi.spyOn(contentCrypto, "encryptContent"), decrypt = vi.spyOn(contentCrypto, "decryptContent");
      const previews = vi.spyOn(preview, "notificationPreview"), classify = vi.spyOn(classifier, "classifyOutboundNotification");
      try {
        const currentEnv = Reflect.get(instance, "env") as Env;
        Reflect.set(instance, "env", { ...currentEnv, RELAY_DATA_KEYS: undefined, RELAY_PREVIEW_KEYS: undefined, SUPABASE_URL: undefined, SUPABASE_PUBLISHABLE_KEY: undefined });
        const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work)), box = new Mailbox(store);
        const provider = new DeviceKeyAuthProvider(store), challenge = await provider.challenge("https://relay.test", f.binding, f.connector.device.id);
        const s = await box.authenticate({ type: "auth", provider: "device-key", challenge, token: null, signature: await signature(f.connector.signing, "transport-auth", challenge) }, randomHex(16), "https://relay.test", provider);
        await box.publish(s.id, await f.envelope());
        expect((await instance.fetch(new Request("https://relay.test/relay/media", { method: "POST", body: "plain" }))).status).toBe(409);
        await expect(instance.issuePreviewCredential({ accountId: crypto.randomUUID(), accountGeneration: crypto.randomUUID(), gatewayId: f.binding, gatewayGeneration: crypto.randomUUID(), deviceId: crypto.randomUUID() })).rejects.toThrow("downgrade_refused");
        expect(encrypt).not.toHaveBeenCalled(); expect(decrypt).not.toHaveBeenCalled(); expect(previews).not.toHaveBeenCalled(); expect(classify).not.toHaveBeenCalled();
        expect(state.storage.sql.exec("SELECT name FROM sqlite_master WHERE name IN ('messages','relay_conversations','app_events')").toArray()).toEqual([]);
      } finally { vi.restoreAllMocks(); }
    });
    for (const path of ["actions", `devices/${crypto.randomUUID()}/preview-credential`, `devices/${crypto.randomUUID()}/notification-preview`, "media"]) {
      const r = await SELF.fetch(`https://relay.test/v1/relay/gateways/${f.binding}/${path}`, { method: "POST", body: JSON.stringify({ text: "plain" }) });
      expect(r.status).toBe(409); expect(await r.json()).toEqual({ error: "downgrade_refused" });
    }
  });
  it("keeps sealed socket delivery and HTTPS blob proofs on the same session", async () => {
    const f = await hosted(), connector = await f.connect(), a = await f.connect(f.a), envelope = await f.envelope();
    connector.socket.socket.send(canonical({ type: "publish", envelope }));
    expect(await connector.socket.next()).toMatchObject({ type: "stored", hash: await digest(C(envelope)) });
    a.socket.socket.send(canonical({ type: "fetch", epoch: 1, sender: f.connector.device.id, after: 0, limit: 10 }));
    expect(await a.socket.next()).toEqual({ type: "batch", envelopes: [envelope], more: false });
    const file = randomHex(16), bytes = new Uint8Array(65552).fill(21);
    connector.socket.socket.send(canonical({ type: "blob_reserve", file_id: file, chunks: 1, recipients: f.list.body.devices.map(d => d.id) }));
    expect(await connector.socket.next()).toEqual({ type: "blob_reserved" });
    async function blob(method: "PUT" | "GET", session: string, who: Identity) {
      const body = { v: 1, session, origin: "https://relay.test", binding: f.binding, endpoint: who.device.id, epoch: 1, method, file_id: file, index: 0, digest: method === "PUT" ? await digest(bytes) : "00".repeat(32), nonce: randomHex(32), expires: Date.now() + 50000 };
      const encoded = btoa(String.fromCharCode(...C({ body, signature: await signature(who.signing, "blob-auth", body) }))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
      return SELF.fetch(`https://relay.test/e2e/v1/blobs/${f.binding}/${file}/0`, { method, headers: { authorization: `UnboundBlob ${encoded}` }, ...(method === "PUT" ? { body: bytes } : {}) });
    }
    expect((await blob("PUT", connector.session, f.connector)).status).toBe(201);
    const got = await blob("GET", a.session, f.a); expect(got.status).toBe(200); expect(new Uint8Array(await got.arrayBuffer())).toEqual(bytes);
    connector.socket.close(); await connector.socket.closed();
    expect((await blob("PUT", connector.session, f.connector)).status).toBe(401);
    a.socket.close(); await a.socket.closed();
  });
  it("pins both modes and refuses to convert a legacy gateway", async () => {
    const f = await hosted();
    expect(await fixtureRpcOutcome(f.stub.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 }))).toMatchObject({ error: { message: "downgrade_refused" } });
    const legacy = await enrollGateway();
    expect(await fixtureRpcOutcome(legacy.stub.initializeMailbox({ binding: legacy.gatewayId, connector: f.connector.device, expires: Date.now() + 600000 }))).toMatchObject({ error: { message: "downgrade_refused" } });
    const r = await SELF.fetch(`https://relay.test/e2e/v1?binding=${legacy.gatewayId}&endpoint=${f.a.device.id}`, { headers: { upgrade: "websocket" } });
    expect(r.status).toBe(409); expect(await legacy.stub.getBindingMode()).toBe("legacy");
  });
  it("uses the complete store contract after a SQL adapter is reopened", async () => {
    const f = await fixture(), stub = env.GATEWAY_RELAY.getByName(f.binding);
    await runInDurableObject(stub, (_instance, state) => {
      const open = () => new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      const s = open(); s.put("x:a", { number: 1 }, 10); s.put("x:b", { number: 2 }, 20);
      expect(() => s.transaction(() => { s.delete("x:a"); s.put("x:c", 3); throw Error("rollback"); })).toThrow("rollback");
      const again = open(); expect(again.scan("x:", 1)).toEqual([{ key: "x:a", value: { number: 1 } }]);
      expect(again.scan("x:", 10, "x:a")).toEqual([{ key: "x:b", value: { number: 2 } }]);
      expect(again.expired(10, 1)).toEqual(["x:a"]); expect(again.get("x:c")).toBeUndefined();
    });
  });
});
it.each([false, 503, true])("requires a live account and a device proof for hosted Supabase auth (%s)", async live => {
  const f = await fixture(), store = new MemoryMailboxStorage(), sockets: WebSocket[] = [];
  const accountId = "11111111-1111-4111-8111-111111111111";
  const transport = new MailboxTransport(store, {
    accept(socket) { socket.accept(); sockets.push(socket); }, sockets: () => sockets,
    async alarm() {}, async sendWake() { return true; },
  }, { ...env, UNBOUND_SUPABASE_SECRET_KEY: "synthetic-authority-key" });
  transport.box.provision({ binding: f.binding, connector: f.connector.device, accountId, expires: Date.now() + 600000 });
  const syntheticSession = crypto.randomUUID();
  const bearer = `synthetic-jwt-sentinel.${btoa(JSON.stringify({ sub: accountId, session_id: syntheticSession }))}.fixture`;
  const auth = vi.spyOn(globalThis, "fetch").mockImplementation(async input => String(input).endsWith("/auth/v1/user")
    ? Response.json({ id: accountId }) : live === 503 ? new Response(null, { status: 503 }) : Response.json(live));
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  let peer: SocketDriver | undefined;
  try {
    const response = await transport.fetch(new Request(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${f.connector.device.id}`, { headers: { upgrade: "websocket" } }));
    expect(response.status).toBe(101); response.webSocket!.accept(); peer = new SocketDriver(response.webSocket!);
    const { body: challenge } = await peer.next() as { body: AuthChallenge };
    await transport.message(sockets[0]!, canonical({ type: "auth", provider: "supabase", challenge,
      token: bearer, signature: await signature(f.connector.signing, "transport-auth", challenge) }));
    if (live === true) expect(await peer.next()).toMatchObject({ type: "authenticated" });
    else {
      expect(await peer.closed()).toMatchObject({ code: 4401, reason: live === false ? "account_rejected" : "temporarily_unavailable" });
      expect(store.scan("session:", 65)).toHaveLength(0);
      expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
        expect.objectContaining({ code: "mailbox.auth.rejected", stage: "proof", reason: live === false ? "account_rejected" : "temporarily_unavailable" }));
    }
    expect(JSON.stringify(logs.mock.calls)).not.toContain("synthetic-jwt-sentinel");
  } finally { auth.mockRestore(); logs.mockRestore(); peer?.close(); }
});
it("adds account entitlement and a device signature for the Supabase provider", async () => {
  const f = await fixture(), s = new MemoryMailboxStorage();
  new Mailbox(s).provision({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000, accountId: "account-a" });
  const admission = vi.fn(async () => true), provider = new SupabaseAuthProvider(s, admission);
  const c = await provider.challenge("https://relay.test", f.binding, f.connector.device.id);
  const frame = { type: "auth" as const, provider: "supabase" as const, challenge: c, token: "synthetic-local-token", signature: await signature(f.connector.signing, "transport-auth", c) };
  expect((await provider.verify(frame, Date.now())).subject).toBe("account-a");
  expect(admission).toHaveBeenCalledWith(frame.token, f.binding, "account-a");
  const c2 = await provider.challenge("https://relay.test", f.binding, f.connector.device.id);
  await expect(provider.verify({ ...frame, challenge: c2 }, Date.now())).rejects.toThrow("invalid_envelope");
});
it("rejects duplicate keys, alternate encodings, excess depth and unknown headers", () => {
  for (const text of ['{"a":1,"a":1}', '{"a":1.0}', '{"a":1} ', '['.repeat(33) + '0' + ']'.repeat(33)]) expect(() => decode(new TextEncoder().encode(text))).toThrow();
});
it("sends only the E2E wake fields with a metadata collapse key and one-day TTL", async () => {
  const requests: Request[] = [];
  const client = new FcmClient({ credentialRevision: "1", serviceAccountJson: await serviceAccountJson(), fetcher: async (input, init) => {
    const r = new Request(input, init); requests.push(r);
    return r.url.includes("oauth2") ? Response.json({ access_token: "local-test", expires_in: 3600 }) : Response.json({ name: "accepted" });
  } });
  const payload = { v: 1 as const, binding: "gw-test", device: randomHex(16), epoch: 1, cursor: 4 };
  expect(await client.sendMailbox(testFid, payload, "answer")).toMatchObject({ outcome: "success" });
  const wire = await requests[1]!.json() as { message: { data: unknown; android: { ttl: string; collapse_key: string } } };
  expect(wire.message.data).toEqual({ v: "1", binding: payload.binding, device: payload.device, epoch: "1", cursor: "4" });
  expect(wire.message.android.ttl).toBe("86400s"); expect(wire.message.android.collapse_key).toBe(await wakeCollapseKey(payload, "final"));
});

it("sends the same content-free E2E wake through APNs", async () => {
  const { ApnsClient } = await import("../src/apns");
  const target = { token: "aa".repeat(32), environment: "sandbox" as const, topic: "net.unboundchat.app" };
  const payload = { v: 1 as const, binding: "gw-test", device: randomHex(16), epoch: 1, cursor: 2 };
  let sent: unknown;
  const client = new ApnsClient({ environment: target.environment, topic: target.topic, configurationHash: "11".repeat(32), isCurrent: () => true,
    issue: async () => ({ token: "head.claims.signature", issuedAt: Date.now(), reuseUntil: Date.now() + 10000, configurationHash: "11".repeat(32) }),
    fetcher: async (_input, init) => { sent = JSON.parse(String(init?.body)); return new Response(null, { status: 200 }); } });
  expect(await client.sendMailbox(target, payload, "attention", { expiresAt: Date.now() + 60000, requestId: crypto.randomUUID() })).toMatchObject({ outcome: "success" });
  expect(sent).toEqual({ aps: { alert: { title: "UnboundChat" }, sound: "default", "content-available": 1 }, ...payload });
  await client.join();
});

it("rate limits mailbox ingress before gateway storage", async () => {
  const { createRelayWorker } = await import("../src/index");
  const { deriveAbuseBucketNames, selectAbuseBucketKeys } = await import("../src/crypto");
  const { PRE_AUTH_RATE_LIMIT, PRE_AUTH_RATE_WINDOW_MS } = await import("../src/limits");
  const ip = "198.51.100.231", names = await deriveAbuseBucketNames(selectAbuseBucketKeys(env), "app_auth", ip);
  for (const name of names) await runInDurableObject(env.ABUSE_GUARD.getByName(name), async instance => {
    for (let i = 0; i < PRE_AUTH_RATE_LIMIT; i++) await instance.consume({ limit: PRE_AUTH_RATE_LIMIT, windowMs: PRE_AUTH_RATE_WINDOW_MS });
  });
  const gateway = vi.spyOn(env.GATEWAY_RELAY, "getByName");
  try {
    const response = await createRelayWorker().fetch(new Request(`https://relay.test/e2e/v1?binding=gw-blocked&endpoint=${randomHex(16)}`, { headers: { upgrade: "websocket", "cf-connecting-ip": ip } }), env);
    expect(response.status).toBe(429); expect(gateway).not.toHaveBeenCalled();
  } finally { gateway.mockRestore(); }
});

// Attachments are the only per-socket durable state; recreate the transport to
// exercise hibernation without retaining an in-memory subscription registry.
async function wakeFixture() {
  const f = await fixture(), storage = new MemoryMailboxStorage();
  const sockets: WebSocket[] = [], events: string[] = [];
  const host = { accept() {}, sockets: () => sockets, async alarm() {}, async sendWake() { return true; } };
  let transport = new MailboxTransport(storage, host, env);
  transport.box.provision({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  async function connect(who = f.connector) {
    const provider = new DeviceKeyAuthProvider(storage), challenge = await provider.challenge("https://relay.test", f.binding, who.device.id);
    const connection = randomHex(16);
    const session = await transport.box.authenticate({ type: "auth", provider: "device-key", challenge, token: null, signature: await signature(who.signing, "transport-auth", challenge) }, connection, "https://relay.test", provider);
    let attachment: any = { role: "mailbox", connection, origin: "https://relay.test", challenge, session: session.id };
    const frames: any[] = [];
    const socket = { readyState: WebSocket.OPEN, deserializeAttachment: () => structuredClone(attachment),
      serializeAttachment(value: any) { expect(C(value).length).toBeLessThanOrEqual(2048); attachment = structuredClone(value); },
      send(value: string) { frames.push(decode(new TextEncoder().encode(value))); events.push(frames.at(-1).type); },
      close() { this.readyState = WebSocket.CLOSED; },
    };
    sockets.push(socket as unknown as WebSocket);
    return { socket: socket as unknown as WebSocket, frames, session,
      change(value: any) { attachment = { ...attachment, ...value }; } };
  }
  const boot = await connect(); await transport.box.register(boot.session.id, f.list); sockets.length = 0;
  const send = (peer: Awaited<ReturnType<typeof connect>>, value: any) => transport.message(peer.socket, canonical(value));
  return { ...f, storage, connect, send, events, get transport() { return transport; }, restore() { transport = new MailboxTransport(storage, host, env); } };
}
const wakeSubscribe = { extension: "mailbox_wake_v1", type: "wake_subscribe" };

it("pins exact sorted UCJ-1 wake frames", () => {
  expect(canonical(wakeSubscribe)).toBe('{"extension":"mailbox_wake_v1","type":"wake_subscribe"}');
  expect(canonical({ type: "wake_ready", extension: "mailbox_wake_v1" })).toBe('{"extension":"mailbox_wake_v1","type":"wake_ready"}');
  expect(canonical({ type: "wake", sender: "aa".repeat(16), extension: "mailbox_wake_v1" })).toBe('{"extension":"mailbox_wake_v1","sender":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","type":"wake"}');
});

it.each(["app", "live", "stale", "expired", "unauthenticated", "non_connector", "wrong_connection", "wrong_origin"])("refuses %s wake subscription", async kind => {
  const f = await wakeFixture(), peer = await f.connect(kind === "app" ? f.a : f.connector);
  if (kind === "live") peer.change({ live: true });
  if (kind === "unauthenticated") peer.change({ session: null });
  if (kind === "expired") f.storage.put(`session:${peer.session.id}`, { ...peer.session, expires: Date.now() - 1 });
  if (kind === "stale") f.storage.put(`session:${peer.session.id}`, { ...peer.session, listHash: "00".repeat(32) });
  if (kind === "non_connector") f.storage.put(`session:${peer.session.id}`, { ...peer.session, endpoint: f.b.device.id });
  if (kind === "wrong_connection") peer.change({ connection: randomHex(16) });
  if (kind === "wrong_origin") peer.change({ origin: "https://other.test" });
  const log = vi.spyOn(console, "log");
  try {
    await f.send(peer, wakeSubscribe);
    expect(peer.frames).toEqual([{ type: "error", code: "forbidden" }]);
    expect(log.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
      expect.objectContaining({
        code: "cloud.mailbox.failed",
        errorType: "MailboxError",
        errorCode: "forbidden",
      }),
    );
  } finally { log.mockRestore(); }
});

it("wakes only subscribed current connectors after stored, survives restore, and ignores retries", async () => {
  const f = await wakeFixture(), one = await f.connect(), two = await f.connect(), old = await f.connect(), app = await f.connect(f.a);
  await f.send(one, wakeSubscribe); await f.send(two, wakeSubscribe);
  expect(one.frames).toEqual([{ extension: "mailbox_wake_v1", type: "wake_ready" }]);
  one.frames.length = two.frames.length = 0; f.events.length = 0; f.restore();
  const envelope = await f.envelope(f.a, 1, "silent");
  await f.send(app, { type: "publish", envelope });
  expect(app.frames[0]).toMatchObject({ type: "stored" });
  expect(f.events).toEqual(["stored", "wake", "wake"]);
  const expected = { extension: "mailbox_wake_v1", sender: f.a.device.id, type: "wake" };
  expect(one.frames).toEqual([expected]); expect(two.frames).toEqual([expected]); expect(old.frames).toEqual([]);
  await f.send(app, { type: "publish", envelope });
  expect(app.frames).toHaveLength(2); expect(one.frames).toHaveLength(1);
  // Revalidation at send time excludes expired, mismatched and newly-live peers.
  two.change({ origin: "https://other.test" }); one.change({ live: true });
  await f.send(app, { type: "publish", envelope: await f.envelope(f.a, 2, "attention") });
  expect(one.frames).toHaveLength(1); expect(two.frames).toHaveLength(1);
});

it("isolates each wake send failure from stored and other subscribed sessions", async () => {
  const f = await wakeFixture(), broken = await f.connect(), good = await f.connect(), app = await f.connect(f.a);
  await f.send(broken, wakeSubscribe); await f.send(good, wakeSubscribe);
  broken.socket.send = () => { throw Error("synthetic_send_failure"); };
  const log = vi.spyOn(console, "log");
  try {
    await f.send(app, { type: "publish", envelope: await f.envelope(f.a, 1, "silent") });
    expect(app.frames.map(frame => frame.type)).toEqual(["stored"]);
    expect(good.frames.map(frame => frame.type)).toEqual(["wake_ready", "wake"]);
    expect(JSON.stringify(log.mock.calls)).toContain("mailbox_wake_send_failed");
  } finally { log.mockRestore(); }
});
