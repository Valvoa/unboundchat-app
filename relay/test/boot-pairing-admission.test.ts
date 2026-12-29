// SPDX-License-Identifier: MIT
import { setCloudMode } from "./cloud-mode-fixture";
import { env, SELF, evictDurableObject, runDurableObjectAlarm, runInDurableObject } from "cloudflare:test";
import { beforeEach, expect, test, vi, type TestContext } from "vitest";
import { SqlMailboxStorage } from "../src/mailbox/storage";
import { C, digest, canonical, randomHex, type AuthChallenge, type Envelope } from "../src/mailbox/wire";
import { identity, signature, type Identity } from "./mailbox-fixture";
import { enrollGateway, SocketDriver } from "./helpers";
import { fixtureRpcOutcome } from "./stock-fixture";
import { captureRelayClockOwner, pinRelayClock, withRelayClock } from "./relay-clock";

const sourceSessions = new Map<string, { account: string; entitled: boolean; live: boolean | number }>();
const registeredRoots = new Map<string, { endpoint: string; source: string }>();
let loseRootReply = false;

beforeEach(() => {
  sourceSessions.clear(); registeredRoots.clear(); loseRootReply = false;
  const fetch = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const url = new URL(String(input));
    expect(url.origin).toBe("https://supabase.invalid");
    const claims = new Headers(init?.headers).get("authorization")?.split(".")[1];
    const session = claims ? sourceSessions.get(JSON.parse(atob(claims)).session_id) : undefined;
    switch (url.pathname) {
      case "/auth/v1/user": return session?.entitled ? Response.json({ id: session.account }) : new Response(null, { status: 401 });
      case "/rest/v1/rpc/is_own_auth_session_live":
        return typeof session?.live === "number" ? new Response(null, { status: session.live }) : Response.json(session?.live === true);
      case "/rest/v1/rpc/register_mailbox_account_admission": {
        const claim = JSON.parse(String(init?.body));
        if (sourceSessions.get(claim.p_session)?.live !== true) return Response.json(false);
        const previous = registeredRoots.get(claim.p_binding);
        const root = { endpoint: claim.p_endpoint, source: claim.p_session };
        if (previous) expect(root).toEqual(previous);
        registeredRoots.set(claim.p_binding, root);
        if (loseRootReply) { loseRootReply = false; return new Response(null, { status: 503 }); }
        return Response.json(true);
      }
      case "/rest/v1/rpc/check_mailbox_auth_admission": {
        const { p_binding, p_endpoints, p_session } = JSON.parse(String(init?.body));
        const root = registeredRoots.get(p_binding);
        const valid = (!p_session || sourceSessions.get(p_session)?.live === true) &&
          p_endpoints.every((endpoint: string) => root?.endpoint === endpoint && sourceSessions.get(root.source)?.live === true);
        return Response.json(valid);
      }
      default: throw new Error("Unexpected synthetic boot authority operation");
    }
  });
  return () => { fetch.mockRestore(); };
});

async function boot(requestedBinding?: string, fixtureAccount = crypto.randomUUID(), cloudMode: "off" | "on" = "off",
  provider = "hetzner", signal?: AbortSignal) {
  const operationId = randomHex(16);
  const binding = requestedBinding ?? `gw-byoc-${operationId}`;
  const phone = await identity(), connector = await identity(), owner = await identity();
  phone.device.admin = true;
  const now = Date.now();
  const setup = { extension: "boot_pairing_v1", mode: "e2e_v1", url: "wss://relay.test/e2e/v1", operation_id: operationId, binding, pair_id: randomHex(16), issued: now, expires: now + 600000, owner_key: owner.device.sign_key, device: phone.device, device_nonce: randomHex(32), provider };
  const stub = env.GATEWAY_RELAY.getByName(binding);
  await setCloudMode(stub, cloudMode);
  const reservation = { setup, setup_signature: await signature(phone.signing, "boot-setup", setup) };
  let candidateToken: string | undefined;
  const sessionIds = new Map<string, string>();
  async function post(operation: string, body: unknown, admitted = true, directoryFault?: "unavailable" | "legacy-race", autoGrant = true, accountId = fixtureAccount, session: boolean | number = true): Promise<{ status: number; body: unknown; logs: string }> {
    signal?.throwIfAborted();
    if (operation === "reserve" && autoGrant && body && typeof body === "object" && !("grant" in body)) {
      const issued = await post("grant", body, admitted, undefined, true, accountId, session);
      signal?.throwIfAborted();
      if (issued.status !== 200) return issued;
      candidateToken = (issued.body as { candidate_token: string }).candidate_token;
      body = { ...body, grant: (issued.body as { grant: string }).grant };
    }
    if (operation === "announce" && candidateToken) body = { ...(body as object), candidate_token: candidateToken };
    const response = await runInDurableObject(stub, async (instance, state) => {
      signal?.throwIfAborted();
      const instanceEnv = Reflect.get(instance, "env") as Env;
      const directory = instanceEnv.GATEWAY_DIRECTORY.getByName(binding);
      const get = directoryFault ? vi.spyOn(instanceEnv.GATEWAY_DIRECTORY, "getByName").mockReturnValue(directory) : undefined;
      const pin = directoryFault ? vi.spyOn(directory, "pinMailboxMode").mockImplementation(async () => {
        if (directoryFault === "unavailable") throw Error("private-directory-detail");
        state.storage.sql.exec("CREATE TABLE gateway_meta (singleton INTEGER PRIMARY KEY)");
        return true;
      }) : undefined;
      instanceEnv.UNBOUND_SUPABASE_SECRET_KEY = "synthetic-boot-authority";
      const source = sessionIds.get(accountId) ?? crypto.randomUUID();
      sessionIds.set(accountId, source);
      sourceSessions.set(source, { account: accountId, entitled: admitted, live: session });
      const bearer = `synthetic.${btoa(JSON.stringify({ sub: accountId, session_id: source }))}.fixture`;
      const log = vi.spyOn(console, "log").mockImplementation(() => {});
      try {
        const response = await instance.fetch(new Request(`https://relay.test/e2e/v1?binding=${binding}`, {
          method: "POST", headers: { authorization: `Bearer ${bearer}` },
          body: canonical({ extension: "boot_pairing_v1", operation, body }),
        }));
        return { status: response.status, body: await response.json(), logs: log.mock.calls.flat().join("\n") };
      } finally { log.mockRestore(); pin?.mockRestore(); get?.mockRestore(); }
    });
    // A reserve already handed to the DO can commit while the case is ending.
    if (signal?.aborted && operation === "reserve" && response.status === 200) {
      await stub.deleteMailbox();
      signal.throwIfAborted();
    }
    return response;
  }
  async function envelope(from = connector, to = phone): Promise<Envelope> {
    const unsigned = { header: { v: 1 as const, mode: "e2e_v1" as const, binding, epoch: 1, sender: from.device.id, seq: 1, id: randomHex(16), time: now, notify_class: "silent" as const, bucket: 1024, nonce: randomHex(12), recipients: [{ id: to.device.id, key_id: to.device.key_id }] }, wraps: [{ id: to.device.id, enc: randomHex(32), ct: randomHex(48) }], ciphertext: randomHex(1040) };
    return { ...unsigned, signature: await signature(from.signing, "envelope", unsigned) };
  }
  async function connect(who: Identity) {
    await runInDurableObject(stub, instance => {
      (Reflect.get(instance, "env") as Env).UNBOUND_SUPABASE_SECRET_KEY = "synthetic-boot-authority";
    });
    const response = await SELF.fetch(`https://relay.test/e2e/v1?binding=${binding}&endpoint=${who.device.id}`, { headers: { upgrade: "websocket" } });
    expect(response.status).toBe(101); response.webSocket!.accept();
    const socket = new SocketDriver(response.webSocket!);
    const challenge = await socket.next() as { type: string; body: AuthChallenge };
    socket.socket.send(canonical({ type: "auth", provider: "device-key", challenge: challenge.body, token: null, signature: await signature(who.signing, "transport-auth", challenge.body) }));
    expect(await socket.next()).toMatchObject({ type: "authenticated" });
    return socket;
  }
  async function select() {
    expect((await post("reserve", reservation)).status).toBe(200);
    expect((await post("announce", { connector: connector.device, envelope: await envelope() })).status).toBe(200);
    const body = { connector: connector.device, transcript_hash: randomHex(32), envelope: await envelope(phone, connector) };
    expect((await post("select", { ...body, signature: await signature(phone.signing, "boot-select", body) })).status).toBe(200);
  }
  return { stub, setup, reservation, phone, connector, owner, post, envelope, connect, select };
}

test.each([false, 503])("boot admission distinguishes a revoked session from a verification outage (%s)", async session => {
  const f = await boot();
  const response = await f.post("grant", f.reservation, true, undefined, true, undefined, session);
  expect(response).toMatchObject({ status: session === false ? 401 : 503,
    body: { error: session === false ? "unauthenticated" : "temporarily_unavailable" } });
  expect(response.logs).toContain('"stage":"session"');
  expect(response.logs).toContain('"code":"boot_pairing_mailbox_failed"');
  expect(await f.stub.getBindingMode()).toBe("legacy");
});

test("an account and self-signed setup alone cannot permanently pin an unused ID", async () => {
  const f = await boot();
  const response = await f.post("reserve", f.reservation, true, undefined, false);
  expect(response.status).toBe(401);
  expect(response.logs).toContain('"code":"boot_pairing_mailbox_failed"');
  expect(await f.stub.getBindingMode()).toBe("legacy");
  expect(await env.GATEWAY_DIRECTORY.getByName(f.setup.binding).getBindingMode(f.setup.binding)).toBe("legacy");
});

test("grant issuance is separate from permanent pins and cannot allocate a chosen manual ID", async () => {
  const f = await boot(), issued = await f.post("grant", f.reservation);
  expect(issued).toMatchObject({ status: 200, body: { type: "boot_grant" } });
  expect(await f.stub.getBindingMode()).toBe("legacy");
  expect(await env.GATEWAY_DIRECTORY.getByName(f.setup.binding).getBindingMode(f.setup.binding)).toBe("legacy");
  const manual = await boot(`gw-${randomHex(16)}`);
  const denied = await manual.post("grant", manual.reservation);
  expect(denied).toMatchObject({ status: 401, body: { error: "unauthenticated" } });
  expect(denied.logs).toContain('"code":"boot_pairing_mailbox_failed"');
  expect(await manual.stub.getBindingMode()).toBe("legacy");
});

test("a grant cannot cross accounts, bindings or signed setups", async () => {
  const f = await boot(), issued = await f.post("grant", f.reservation);
  const grant = (issued.body as { grant: string }).grant;
  for (const kind of ["account", "binding", "setup", "forged"]) {
    const target = kind === "binding" ? await boot() : f;
    const setup = kind === "setup" ? { ...target.setup, owner_key: randomHex(32) } : target.setup;
    const denied = await target.post("reserve", {
      setup, setup_signature: await signature(target.phone.signing, "boot-setup", setup),
      grant: kind === "forged" ? randomHex(32) : grant,
    }, true, undefined, false, kind === "account" ? "22222222-2222-4222-8222-222222222222" : undefined);
    expect(denied).toMatchObject({ status: 401, body: { error: "unauthenticated" } });
    expect(denied.logs).toContain('"code":"boot_pairing_mailbox_failed"');
    expect(denied.logs).not.toContain(grant);
    expect(await target.stub.getBindingMode()).toBe("legacy");
    expect(await env.GATEWAY_DIRECTORY.getByName(setup.binding).getBindingMode(setup.binding)).toBe("legacy");
  }
});

test("the Free binding cap rejects allocations before any permanent pin", async () => {
  const account = crypto.randomUUID();
  for (let i = 0; i < 1; i++) {
    const f = await boot(undefined, account, "on");
    expect((await f.post("reserve", f.reservation)).status).toBe(200);
  }
  const f = await boot(undefined, account, "on"), denied = await f.post("reserve", f.reservation);
  expect(denied).toMatchObject({ status: 429, body: { error: "cloud_binding_quota_exceeded" } });
  expect(denied.logs).toContain('"code":"boot_pairing_mailbox_failed"');
  expect(await f.stub.getBindingMode()).toBe("legacy");
  expect(await env.GATEWAY_DIRECTORY.getByName(f.setup.binding).getBindingMode(f.setup.binding)).toBe("legacy");
});

test("fresh boot reserve pins both modes and reaches owner genesis over the public socket", async () => {
  const f = await boot();
  const reserved = await f.post("reserve", f.reservation);
  expect(reserved).toMatchObject({ status: 200, body: { type: "reserved" } });
  expect(reserved.logs).toContain('"code":"boot_pairing_mailbox_ok"');
  expect(reserved.logs).toContain('"code":"boot_pairing_admission_ok"');
  expect(await f.stub.getBindingMode()).toBe("e2e_v1");
  expect(await env.GATEWAY_DIRECTORY.getByName(f.setup.binding).getBindingMode(f.setup.binding)).toBe("e2e_v1");
  await evictDurableObject(f.stub);
  await f.select();
  const socket = await f.connect(f.connector);
  const body = { v: 1, binding: f.setup.binding, epoch: 1, previous: "00".repeat(32), owner_key: f.setup.owner_key, connector: f.connector.device, devices: [f.phone.device] };
  socket.socket.send(canonical({ type: "register", list: { body, signer: "owner", signature: await signature(f.owner.signing, "device-list", { body, signer: "owner" }) } }));
  await socket.closed();
  const connector = await f.connect(f.connector), phone = await f.connect(f.phone);
  try {
    const envelope = await f.envelope();
    connector.socket.send(canonical({ type: "publish", envelope }));
    expect(await connector.next()).toMatchObject({ type: "stored" });
    phone.socket.send(canonical({ type: "fetch", epoch: 1, sender: f.connector.device.id, after: 0, limit: 10 }));
    expect(await phone.next()).toMatchObject({ type: "batch", envelopes: [envelope] });
  } finally {
    connector.close(); phone.close(); await connector.closed(); await phone.closed();
  }
  expect((await SELF.fetch(`https://relay.test/v1/relay/gateways/${f.setup.binding}/actions`, { method: "POST", body: "{}" })).status).toBe(409);
});

test("completed boot pairing admits the pinned phone; rejected proofs log the exact safe reason", async () => {
  const f = await boot();
  await f.select();
  const registration = await f.connect(f.connector);
  const body = { v: 1, binding: f.setup.binding, epoch: 1, previous: "00".repeat(32), owner_key: f.setup.owner_key, connector: f.connector.device, devices: [f.phone.device] };
  const list = { body, signer: "owner", signature: await signature(f.owner.signing, "device-list", { body, signer: "owner" }) };
  registration.socket.send(canonical({ type: "register", list }));
  await registration.closed();
  expect((await f.post("result", { envelope: await f.envelope() })).status).toBe(200);
  await evictDurableObject(f.stub);
  const phone = await f.connect(f.phone);
  phone.close(); await phone.closed();
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  const response = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.setup.binding}&endpoint=${f.phone.device.id}`, { headers: { upgrade: "websocket" } });
  expect(response.status).toBe(101); response.webSocket!.accept();
  const socket = new SocketDriver(response.webSocket!);
  let received: Promise<unknown> | undefined;
  try {
    const challenge = await socket.next() as { body: AuthChallenge };
    const badSignature = await signature(f.connector.signing, "transport-auth", challenge.body);
    const closed = new Promise<{ code: number; reason: string }>(resolve => socket.socket.addEventListener("close", event => resolve({ code: event.code, reason: event.reason })));
    socket.socket.send(canonical({ type: "auth", provider: "device-key", challenge: challenge.body, token: null, signature: badSignature }));
    received = socket.next().then(frame => frame, () => closed);
    const outcome = await Promise.race([closed, received]);
    expect(outcome).toEqual({ code: 4401, reason: "signature_invalid" });
    await received;
    await socket.closed();
    const logs = log.mock.calls.flat().join("\n");
    expect(logs).toContain('"code":"mailbox.auth.rejected"');
    expect(logs).toContain('"reason":"signature_invalid"');
    for (const secret of [f.setup.binding, f.phone.device.sign_key, badSignature, challenge.body.nonce]) expect(logs).not.toContain(secret);
  } finally { log.mockRestore(); socket.close(); await socket.closed(); await received; }
});

test("an unregistered phone is refused before upgrade with a logged membership reason", async () => {
  const f = await boot();
  await f.select();
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    const response = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.setup.binding}&endpoint=${f.phone.device.id}`, { headers: { upgrade: "websocket" } });
    expect(response.status).toBe(401);
    expect(await response.json()).toEqual({ error: "unauthenticated" });
    const logs = log.mock.calls.flat().join("\n");
    expect(logs).toContain('"code":"mailbox.auth.rejected"');
    expect(logs).toContain('"reason":"provisional_connector_required"');
  } finally { log.mockRestore(); }
});

test.each(["account", "signature", "expired", "mode", "extension"])("fresh boot reserve still requires %s admission", async kind => {
  const f = await boot();
  if (kind === "expired") f.setup.expires = f.setup.issued;
  if (kind === "mode") f.setup.mode = "legacy";
  if (kind === "extension") f.setup.extension = "pairing_v1";
  const response = await f.post("reserve", {
    setup: f.setup,
    setup_signature: kind === "signature" ? "00".repeat(64) : await signature(f.phone.signing, "boot-setup", f.setup),
  }, kind !== "account");
  expect(response.status).toBe(kind === "account" ? 401 : 400);
  expect(response.logs).toContain('"code":"boot_pairing_mailbox_failed"');
  expect(await f.stub.getBindingMode()).toBe("legacy");
  expect(await env.GATEWAY_DIRECTORY.getByName(f.setup.binding).getBindingMode(f.setup.binding)).toBe("legacy");
});

test("a fresh manual socket or boot announcement cannot mint a mailbox", async () => {
  const f = await boot();
  const response = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.setup.binding}&endpoint=${f.connector.device.id}`, { headers: { upgrade: "websocket" } });
  expect(response.status).toBe(409);
  expect((await f.post("announce", { connector: f.connector.device, envelope: await f.envelope() })).status).toBe(400);
  expect(await f.stub.getBindingMode()).toBe("legacy");
});

test("a legacy relay cannot be converted by a valid boot reservation", async () => {
  const legacy = await enrollGateway(), f = await boot(legacy.gatewayId);
  const response = await f.post("reserve", f.reservation);
  expect(response).toMatchObject({ status: 409, body: { error: "downgrade_refused" } });
  expect(response.logs).toContain('"code":"boot_pairing_admission_failed","errorType":"MailboxError","errorCode":"downgrade_refused"');
  expect(await f.stub.getBindingMode()).toBe("legacy");
});

test("manual provisioning keeps its trusted connector and rejects boot replacement", async () => {
  const f = await boot();
  await f.stub.initializeMailbox({ binding: f.setup.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  expect(await f.post("reserve", f.reservation)).toMatchObject({ status: 400, body: { error: "pair_used" } });
  const stranger = await identity();
  const denied = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.setup.binding}&endpoint=${stranger.device.id}`, { headers: { upgrade: "websocket" } });
  expect(denied.status).toBe(401);
  const socket = await f.connect(f.connector); socket.close(); await socket.closed();
});

test.for(["expired", "cancelled", "deleted", "cancelled before selection"])("boot admission does not revive a %s binding", async (kind, ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const f = await boot();
  if (kind === "cancelled before selection") expect((await f.post("reserve", f.reservation)).status).toBe(200);
  else await f.select();
  const clock = await pinRelayClock(owner, Date.now(), [f.stub]);
  try {
    if (kind === "expired") await clock.set(f.setup.expires);
    if (kind.startsWith("cancelled")) expect((await f.post("cancel", { signature: await signature(f.phone.signing, "boot-cancel", { pair_id: f.setup.pair_id }) })).status).toBe(200);
    if (kind === "deleted") await f.stub.deleteMailbox();
    const before = await runInDurableObject(f.stub, (_instance, state) => new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work)).scan("", 128));
    const denied = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.setup.binding}&endpoint=${f.connector.device.id}`, { headers: { upgrade: "websocket" } });
    // Cancelling a selected provisional connector deletes its authority. A
    // route cancelled before selection never had mailbox authority to delete.
    const deleted = kind === "cancelled" || kind === "deleted";
    expect(denied.status).toBe(deleted ? 410 : 401);
    expect(await denied.json()).toEqual({ error: deleted ? "mailbox_deleted" : "unauthenticated" });
    expect(await f.post("reserve", f.reservation)).toMatchObject({ status: 400, body: { error: kind === "expired" ? "pair_expired" : "pair_used" } });
    await runInDurableObject(f.stub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      // A scheduled deletion sweep may drain rows between these requests;
      // admission must never create or change authority while it does so.
      const after = store.scan("", 128);
      expect(after).toEqual(before.filter(row => after.some(saved => saved.key === row.key)));
      expect(store.get("deleted") === true).toBe(deleted);
      expect(store.get<{ list?: unknown }>("registry")?.list).toBeUndefined();
    });
    expect(await f.stub.getBindingMode()).toBe("e2e_v1");
    expect(await env.GATEWAY_DIRECTORY.getByName(f.setup.binding).getBindingMode(f.setup.binding)).toBe("e2e_v1");
  } finally { await clock.restore(); }
});

test("directory conflict cannot publish boot mode on a fresh relay", async () => {
  const f = await boot();
  expect(await env.GATEWAY_DIRECTORY.getByName(f.setup.binding).register({ accountId: crypto.randomUUID(), accountGeneration: crypto.randomUUID(), gatewayId: f.setup.binding, gatewayGeneration: crypto.randomUUID() })).toBe(true);
  const response = await f.post("reserve", f.reservation);
  expect(response).toMatchObject({ status: 409, body: { error: "downgrade_refused" } });
  expect(response.logs).toContain('"code":"boot_pairing_admission_failed","errorType":"MailboxError","errorCode":"downgrade_refused"');
  expect(await f.stub.getBindingMode()).toBe("legacy");
  await runInDurableObject(f.stub, (_instance, state) => {
    const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
    expect(store.get("registry")).toBeUndefined();
    expect(store.get("boot:route")).toBeUndefined();
  });
});

test.each(["unavailable", "legacy-race"])("directory %s fails closed, logs a code and writes no boot route", async kind => {
  const f = await boot();
  const response = await f.post("reserve", f.reservation, true, kind as "unavailable" | "legacy-race");
  const errorCode = kind === "unavailable" ? "temporarily_unavailable" : "downgrade_refused";
  expect(response).toMatchObject({ status: kind === "unavailable" ? 503 : 409, body: { error: errorCode } });
  expect(response.logs).toContain('"code":"boot_pairing_admission_failed"');
  expect(response.logs).toContain(`"errorCode":"${errorCode}"`);
  expect(response.logs).not.toContain("private-directory-detail");
  await runInDurableObject(f.stub, (instance, state) => {
    expect(instance.getBindingMode()).toBe("legacy");
    const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
    expect(store.get("boot:route")).toBeUndefined();
  });
});

test("a reserve retry recovers a pin interrupted before the boot route was saved", async () => {
  const f = await boot();
  expect(await env.GATEWAY_DIRECTORY.getByName(f.setup.binding).pinMailboxMode(f.setup.binding)).toBe(true);
  await runInDurableObject(f.stub, (_instance, state) => state.storage.kv.put("gateway-binding-mode:v1", "e2e_v1"));
  await evictDurableObject(f.stub);
  expect(await f.post("reserve", f.reservation)).toMatchObject({ status: 200, body: { type: "reserved" } });
  await f.select();
});

test("a revoked legacy relay cannot be revived by boot pairing", async () => {
  const legacy = await enrollGateway(), f = await boot(legacy.gatewayId);
  await legacy.stub.revoke(legacy.access);
  const response = await f.post("reserve", f.reservation);
  expect(response).toMatchObject({ status: 409, body: { error: "downgrade_refused" } });
  expect(response.logs).toContain('"code":"boot_pairing_admission_failed"');
  expect(await f.stub.getBindingMode()).toBe("legacy");
});

test.for(["unused expiry", "cancel before selection", "permanent mode pins"])("boot cleanup stops alarms after %s", async (kind, ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const f = await boot();
  expect((await f.post("reserve", f.reservation)).status).toBe(200);
  if (kind === "cancel before selection") {
    expect((await f.post("announce", { connector: f.connector.device, envelope: await f.envelope() })).status).toBe(200);
    expect((await f.post("cancel", { signature: await signature(f.phone.signing, "boot-cancel", { pair_id: f.setup.pair_id }) })).status).toBe(200);
  }
  await evictDurableObject(f.stub);
  const clock = await pinRelayClock(owner, f.setup.expires + 600000, [f.stub]);
  try {
    expect(await runDurableObjectAlarm(f.stub)).toBe(true);
    const alarm = await runInDurableObject(f.stub, async (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.scan("", 2).map(row => row.key)).toEqual(["deleted"]);
      expect(store.get("last_phone_activity")).toBeUndefined();
      return state.storage.getAlarm();
    });
    if (kind === "permanent mode pins") {
      expect(await f.stub.getBindingMode()).toBe("e2e_v1");
      expect(await env.GATEWAY_DIRECTORY.getByName(f.setup.binding).getBindingMode(f.setup.binding)).toBe("e2e_v1");
      const denied = await SELF.fetch(`https://relay.test/v1/relay/gateways/${f.setup.binding}/actions`, { method: "POST", body: "{}" });
      expect(denied.status).toBe(409);
    }
    expect(alarm).toBeNull();
  } finally { await clock.restore(); }
});

test("paired boot binding keeps its idle alarm after setup cleanup until deletion", async (ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const f = await boot();
  await f.select();
  const registration = await f.connect(f.connector);
  const body = { v: 1, binding: f.setup.binding, epoch: 1, previous: "00".repeat(32), owner_key: f.setup.owner_key, connector: f.connector.device, devices: [f.phone.device] };
  registration.socket.send(canonical({ type: "register", list: { body, signer: "owner", signature: await signature(f.owner.signing, "device-list", { body, signer: "owner" }) } }));
  await registration.closed();
  await evictDurableObject(f.stub);
  const clock = await pinRelayClock(owner, f.setup.expires + 600000, [f.stub]);
  try {
    expect(await runDurableObjectAlarm(f.stub)).toBe(true);
    await runInDurableObject(f.stub, async (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.get<{ list?: unknown }>("registry")?.list).toBeDefined();
      expect(store.get<number>("last_phone_activity")).toBeGreaterThan(0);
      expect(store.get("deleted")).toBeUndefined();
      expect(await state.storage.getAlarm()).toBeGreaterThan(Date.now());
    });
    await f.stub.deleteMailbox();
    await runInDurableObject(f.stub, async (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.get("deleted")).toBe(true);
      expect(store.get("last_phone_activity")).toBeUndefined();
      expect(await state.storage.getAlarm()).toBeNull();
    });
  } finally { await clock.restore(); }
});

test("boot alarms sweep grant metadata and re-arm for live candidates", async (ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const f = await boot();
  expect((await f.post("grant", f.reservation)).status).toBe(200);
  await runInDurableObject(f.stub, async (_instance, state) => {
    expect(await state.storage.getAlarm()).toBeGreaterThan(Date.now());
  });
  expect((await f.post("reserve", f.reservation)).status).toBe(200);
  expect((await f.post("announce", { connector: f.connector.device, envelope: await f.envelope() })).status).toBe(200);
  await evictDurableObject(f.stub);
  const clock = await pinRelayClock(owner, f.setup.issued + 60000, [f.stub]);
  try {
    expect(await runDurableObjectAlarm(f.stub)).toBe(true);
    await runInDurableObject(f.stub, async (_instance, state) => {
      const alarm = await state.storage.getAlarm();
      expect(alarm).not.toBeNull();
      expect(alarm!).toBeGreaterThan(Date.now());
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.scan("boot:candidate:", 8)).toHaveLength(1);
    });
  } finally { await clock.restore(); }
});

test("manual setup cancellation returns allocation slots while preserving permanent pins", async () => {
  const account = crypto.randomUUID();
  for (let i = 0; i < 8; i++) {
    const f = await boot(undefined, account, "off", "manual");
    expect((await f.post("reserve", f.reservation)).status).toBe(200);
    expect((await f.post("cancel", { signature: await signature(f.phone.signing, "boot-cancel", { pair_id: f.setup.pair_id }) })).status).toBe(200);
  }
  const ninth = await boot(undefined, account, "off", "manual");
  expect((await ninth.post("reserve", ninth.reservation)).status).toBe(200);
});

test("eight completed pair/delete cycles admit a ninth hosted pairing", async () => {
  const account = crypto.randomUUID();
  for (let i = 0; i < 8; i++) {
    const f = await boot(undefined, account);
    await f.select();
    const registration = await f.connect(f.connector);
    const body = { v: 1, binding: f.setup.binding, epoch: 1, previous: "00".repeat(32), owner_key: f.setup.owner_key, connector: f.connector.device, devices: [f.phone.device] };
    registration.socket.send(canonical({ type: "register", list: { body, signer: "owner", signature: await signature(f.owner.signing, "device-list", { body, signer: "owner" }) } }));
    await registration.closed();
    expect((await f.post("result", { envelope: await f.envelope() })).status).toBe(200);
    const phone = await f.connect(f.phone);
    const deletion = { binding: f.setup.binding, epoch: 1, list_hash: await digest(C({ body, signer: "owner", signature: await signature(f.owner.signing, "device-list", { body, signer: "owner" }) })), time: Date.now(), nonce: randomHex(16) };
    const frame = { type: "binding_delete", body: deletion, signature: await signature(f.owner.signing, "binding-delete", deletion) };
    phone.socket.send(canonical(frame));
    expect(await phone.next()).toEqual({ type: "binding_delete_ok" });
    phone.close(); await phone.closed();
    // Lost responses must be recoverable after hibernation and list erasure.
    await evictDurableObject(f.stub);
    const retry = await f.connect(f.phone);
    retry.socket.send(canonical(frame));
    expect(await retry.next()).toEqual({ type: "binding_delete_ok" });
    retry.close(); await retry.closed();
    expect(await f.stub.getBindingMode()).toBe("e2e_v1");
    expect(await env.GATEWAY_DIRECTORY.getByName(f.setup.binding).getBindingMode(f.setup.binding)).toBe("e2e_v1");
    expect((await f.post("reserve", f.reservation)).status).toBe(400);
    expect((await SELF.fetch(`https://relay.test/v1/relay/gateways/${f.setup.binding}/actions`, { method: "POST", body: "{}" })).status).toBe(409);
  }
  const ninth = await boot(undefined, account);
  expect(await ninth.post("reserve", ninth.reservation)).toMatchObject({ status: 200, body: { type: "reserved" } });
  await ninth.select();
  const registration = await ninth.connect(ninth.connector);
  const body = { v: 1, binding: ninth.setup.binding, epoch: 1, previous: "00".repeat(32), owner_key: ninth.setup.owner_key, connector: ninth.connector.device, devices: [ninth.phone.device] };
  registration.socket.send(canonical({ type: "register", list: { body, signer: "owner", signature: await signature(ninth.owner.signing, "device-list", { body, signer: "owner" }) } }));
  await registration.closed();
  expect((await ninth.post("result", { envelope: await ninth.envelope() })).status).toBe(200);
  const phone = await ninth.connect(ninth.phone);
  phone.socket.send(canonical({ type: "fetch", epoch: 1, sender: ninth.connector.device.id, after: 0, limit: 1 }));
  expect(await phone.next()).toMatchObject({ type: "batch", envelopes: [] });
  phone.close(); await phone.closed();
});

test("deletion finds its principal after the unused boot route expires and is swept", async (ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const account = crypto.randomUUID(), f = await boot(undefined, account);
  expect((await f.post("reserve", f.reservation)).status).toBe(200);
  const issuer = env.ABUSE_GUARD.getByName(`boot-account:${account}`);
  await evictDurableObject(f.stub); await evictDurableObject(issuer);
  const clock = await pinRelayClock(owner, f.setup.expires + 600001, [f.stub, issuer]);
  try {
    await runDurableObjectAlarm(f.stub); await runDurableObjectAlarm(issuer);
    await runInDurableObject(f.stub, (_instance, state) => {
      expect(new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work)).get("boot:route")).toBeUndefined();
      expect(state.storage.kv.get("boot-allocation:v1")).toEqual({ binding: f.setup.binding, account, retired: true });
    });
    await f.stub.deleteMailbox();
    await runInDurableObject(issuer, (_instance, state) => {
      expect(state.storage.kv.get("boot:consumed")).toEqual([{ binding: f.setup.binding, account, retired: true }]);
    });
  } finally { await clock.restore(); }
});

test.each([false, true])("retirement failure persists a retry across eviction, including a lost success response (%s)", async lostResponse => {
  const account = crypto.randomUUID(), f = await boot(undefined, account);
  expect((await f.post("reserve", f.reservation)).status).toBe(200);
  const logs = await runInDurableObject(f.stub, async (instance, state) => {
    const e = Reflect.get(instance, "env") as Env, issuer = e.ABUSE_GUARD.getByName(`boot-account:${account}`);
    // Model the acknowledgement being lost after a committed retirement.
    if (lostResponse) await issuer.retireBootAllocation({ account, binding: f.setup.binding });
    const get = vi.spyOn(e.ABUSE_GUARD, "getByName").mockReturnValue(issuer);
    const failure = vi.spyOn(issuer, "retireBootAllocation").mockImplementation(() => {
      throw Error("private-retirement-error");
    });
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      await expect(instance.deleteMailbox()).rejects.toThrow("temporarily_unavailable");
      expect(state.storage.kv.get("boot-allocation:v1")).toEqual({ account, binding: f.setup.binding, retiring: true });
      expect(await state.storage.getAlarm()).not.toBeNull();
      return log.mock.calls.flat().join("\n");
    } finally { failure.mockRestore(); get.mockRestore(); log.mockRestore(); }
  });
  expect(logs).toContain('"code":"boot_allocation_retire_failed"');
  expect(logs).toContain('"errorCode":"temporarily_unavailable"');
  expect(logs).not.toContain("private-retirement-error");
  await evictDurableObject(f.stub); await runDurableObjectAlarm(f.stub);
  await runInDurableObject(f.stub, (_instance, state) => expect(state.storage.kv.get<{ retired: boolean }>("boot-allocation:v1")?.retired).toBe(true));
  await runInDurableObject(env.ABUSE_GUARD.getByName(`boot-account:${account}`), (_instance, state) => {
    expect(state.storage.kv.get("boot:allocations")).toEqual([]);
    expect(state.storage.kv.get("boot:consumed")).toEqual([{ account, binding: f.setup.binding, retired: true }]);
    expect(state.storage.kv.get("boot:debt")).toBeUndefined();
  });
});


test.each(["unavailable", "legacy-race"])("failed pin admission leaves its grant uncharged (%s)", async kind => {
  const account = crypto.randomUUID(), f = await boot(undefined, account);
  expect((await f.post("reserve", f.reservation, true, kind as "unavailable" | "legacy-race")).status).not.toBe(200);
  await runInDurableObject(env.ABUSE_GUARD.getByName(`boot-account:${account}`), (_instance, state) => {
    const rows = state.storage.kv.get<{ binding: string; consumed: boolean }[]>("boot:allocations")!;
    expect(rows.find(row => row.binding === f.setup.binding)?.consumed).toBe(false);
    expect(state.storage.kv.get("boot:consumed") ?? []).toEqual([]);
  });
});

test("grant then local failure then cancel succeeds idempotently without a route or pins", async () => {
  const f = await boot();
  const issued = await f.post("grant", f.reservation);
  expect(issued.status).toBe(200);
  const proof = { signature: await signature(f.phone.signing, "boot-cancel", { pair_id: f.setup.pair_id }) };
  const forged = { signature: await signature(f.connector.signing, "boot-cancel", { pair_id: f.setup.pair_id }) };
  const rejected = await f.post("cancel", forged);
  expect(rejected).toMatchObject({ status: 400, body: { error: "invalid_envelope" } });
  expect(rejected.logs).toContain('"code":"boot_pairing_mailbox_failed"');
  expect(rejected.logs).toContain('"errorCode":"invalid_envelope"');
  expect(rejected.logs).not.toContain(forged.signature);
  for (let i = 0; i < 2; i++) {
    const cancelled = await f.post("cancel", proof);
    expect(cancelled).toMatchObject({ status: 200, body: { type: "cancelled" } });
    expect(cancelled.logs).toContain('"code":"boot_pairing_mailbox_ok"');
    expect(cancelled.logs).not.toContain('pair_used');
    expect(cancelled.logs).not.toContain(proof.signature);
    await evictDurableObject(f.stub);
  }
  expect(await f.stub.getBindingMode()).toBe("legacy");
  expect(await env.GATEWAY_DIRECTORY.getByName(f.setup.binding).getBindingMode(f.setup.binding)).toBe("legacy");
  expect(await runInDurableObject(f.stub, async (_, state) => new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work)).get("boot:route"))).toBeUndefined();
  const grant = (issued.body as { grant: string }).grant;
  expect(await f.post("reserve", { ...f.reservation, grant }, true, undefined, false)).toMatchObject({ status: 400, body: { error: "pair_used" } });
  expect(await f.stub.getBindingMode()).toBe("legacy");
  expect(await env.GATEWAY_DIRECTORY.getByName(f.setup.binding).getBindingMode(f.setup.binding)).toBe("legacy");
});


test("unused grant cancellation keeps only temporary quota and bounded metadata", async (ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const account = crypto.randomUUID();
  const fixtures = [];
  for (let i = 0; i < 8; i++) {
    const f = await boot(undefined, account);
    fixtures.push(f);
    expect((await f.post("grant", f.reservation)).status).toBe(200);
    expect((await f.post("cancel", { signature: await signature(f.phone.signing, "boot-cancel", { pair_id: f.setup.pair_id }) })).status).toBe(200);
  }
  const issuer = env.ABUSE_GUARD.getByName(`boot-account:${account}`);
  const next = await boot(undefined, account);
  expect(await next.post("grant", next.reservation)).toMatchObject({ status: 429, body: { error: "quota_exceeded" } });
  await runInDurableObject(issuer, (_, state) => {
    expect(state.storage.kv.get<{ consumed: boolean }[]>("boot:allocations")!.every(row => !row.consumed)).toBe(true);
    expect(state.storage.kv.get("boot:consumed") ?? []).toEqual([]);
  });
  const f = fixtures[0]!;
  await evictDurableObject(f.stub);
  const clock = await pinRelayClock(owner, Math.max(...fixtures.map(f => f.setup.expires)) + 600001, [f.stub, issuer]);
  try {
    await runDurableObjectAlarm(f.stub); await runDurableObjectAlarm(issuer);
    await runInDurableObject(f.stub, async (_, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.scan("boot:", 10)).toEqual([]);
      expect(await state.storage.getAlarm()).toBeNull();
      expect(state.storage.sql.exec("SELECT name FROM sqlite_master WHERE name='gateway_meta'").toArray()).toEqual([]);
    });
    await runInDurableObject(issuer, (_, state) => {
      expect(state.storage.kv.get("boot:allocations")).toEqual([]);
      expect(state.storage.kv.get("boot:consumed") ?? []).toEqual([]);
    });
  } finally { await clock.restore(); }
});


test("automatically retires eight abandoned reservations after expiry across eviction", async (ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const account = crypto.randomUUID(), setups: Awaited<ReturnType<typeof boot>>[] = [];
  const live = new Set<Awaited<ReturnType<typeof boot>>>();
  const pending = withRelayClock(ctx, async () => {
    for (let i = 0; i < 8; i++) {
      ctx.signal.throwIfAborted();
      const f = await boot(undefined, account, "off", "hetzner", ctx.signal);
      ctx.signal.throwIfAborted();
      expect((await f.post("reserve", f.reservation)).status).toBe(200); setups.push(f);
      live.add(f);
    }
    const issuer = env.ABUSE_GUARD.getByName(`boot-account:${account}`);
    for (const f of setups) {
      ctx.signal.throwIfAborted();
      await evictDurableObject(f.stub);
    }
    ctx.signal.throwIfAborted();
    return pinRelayClock(owner, Date.now() + 100 * 86400000, [...setups.map(f => f.stub), issuer], async (stub, pin) => {
      ctx.signal.throwIfAborted();
      await runInDurableObject(stub, pin);
    });
  }, async () => {
    for (const f of setups) {
      for (let i = 0; i < 3; i++) {
        ctx.signal.throwIfAborted();
        await runDurableObjectAlarm(f.stub);
      }
      ctx.signal.throwIfAborted();
      await runInDurableObject(f.stub, (_instance, state) => {
        expect(state.storage.kv.get("boot-allocation:v1")).toMatchObject({ retired: true });
        expect(new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work)).get("deleted")).toBe(true);
        expect(state.storage.kv.get("gateway-binding-mode:v1")).toBe("e2e_v1");
      });
      live.delete(f);
    }
    ctx.signal.throwIfAborted();
    const ninth = await boot(undefined, account, "off", "hetzner", ctx.signal);
    ctx.signal.throwIfAborted();
    expect((await ninth.post("reserve", ninth.reservation)).status).toBe(200);
    live.add(ninth);
  });
  ctx.onTestFinished(async () => {
    if (ctx.signal.aborted) await Promise.all([...live].map(f => f.stub.deleteMailbox()));
  });
  await pending;
});


test("restores partial boot clock pins and joins an in-flight pin on cancellation", async (ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const first = await boot();
  const fresh = await boot();
  const originalNow = Date.now;
  const firstNow = await runInDurableObject(first.stub, () => Date.now);
  const freshNow = await runInDurableObject(fresh.stub, () => Date.now);
  const pinnedAt = Date.now() + 100 * 86400000;
  const setupFailure = new Error("synthetic_boot_clock_pin_failure");

  try {
    await expect(pinRelayClock(owner, pinnedAt, [first.stub, fresh.stub], async (stub, pin) => {
      if (stub === fresh.stub) throw setupFailure;
      await runInDurableObject(stub, pin);
    })).rejects.toBe(setupFailure);
    expect.soft(Date.now).toBe(originalNow);
    expect.soft(await runInDurableObject(first.stub, () => Date.now)).toBe(firstNow);
    // The fixture obtains a fresh grant before posting the reserve request.
    const reservation = await fresh.post("reserve", fresh.reservation);
    expect.soft(reservation).toMatchObject({ status: 200, body: { type: "reserved" } });
  } finally {
    await runInDurableObject(first.stub, () => { Date.now = firstNow; });
    Date.now = originalNow;
  }

  const useFailure = new Error("synthetic_boot_clock_work_failure");
  const restoreFailure = new Error("synthetic_boot_clock_restore_failure");
  const clockProperty = Object.getOwnPropertyDescriptor(Date, "now")!;
  try {
    const failure = withRelayClock(ctx, () => pinRelayClock(owner, pinnedAt, [first.stub, fresh.stub]), async () => {
      const pinned = Date.now;
      Object.defineProperty(Date, "now", {
        configurable: true,
        get: () => pinned,
        set: () => { throw restoreFailure; },
      });
      throw useFailure;
    });
    await expect.soft(failure).rejects.toMatchObject({ cause: useFailure, errors: [useFailure, restoreFailure] });
    expect.soft(Date.now()).toBeLessThan(pinnedAt);
    expect.soft(await runInDurableObject(first.stub, () => Date.now())).toBeLessThan(pinnedAt);
    expect.soft(await runInDurableObject(fresh.stub, () => Date.now())).toBeLessThan(pinnedAt);
  } finally {
    Object.defineProperty(Date, "now", clockProperty);
  }

  const controller = new AbortController();
  let enter!: () => void, unblock!: () => void;
  const entered = new Promise<void>(resolve => { enter = resolve; });
  const released = new Promise<void>(resolve => { unblock = resolve; });
  let finish: (() => void | PromiseLike<void>) | undefined;
  const useClock = vi.fn(async () => {});
  // The real test owns this pin, as with the global finish hook. The local
  // controller drives the simulated join below.
  const running = withRelayClock({
    signal: controller.signal,
    onTestFinished: callback => { finish = () => callback(ctx); },
  }, () => pinRelayClock(owner, pinnedAt, [fresh.stub], async (stub, pin) => {
    await runInDurableObject(stub, pin);
    enter();
    await released;
  }), useClock);
  const outcome = running.then(() => undefined, error => error);
  ctx.onTestFinished(async () => { await outcome; });
  const cancel = () => { controller.abort(ctx.signal.reason); unblock(); };
  ctx.signal.addEventListener("abort", cancel, { once: true });
  try {
    await Promise.race([entered, outcome.then(error => { throw error; })]);
    const cancelled = new Error("synthetic_boot_clock_cancelled");
    controller.abort(cancelled);

    let finished = false;
    const cleanup = Promise.resolve(finish?.()).then(() => { finished = true; });
    await Promise.resolve();
    expect.soft(finished).toBe(false);
    expect.soft(Date.now()).toBe(pinnedAt);
    unblock();
    await cleanup;
    expect.soft(Date.now).toBe(originalNow);
    expect.soft(await runInDurableObject(fresh.stub, () => Date.now)).toBe(freshNow);
    expect.soft(await outcome).toBe(cancelled);
    expect(useClock).not.toHaveBeenCalled();
  } finally {
    cancel();
    ctx.signal.removeEventListener("abort", cancel);
    await outcome;
  }
});


test.for(["aborted", "finished"])("fences late clock pins and visits when the owner has %s", async (state, ctx) => {
  const hooks: Parameters<TestContext["onTestFinished"]>[0][] = [];
  const controller = new AbortController();
  const owner = captureRelayClockOwner({
    signal: controller.signal,
    onTestFinished: callback => { hooks.push(callback); },
  });
  const successor = captureRelayClockOwner(ctx);
  const stub = env.GATEWAY_RELAY.getByName(crypto.randomUUID());
  const original = Date.now;
  const firstAt = original() + 60_000;
  const nextAt = firstAt + 60_000;
  const reason = new Error("synthetic_clock_owner_abort");
  let enter!: () => void, releaseVisit!: () => void, releasePin!: () => void;
  const inVisit = new Promise<void>(resolve => { enter = resolve; });
  const visitBarrier = new Promise<void>(resolve => { releaseVisit = resolve; });
  const setupBarrier = new Promise<void>(resolve => { releasePin = resolve; });
  let visits = 0;
  const visitor = async () => { visits++; };
  let clock: Awaited<ReturnType<typeof pinRelayClock>> | undefined;
  const running = fixtureRpcOutcome(pinRelayClock(owner, firstAt, [stub], async (_stub, pin) => {
    enter();
    await visitBarrier;
    pin({});
  }));
  const parked = fixtureRpcOutcome(setupBarrier.then(() => pinRelayClock(owner, firstAt, [stub], visitor)));
  try {
    await Promise.race([inVisit, running.then(() => { throw new Error("clock_visit_barrier_not_reached"); })]);
    expect(Date.now()).toBe(firstAt);
    if (state === "aborted") controller.abort(reason);
    for (const finish of hooks.reverse()) await finish(ctx);
    expect.soft(Date.now).toBe(original);
    clock = await pinRelayClock(successor, nextAt, []);
    const successorNow = Date.now;

    releasePin();
    const latePin = await parked;
    if (state === "aborted") expect.soft(latePin).toHaveProperty("error", reason);
    else expect.soft(latePin).toHaveProperty("error.message", "relay_clock_owner_finished");
    expect.soft(visits).toBe(0);
    expect.soft(Date.now).toBe(successorNow);
    expect.soft(Date.now()).toBe(nextAt);

    releaseVisit();
    const lateVisit = await running;
    if (state === "aborted") expect.soft(lateVisit).toHaveProperty("error", reason);
    else expect.soft(lateVisit).toHaveProperty("error.message", "relay_clock_owner_finished");
    expect.soft(Date.now).toBe(successorNow);
    expect.soft(Date.now()).toBe(nextAt);
  } finally {
    releasePin();
    releaseVisit();
    const latePin = await parked;
    const lateVisit = await running;
    if ("value" in latePin) await latePin.value.restore();
    await clock?.restore();
    if ("value" in lateVisit) await lateVisit.value.restore();
    vi.restoreAllMocks();
    Date.now = original;
  }
});

test("expired reservation keeps slot retirement retry armed after a transient failure", async (ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const account = crypto.randomUUID(), f = await boot(undefined, account);
  expect((await f.post("reserve", f.reservation)).status).toBe(200);
  await evictDurableObject(f.stub);
  const clock = await pinRelayClock(owner, f.setup.expires + 1, [f.stub]);
  try {
    await runInDurableObject(f.stub, async (instance, state) => {
      const e = Reflect.get(instance, "env") as Env, issuer = e.ABUSE_GUARD.getByName(`boot-account:${account}`);
      const get = vi.spyOn(e.ABUSE_GUARD, "getByName").mockReturnValue(issuer);
      const failure = vi.spyOn(issuer, "retireBootAllocation").mockRejectedValue(Error("private-retirement-error"));
      const logs = vi.spyOn(console, "log").mockImplementation(() => {});
      try {
        await expect(instance.alarm()).rejects.toThrow("temporarily_unavailable");
        expect(state.storage.kv.get("boot-allocation:v1")).toMatchObject({ retiring: true });
        expect(await state.storage.getAlarm()).toBeGreaterThan(Date.now() + 1);
        expect(JSON.stringify(logs.mock.calls)).toContain("boot_allocation_retire_failed");
        expect(JSON.stringify(logs.mock.calls)).not.toContain("private-retirement-error");
      } finally { failure.mockRestore(); get.mockRestore(); logs.mockRestore(); }
    });
    await evictDurableObject(f.stub); await runDurableObjectAlarm(f.stub);
    await runInDurableObject(f.stub, async (_instance, state) => {
      expect(state.storage.kv.get("boot-allocation:v1")).toMatchObject({ retired: true });
      expect(await state.storage.getAlarm()).toBeNull();
    });
  } finally { await clock.restore(); }
});


test("expired boot quota release retries after the mailbox rows have drained", async (ctx) => {
  const owner = captureRelayClockOwner(ctx);
  const f = await boot(undefined, crypto.randomUUID(), "on");
  expect((await f.post("reserve", f.reservation)).status).toBe(200);
  await evictDurableObject(f.stub); await setCloudMode(f.stub, "on");
  const clock = await pinRelayClock(owner, f.setup.expires + 1, [f.stub]);
  try {
    await runInDurableObject(f.stub, async (instance, state) => {
      const e = Reflect.get(instance, "env") as Env;
      const saved = state.storage.kv.get<{ pool: string }>("cloud:budget:v1")!;
      const name = `cloud-pool:${saved.pool}`, ledger = e.ABUSE_GUARD.getByName(name);
      const originalGet = e.ABUSE_GUARD.getByName.bind(e.ABUSE_GUARD);
      const get = vi.spyOn(e.ABUSE_GUARD, "getByName").mockImplementation(key => key === name ? ledger : originalGet(key));
      const failure = vi.spyOn(ledger, "cloudRemove").mockRejectedValue(Error("private-budget-error"));
      const logs = vi.spyOn(console, "log").mockImplementation(() => {});
      try {
        await expect(instance.alarm()).rejects.toThrow("cloud_authority_unavailable");
        expect(new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work)).scan("", 2).map(row => row.key)).toEqual(["deleted"]);
        expect(state.storage.kv.get("cloud:budget:v1")).toMatchObject({ releasing: true });
        expect(await state.storage.getAlarm()).toBeGreaterThan(Date.now() + 1);
        expect(JSON.stringify(logs.mock.calls)).toContain("cloud.quota.failed");
        expect(JSON.stringify(logs.mock.calls)).not.toContain("private-budget-error");
      } finally { failure.mockRestore(); get.mockRestore(); logs.mockRestore(); }
    });
    await evictDurableObject(f.stub); await setCloudMode(f.stub, "on");
    await runDurableObjectAlarm(f.stub);
    await runInDurableObject(f.stub, async (_instance, state) => {
      expect(state.storage.kv.get("cloud:budget:v1")).toBeUndefined();
      expect(await state.storage.getAlarm()).toBeNull();
    });
  } finally { await clock.restore(); }
});
