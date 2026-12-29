// SPDX-License-Identifier: MIT
import { env } from "cloudflare:test";
import { expect, test, vi } from "vitest";
import { MailboxTransport, type MailboxDeletionReceipt } from "../src/mailbox/transport";
import { CloudBudget } from "../src/grants/cloud-budget";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { C, canonical, digest, randomHex, ZERO, type AuthChallenge } from "../src/mailbox/wire";
import { SocketDriver } from "./helpers";
import { fixture, signature, type Identity } from "./mailbox-fixture";

const origin = "https://relay.test";

async function lifecycle(t: { onTestFinished: (work: () => void) => void }, strict = false, provisional = false, service = false) {
  const f = await fixture({ admin: ["a"] }), store = new MemoryMailboxStorage();
  const account = crypto.randomUUID(), source = crypto.randomUUID(), later = crypto.randomUUID();
  const foreign = crypto.randomUUID(), foreignSession = crypto.randomUUID();
  const accounts = new Map([[source, account], [later, account], [foreignSession, foreign]]);
  const bearer = (session: string) => `synthetic.${btoa(JSON.stringify({ sub: accounts.get(session), session_id: session }))}.fixture`;
  const live = new Set([source, later, foreignSession]), admissions = new Map<string, Record<string, unknown>>();
  let unavailable = false, loseReply = false, beforeRegister: (() => void) | undefined;
  let afterCheck: ((endpoints: string[]) => void | Promise<void>) | undefined;
  let deletion: MailboxDeletionReceipt | undefined;
  let loseDeletionReply = false;
  type Fence = "off" | "on";
  let beforeReserve: (() => void | Promise<void>) | undefined;
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const fetch = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const url = new URL(String(input));
    expect(url.origin).toBe("https://supabase.invalid");
    const authorization = new Headers(init?.headers).get("authorization");
    switch (url.pathname) {
      case "/auth/v1/user": {
        const session = [...accounts.keys()].find(id => authorization === `Bearer ${bearer(id)}`);
        return session ? Response.json({ id: accounts.get(session) }) : new Response(null, { status: 401 });
      }
      case "/rest/v1/rpc/is_own_auth_session_live":
        return Response.json([...live].some(id => authorization === `Bearer ${bearer(id)}`));
      case "/rest/v1/rpc/register_mailbox_account_admission": {
        const claim = JSON.parse(String(init?.body));
        beforeRegister?.();
        if (!live.has(claim.p_session)) return Response.json(false);
        const old = admissions.get(claim.p_endpoint);
        if (old && JSON.stringify(claim) !== JSON.stringify(old)) return Response.json(false);
        admissions.set(claim.p_endpoint, claim);
        if (loseReply) { loseReply = false; return new Response(null, { status: 503 }); }
        return Response.json(true);
      }
      case "/rest/v1/rpc/check_mailbox_auth_admission": {
        if (unavailable) return new Response(null, { status: 503 });
        const { p_endpoints, p_session } = JSON.parse(String(init?.body));
        if (p_session && !live.has(p_session)) return Response.json(false);
        const active = p_endpoints.every((endpoint: string) => {
          const pin = admissions.get(endpoint);
          return pin && live.has(String(pin.p_session));
        });
        await afterCheck?.(p_endpoints);
        return Response.json(active);
      }
      default: throw new Error("Unexpected synthetic authority operation");
    }
  });
  const sockets: WebSocket[] = [], peers: SocketDriver[] = [];
  const host = { accept(socket: WebSocket) { socket.accept(); sockets.push(socket); }, sockets: () => sockets,
    async alarm() {}, async sendWake() { return true; },
    budget: () => budget,
    deletionReceipt: () => deletion,
    async deleteMailbox(receipt: MailboxDeletionReceipt) {
      deletion = receipt;
      transport.box.deleteBinding();
      if (loseDeletionReply) throw new Error("synthetic lost deletion reply");
    },
  };
  const budget = new CloudBudget(store, env, f.binding, account, () => 0);
  vi.spyOn(budget, "reserve").mockImplementation(async () => { await beforeReserve?.(); });
  vi.spyOn(budget, "devices").mockResolvedValue(undefined);
  vi.spyOn(budget, "deviceMutation").mockImplementation(work => work());
  const runtimeEnv = { ...env, UNBOUND_SUPABASE_SECRET_KEY: "synthetic-authority-key",
    MAILBOX_ACCOUNT_ADMISSION_FENCE: "on" as Fence, RELAY_OPERATIONS_MODE: "serving" };
  const makeTransport = () => new MailboxTransport(store, host, runtimeEnv, { strictAccountAdmission: strict });
  let transport = makeTransport();
  t.onTestFinished(() => {
    for (const peer of peers) peer.close();
    fetch.mockRestore(); logs.mockRestore();
  });
  transport.box.provision({ binding: f.binding, connector: f.connector.device, accountId: account, expires: Date.now() + 600000 });
  if (service) store.put("boot:route", {
    setup: { binding: f.binding, owner_key: f.list.body.owner_key, device: f.a.device },
    account, serviceAdmitted: true, selected: "fixture",
  });
  async function connect(who: Identity, session?: string, pair?: string, offer = false,
    afterSend?: (wire: string) => void) {
    const response = await transport.fetch(new Request(`${origin}/e2e/v1?binding=${f.binding}&endpoint=${who.device.id}${pair ? `&pair_id=${pair}` : ""}`, { headers: { upgrade: "websocket", ...(offer ? { "Unbound-Account-Proof": "1" } : {}) } }));
    if (!response.webSocket) return { status: response.status, outcome: await response.json() };
    response.webSocket.accept();
    const peer = new SocketDriver(response.webSocket), server = sockets.at(-1)!;
    peers.push(peer);
    if (pair) return { status: response.status, outcome: null, peer };
    const advertised = await peer.next() as { body: AuthChallenge; account_proof?: number };
    const challenge = advertised.body;
    const send = async (frame: unknown) => transport.message(server, canonical(frame));
    const frames: unknown[] = [];
    const socketSend = server.send.bind(server);
    const observeSend = vi.spyOn(server, "send").mockImplementation(wire => {
      socketSend(wire);
      if (typeof wire === "string") {
        frames.push(JSON.parse(wire));
        afterSend?.(wire);
      }
    });
    try {
      await send({ type: "auth", provider: session ? "supabase" : "device-key", challenge,
        token: session ? bearer(session) : null, signature: await signature(who.signing, "transport-auth", challenge) });
    } finally {
      observeSend.mockRestore();
    }
    const outcome = await Promise.race([peer.next().catch(() => peer.closed()), peer.closed()]);
    return { status: response.status, outcome, peer, send, server, advertised, frames };
  }
  if (!provisional && !service) {
    const connector = await connect(f.connector);
    expect(connector.outcome).toMatchObject({ type: "authenticated" });
    await connector.send!({ type: "register", list: f.list });
    await connector.peer!.closed();
  }
  return { ...f, account, source, later, foreignSession, connect, store, admissions, logs, live, bearer,
    logEvents: () => logs.mock.calls.map(([line]) => JSON.parse(String(line))),
    close: (socket: WebSocket) => { transport.close(socket); socket.close(); },
    fetch: (request: Request) => transport.fetch(request),
    reset: (mode = runtimeEnv.MAILBOX_ACCOUNT_ADMISSION_FENCE, { omitAuthorityKey = false } = {}) => {
      if (omitAuthorityKey) Reflect.deleteProperty(runtimeEnv, "UNBOUND_SUPABASE_SECRET_KEY");
      runtimeEnv.MAILBOX_ACCOUNT_ADMISSION_FENCE = mode; transport = makeTransport();
    },
    pause: (value: boolean) => { runtimeEnv.RELAY_OPERATIONS_MODE = value ? "paused" : "serving"; },
    beforeReserve: (work?: () => void | Promise<void>) => { beforeReserve = work; },
    outage: (value: boolean) => { unavailable = value; },
    loseReply: () => { loseReply = true; },
    dropDeletionReply: (value: boolean) => { loseDeletionReply = value; },
    atRegistration: (work: () => void) => { beforeRegister = work; },
    afterIssuance: (work: (endpoints: string[]) => void | Promise<void>) => { afterCheck = work; } };
}

test("device sign-out fences the ordinary reconnect across a local restart", async t => {
  const f = await lifecycle(t);
  const old = await f.connect(f.a, f.source);
  expect(old.outcome).toMatchObject({ type: "authenticated" });
  f.live.delete(f.source);
  f.reset();
  const refused = await f.connect(f.a);
  expect(refused.outcome).toMatchObject({ code: 4401, reason: "account_rejected" });
  await old.send!({ type: "lists", after_epoch: 0, limit: 1 });
  expect(await old.peer!.next()).toMatchObject({ type: "error", code: "unauthenticated" });
  expect((await f.connect(f.b)).outcome).toMatchObject({ type: "authenticated" });
  expect(f.store.get<{ list: unknown }>("registry")?.list).toEqual(f.list);
});

test("a lost registration reply resumes only the original admission after restart", async t => {
  const f = await lifecycle(t);
  f.loseReply();
  const first = await f.connect(f.a, f.source);
  expect(first.outcome).toMatchObject({ code: 4401, reason: "temporarily_unavailable" });
  expect(f.store.scan("session:", 64)).toHaveLength(0);
  expect(f.admissions.get(f.a.device.id)).toMatchObject({
    p_account: f.account, p_session: f.source, p_binding: f.binding, p_endpoint: f.a.device.id,
    p_sign_key: f.a.device.sign_key, p_root_key: f.list.body.owner_key, p_is_root: false,
  });
  f.reset();
  expect((await f.connect(f.a, f.later)).outcome).toMatchObject({ code: 4401, reason: "account_rejected" });
  expect((await f.connect(f.a, f.source)).outcome).toMatchObject({ type: "authenticated" });
  const events = JSON.stringify(f.logs.mock.calls);
  expect(events).toContain("cloud.mailbox_account_authority.failed");
  expect(events).not.toContain(f.source);
  expect(events).not.toContain(f.bearer(f.source));
  expect(JSON.stringify(f.store.scan("", 100))).not.toContain(f.bearer(f.source));
});

test("refused and accepted bearer connects keep tokens and session IDs out of logs", async t => {
  const f = await lifecycle(t);
  const otherLogs = (["debug", "info", "warn", "error", "trace"] as const)
    .map(level => vi.spyOn(console, level).mockImplementation(() => {}));
  t.onTestFinished(() => { for (const log of otherLogs) log.mockRestore(); });
  f.logs.mockClear();

  f.live.delete(f.source);
  expect((await f.connect(f.a, f.source)).outcome).toMatchObject({ code: 4401, reason: "account_rejected" });
  expect(f.logEvents()).toContainEqual(expect.objectContaining({ code: "mailbox.auth.rejected", stage: "proof" }));
  const accepted = await f.connect(f.a, f.later);
  expect(accepted.outcome).toMatchObject({ type: "authenticated", session: expect.any(String) });
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "cloud.mailbox_account_authority.ok", operation: "register_mailbox_account_admission",
  }));

  const output = JSON.stringify([f.logs.mock.calls, ...otherLogs.map(log => log.mock.calls)]);
  for (const session of [f.source, f.later]) {
    const bearer = f.bearer(session);
    expect(output).not.toContain(bearer);
    expect(output).not.toContain(bearer.split(".")[1]!);
    expect(output).not.toContain(session);
  }
  expect(output).not.toContain((accepted.outcome as { session: string }).session);
});

test("capture-only mode preserves master bearer admission without the authority secret", async t => {
  const f = await lifecycle(t);
  f.reset("off", { omitAuthorityKey: true });

  const accepted = await f.connect(f.a, f.source);
  expect(accepted.outcome).toMatchObject({ type: "authenticated" });
  expect(f.store.scan("session:", 64).map(row => row.value)).toContainEqual(expect.objectContaining({
    provider: "supabase", subject: f.account, endpoint: f.a.device.id,
  }));
  f.close(accepted.server!);
  expect(f.store.scan("account-admission:v1:", 64)).toHaveLength(0);
  expect(f.admissions.size).toBe(0);
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "cloud.mailbox_account_authority.skipped", operation: "connect", reason: "authority_key_missing",
  }));
  expect(f.logEvents()).not.toContainEqual(expect.objectContaining({
    code: "cloud.mailbox_account_authority.started", operation: "register_mailbox_account_admission",
  }));
  expect((await f.connect(f.a, f.foreignSession)).outcome).toMatchObject({ code: 4401, reason: "account_rejected" });
});

test("registration that loses the sign-out race records a terminal fence", async t => {
  const f = await lifecycle(t);
  f.atRegistration(() => { f.live.delete(f.source); });
  expect((await f.connect(f.a, f.source)).outcome).toMatchObject({ code: 4401, reason: "account_rejected" });
  f.reset(); f.outage(true);
  expect((await f.connect(f.a)).outcome).toMatchObject({ code: 4401, reason: "account_rejected" });
  expect((await f.connect(f.b)).outcome).toMatchObject({ type: "authenticated" });
  expect(JSON.stringify(f.logs.mock.calls)).toContain("cloud.mailbox_account_authority.blocked");
});

test("an unavailable authority leaves a registered admission retryable", async t => {
  const f = await lifecycle(t);
  f.outage(true);
  expect((await f.connect(f.a, f.source)).outcome).toMatchObject({ code: 4401, reason: "temporarily_unavailable" });
  expect(f.store.scan("session:", 64)).toHaveLength(0);
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "cloud.mailbox_account_authority.failed", errorCode: "temporarily_unavailable",
  }));
  f.reset(); f.outage(false);
  expect((await f.connect(f.a)).outcome).toMatchObject({ type: "authenticated" });
  expect(f.admissions.get(f.a.device.id)).toMatchObject({ p_session: f.source });
});


for (const strict of [false, true]) {
  test(`account member key-only compatibility (strict ${strict})`, async t => {
    const f = await lifecycle(t, strict);
    const old = await f.connect(f.a);
    if (!strict) {
      expect(old.outcome).toMatchObject({ type: "authenticated" });
      return;
    }
    expect(old.outcome).toMatchObject({ code: 4401, reason: "account_proof_required" });
    expect(f.logEvents()).toContainEqual(expect.objectContaining({
      code: "mailbox.auth.rejected", stage: "proof", reason: "account_proof_required",
    }));
    expect((await f.connect(f.a, f.source)).outcome).toMatchObject({ type: "authenticated" });
    expect((await f.connect(f.a)).outcome).toMatchObject({ type: "authenticated" });
  });
}

test("historical account evidence keeps key-only access and requires a live bearer for promotion", async t => {
  const f = await lifecycle(t);
  f.store.put(`account-admission:v1:${f.a.device.id}`, { state: "historical", claim: {
    binding: f.binding, signKey: f.a.device.sign_key, endpoint: f.a.device.id,
    accountId: f.account, isRoot: false,
  } });
  expect((await f.connect(f.a)).outcome).toMatchObject({ type: "authenticated" });
  expect(f.admissions.size).toBe(0);
  expect((await f.connect(f.a, f.source)).outcome).toMatchObject({ type: "authenticated" });
  expect(f.admissions.get(f.a.device.id)).toMatchObject({ p_session: f.source });
});

test("provisional connector checks its own pin before genesis", async t => {
  const f = await lifecycle(t, false, true);
  expect((await f.connect(f.connector, f.source)).outcome).toMatchObject({ type: "authenticated" });
  f.live.delete(f.source);
  expect((await f.connect(f.connector)).outcome).toMatchObject({ code: 4401, reason: "account_rejected" });
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "mailbox.auth.rejected", stage: "proof", reason: "account_rejected",
  }));
});

test("root-only revocation preserves an already pinned peer and its key reconnect", async t => {
  const f = await lifecycle(t);
  const root = f.a.device.id;
  const claim = { binding: f.binding, endpoint: root, signKey: f.a.device.sign_key, rootKey: f.list.body.owner_key,
    isRoot: true, setupHash: "0".repeat(64), accountId: f.account, sessionId: f.source };
  f.store.put("boot:route", { setup: { binding: f.binding, owner_key: f.list.body.owner_key, device: f.a.device },
    account: f.account, selected: "fixture" });
  f.store.put(`account-admission:v1:${root}`, { state: "registered", claim });
  f.admissions.set(root, { p_endpoint: root, p_session: f.source });
  const peer = await f.connect(f.b, f.later);
  expect(peer.outcome).toMatchObject({ type: "authenticated" });
  f.live.delete(f.source);
  expect((await f.connect(f.a)).outcome).toMatchObject({ code: 4401, reason: "account_rejected" });
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "mailbox.auth.rejected", stage: "proof", reason: "account_rejected",
  }));
  await peer.send!({ type: "lists", after_epoch: 0, limit: 1 });
  expect(await peer.peer!.next()).toMatchObject({ type: "list_batch" });
  expect((await f.connect(f.b)).outcome).toMatchObject({ type: "authenticated" });
  expect((await f.connect(f.connector)).outcome).toMatchObject({ type: "authenticated" });
  f.live.delete(f.later);
  expect((await f.connect(f.connector)).outcome).toMatchObject({ type: "authenticated" });
});

test("a delayed successful issuance reply cannot authorize work after revoke", async t => {
  const f = await lifecycle(t);
  f.afterIssuance(() => { f.live.delete(f.source); });
  const result = await f.connect(f.a, f.source);
  expect(result.outcome).toMatchObject({ type: "authenticated" });
  await result.send!({ type: "lists", after_epoch: 0, limit: 1 });
  expect(await result.peer!.next()).toMatchObject({ type: "error", code: "unauthenticated" });
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "cloud.mailbox_account_authority.blocked", errorCode: "account_rejected",
  }));
});

test("pairing upgrade checks live authority of the route admin", async t => {
  const f = await lifecycle(t);
  expect((await f.connect(f.a, f.source)).outcome).toMatchObject({ type: "authenticated" });
  const pair = "ab".repeat(16);
  f.store.put(`pair:${pair}`, { binding: f.binding, connector: f.connector.device,
    admin: f.a.device, device: null, expires: Date.now() + 600000, packets: [] });
  f.live.delete(f.source);
  expect(await f.connect(f.b, undefined, pair)).toMatchObject({ status: 401 });
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "mailbox.auth.rejected", stage: "challenge", reason: "account_rejected",
  }));
});

test("a legacy boot reservation without an exact root pin keeps key-only access", async t => {
  const f = await lifecycle(t, false, true);
  const setup = { binding: f.binding, owner_key: f.list.body.owner_key, device: f.a.device,
    expires: Date.now() + 600000, pair_id: "ab".repeat(16) };
  f.store.put("boot:route", { setup, account: f.account, selected: "cd".repeat(32), admitted: true });
  expect((await f.connect(f.connector)).outcome).toMatchObject({ type: "authenticated" });
});

test("a service boot member ID does not advertise Supabase account proof", async t => {
  const f = await lifecycle(t, true, true, true);
  const connection = await f.connect(f.connector, undefined, undefined, true);
  expect(connection.advertised?.account_proof).toBeUndefined();
  expect(connection.outcome).toMatchObject({ type: "authenticated" });
  expect(f.admissions.size).toBe(0);
});

test("an independent member with a live foreign bearer authenticates by key without a pin", async t => {
  const f = await lifecycle(t);
  const connection = await f.connect(f.a, f.foreignSession);
  expect(connection.outcome).toMatchObject({ type: "authenticated" });
  expect(f.admissions.size).toBe(0);
  expect(f.store.scan("session:", 64).map(row => row.value)).toContainEqual(expect.objectContaining({
    endpoint: f.a.device.id, subject: f.a.device.id, provider: "device-key",
  }));
});

test("a live foreign bearer cannot reopen a revoked endpoint", async t => {
  const f = await lifecycle(t);
  expect((await f.connect(f.a, f.source)).outcome).toMatchObject({ type: "authenticated" });
  f.live.delete(f.source);
  expect((await f.connect(f.a, f.foreignSession)).outcome).toMatchObject({ code: 4401, reason: "account_rejected" });
  expect(f.admissions.get(f.a.device.id)).toMatchObject({ p_session: f.source });
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "cloud.mailbox_account_authority.blocked", errorCode: "account_rejected",
  }));
});

test("a qualifying historical session survives socket retirement and transport restart as endpoint evidence", async t => {
  const f = await lifecycle(t);
  const connection = await f.connect(f.a);
  const sessionId = (connection.outcome as { session: string }).session;
  f.store.put(`session:${sessionId}`, {
    ...f.store.get<object>(`session:${sessionId}`), provider: "supabase", subject: f.account,
  });
  f.reset("off");
  expect(f.store.get(`account-admission:v1:${f.a.device.id}`)).toMatchObject({ state: "historical" });
  f.close(connection.server!);
  expect(f.store.get(`session:${sessionId}`)).toBeUndefined();
  expect(f.store.get(`account-admission:v1:${f.a.device.id}`)).toMatchObject({
    state: "historical", claim: { accountId: f.account, signKey: f.a.device.sign_key },
  });
  f.reset("on");
  const restored = await f.connect(f.a);
  expect(restored.outcome).toMatchObject({ type: "authenticated" });
  await restored.send!({ type: "lists", after_epoch: 0, limit: 1 });
  expect(await restored.peer!.next()).toMatchObject({ type: "list_batch" });
  expect((await f.connect(f.b, f.later)).outcome).toMatchObject({ type: "authenticated" });
  expect(f.store.get(`account-admission:v1:${f.a.device.id}`)).toMatchObject({ state: "historical" });
  expect((await f.connect(f.a, f.source)).outcome).toMatchObject({ type: "authenticated" });
});

function pendingPair(f: Awaited<ReturnType<typeof lifecycle>>, packets: unknown[] = [], id = randomHex(16)) {
  f.store.put(`pair:${id}`, { binding: f.binding, connector: f.connector.device,
    admin: f.a.device, device: null, expires: Date.now() + 600000, packets });
  return id;
}

test("a connector revoked during issuance cannot receive queued pairing data", async t => {
  const f = await lifecycle(t);
  expect((await f.connect(f.a, f.later)).outcome).toMatchObject({ type: "authenticated" });
  expect((await f.connect(f.connector, f.source)).outcome).toMatchObject({ type: "authenticated" });
  const pair = randomHex(16);
  const packet = { type: "pair", pair_id: pair, envelope: await f.envelope(f.a, 1, "silent") };
  pendingPair(f, [packet], pair);
  let issuance = true;
  f.afterIssuance(endpoints => {
    if (issuance && endpoints.includes(f.connector.device.id)) {
      issuance = false;
      f.live.delete(f.source);
    }
  });
  const connector = await f.connect(f.connector);
  expect(connector.frames).toEqual([]);
  expect(await connector.peer!.closed()).toEqual({ code: 4401, reason: "account_rejected" });
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "cloud.mailbox_account_authority.blocked", errorCode: "account_rejected",
  }));
});

test("connector authority outage during issuance closes before any pairing data", async t => {
  const f = await lifecycle(t);
  expect((await f.connect(f.a, f.later)).outcome).toMatchObject({ type: "authenticated" });
  expect((await f.connect(f.connector, f.source)).outcome).toMatchObject({ type: "authenticated" });
  const pair = randomHex(16);
  const packet = { type: "pair", pair_id: pair, envelope: await f.envelope(f.a, 1, "silent") };
  pendingPair(f, [packet], pair);
  f.afterIssuance(endpoints => {
    if (endpoints.includes(f.connector.device.id)) f.outage(true);
  });

  const connector = await f.connect(f.connector);
  expect(connector.frames).toEqual([]);
  expect(await connector.peer!.closed()).toEqual({ code: 4401, reason: "temporarily_unavailable" });
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "mailbox.auth.rejected", stage: "proof", reason: "temporarily_unavailable",
  }));
});

for (const state of ["revoked", "pending"] as const) {
  test(`connector replay stops when authority becomes ${state} after the first packet`, async t => {
    const f = await lifecycle(t);
    expect((await f.connect(f.connector, f.source)).outcome).toMatchObject({ type: "authenticated" });
    // The route admin has no account pin, so the replay connector fence owns the refusal.
    const pair = randomHex(16);
    const first = { type: "pair", pair_id: pair, envelope: await f.envelope(f.a, 1, "silent") };
    const second = { type: "pair", pair_id: pair, envelope: await f.envelope(f.a, 2, "silent") };
    pendingPair(f, [first, second], pair);

    const connector = await f.connect(f.connector, undefined, undefined, false, wire => {
      if (wire !== canonical(first)) return;
      if (state === "revoked") {
        f.live.delete(f.source);
      } else {
        const key = `account-admission:v1:${f.connector.device.id}`;
        f.store.put(key, { ...f.store.get<object>(key), state: "pending" });
      }
    });
    expect(connector.frames).toEqual([expect.objectContaining({ type: "authenticated" }), first]);
    expect(connector.server!.readyState).not.toBe(WebSocket.OPEN);
    expect(await connector.peer!.closed()).toEqual({
      code: 4401, reason: state === "revoked" ? "unauthenticated" : "temporarily_unavailable",
    });
    expect(f.logEvents()).toContainEqual(expect.objectContaining({
      code: "cloud.mailbox.failed",
      errorCode: state === "revoked" ? "unauthenticated" : "temporarily_unavailable",
    }));
  });
}

test("concurrent pairing upgrades enforce the pair quota after live admin verification", async t => {
  const f = await lifecycle(t);
  expect((await f.connect(f.a, f.source)).outcome).toMatchObject({ type: "authenticated" });
  const pair = pendingPair(f);
  let arrivals = 0;
  let release!: () => void;
  const barrier = new Promise<void>(resolve => { release = resolve; });
  f.afterIssuance(async () => { if (++arrivals === 3) release(); await barrier; });
  const results = await Promise.all([f.a, f.b, f.a].map(device => f.connect(device, undefined, pair)));
  expect(results.map(r => r.status).sort()).toEqual([101, 101, 429]);
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "cloud.mailbox_pair_socket.blocked", reason: "pair_socket_limit", errorCode: "quota_exceeded",
  }));
});

test("a revoked legacy boot device cannot infer authority over an unpinned connector", async t => {
  const f = await lifecycle(t);
  const setup = { binding: f.binding, owner_key: f.list.body.owner_key, device: f.a.device };
  f.store.put("boot:route", { setup, setup_signature: await signature(f.a.signing, "boot-setup", setup),
    account: f.account, selected: "legacy" });
  expect((await f.connect(f.connector)).outcome).toMatchObject({ type: "authenticated" });
  expect((await f.connect(f.a, f.source)).outcome).toMatchObject({ type: "authenticated" });
  expect(f.admissions.get(f.a.device.id)).toMatchObject({ p_is_root: false });
  expect((await f.connect(f.connector)).outcome).toMatchObject({ type: "authenticated" });
  f.live.delete(f.source);
  const packet = { type: "pair", pair_id: randomHex(16), envelope: await f.envelope(f.a, 1, "silent") };
  pendingPair(f, [packet], packet.pair_id);
  // A separately pinned route admin may be fenced at send. This queued frame
  // has an independent admin, and the revoked root cannot sponsor the route.
  const key = `pair:${packet.pair_id}`;
  f.store.put(key, { ...f.store.get<object>(key), admin: { ...f.b.device, admin: true } });
  const connector = await f.connect(f.connector);
  expect(connector.outcome).toMatchObject({ type: "authenticated" });
  expect(await connector.peer!.next()).toEqual(packet);
});

test("binding deletion rechecks authority after validating the signed deletion frame", async t => {
  const f = await lifecycle(t);
  expect((await f.connect(f.a, f.source)).outcome).toMatchObject({ type: "authenticated" });
  const connection = await f.connect(f.a);
  const body = { binding: f.binding, epoch: 1, list_hash: await digest(C(f.list)), time: Date.now(), nonce: randomHex(16) };
  const frame = { type: "binding_delete", body, signature: await signature(f.owner.signing, "binding-delete", body) };
  const verified = crypto.subtle.verify.bind(crypto.subtle);
  const proofCheck = vi.spyOn(crypto.subtle, "verify").mockImplementation(async (...args) => {
    const valid = await verified(...args);
    f.live.delete(f.source);
    return valid;
  });
  t.onTestFinished(() => proofCheck.mockRestore());
  await connection.send!(frame);
  expect(await connection.peer!.next()).toEqual({ type: "error", code: "unauthenticated" });
  expect(f.store.get("deleted")).toBeUndefined();
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "cloud.mailbox_delete.failed", errorCode: "unauthenticated",
  }));
});

test("blob reads recheck live authority after verifying the signed request", async t => {
  const f = await lifecycle(t);
  expect((await f.connect(f.a, f.source)).outcome).toMatchObject({ type: "authenticated" });
  const connection = await f.connect(f.a);
  const writer = await f.connect(f.connector);
  const file = randomHex(16);
  await writer.send!({ type: "blob_reserve", file_id: file, chunks: 1, recipients: f.list.body.devices.map(device => device.id) });
  expect(await writer.peer!.next()).toMatchObject({ type: "blob_reserved" });
  f.store.put(`blob:${file}:0000000000000000`, "0011");
  const session = (connection.outcome as { session: string }).session;
  const body = { v: 1, session, origin, binding: f.binding, endpoint: f.a.device.id, epoch: 1,
    method: "GET", file_id: file, index: 0, digest: ZERO, nonce: randomHex(32), expires: Date.now() + 30000 };
  const signed = { body, signature: await signature(f.a.signing, "blob-auth", body) };
  const encoded = btoa(String.fromCharCode(...C(signed))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  const verify = crypto.subtle.verify.bind(crypto.subtle);
  const proofCheck = vi.spyOn(crypto.subtle, "verify").mockImplementation(async (...args) => {
    const valid = await verify(...args);
    f.live.delete(f.source);
    return valid;
  });
  t.onTestFinished(() => proofCheck.mockRestore());
  const response = await f.fetch(new Request(`${origin}/e2e/v1/blobs/${f.binding}/${file}/0`, {
    headers: { authorization: `UnboundBlob ${encoded}` },
  }));
  expect(response.status).toBe(401);
  expect(f.store.get(`nonce:${session}:${body.nonce}`)).toBeUndefined();
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "cloud.mailbox_account_authority.blocked", errorCode: "account_rejected",
  }));
});

test("queued replay checks the exact admin after connector validation", async t => {
  const f = await lifecycle(t);
  const packet = { type: "pair", pair_id: randomHex(16), envelope: await f.envelope(f.a, 1, "silent") };
  pendingPair(f, [packet], packet.pair_id);
  expect((await f.connect(f.a, f.source)).outcome).toMatchObject({ type: "authenticated" });
  const control = await f.connect(f.connector, f.later);
  expect(await control.peer!.next()).toEqual(packet);
  f.close(control.server!);
  let armed = false;
  let revokedAtReplay = false;
  // Arm after the reply so revocation lands in the per-packet connector live-session check before requireReplayAdmin calls requireTogether([admin, connector]).
  f.afterIssuance(endpoints => {
    if (armed && endpoints.length === 1 && endpoints[0] === f.connector.device.id) {
      armed = false;
      revokedAtReplay = true;
      f.live.delete(f.source);
    }
  });
  const blocked = await f.connect(f.connector, undefined, undefined, false, wire => {
    if ((JSON.parse(wire) as { type?: string }).type === "authenticated") armed = true;
  });
  expect(blocked.outcome).toMatchObject({ type: "authenticated" });
  await blocked.send!({ type: "lists", after_epoch: 0, limit: 1 });
  expect(await blocked.peer!.next()).toMatchObject({ type: "list_batch" });
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "cloud.mailbox_pair.blocked", errorCode: "unauthenticated",
  }));
  expect(revokedAtReplay).toBe(true);
});

for (const boundary of ["budget", "digest"] as const) {
  test(`publish orders revocation after the ${boundary} boundary`, async t => {
    const f = await lifecycle(t);
    const actor = await f.connect(f.connector, f.source);
    const revoked = await f.envelope(f.connector, 1, "silent");
    const control = await f.envelope(f.connector, 1, "silent");
    if (boundary === "budget") {
      f.beforeReserve(() => { f.live.delete(f.source); });
    } else {
      const digest = crypto.subtle.digest.bind(crypto.subtle);
      const watched = canonical(revoked);
      const hash = vi.spyOn(crypto.subtle, "digest").mockImplementation(async (algorithm, bytes) => {
        const result = await digest(algorithm, bytes);
        if (new TextDecoder().decode(bytes) === watched) f.live.delete(f.source);
        return result;
      });
      t.onTestFinished(() => hash.mockRestore());
    }
    await actor.send!({ type: "publish", envelope: revoked });
    expect(await actor.peer!.next()).toEqual({ type: "error", code: "unauthenticated" });
    for (const prefix of ["envelope:", "delivery:", "receipt:", "stream:", "wake:"]) {
      expect(f.store.scan(prefix, 64)).toHaveLength(0);
    }
    expect(f.logEvents()).toContainEqual(expect.objectContaining({
      code: "cloud.mailbox_account_authority.blocked", errorCode: "account_rejected",
    }));
    // Same revoked pin and signed roster under capture-only master admission.
    f.reset("off");
    const legacy = await f.connect(f.connector);
    await legacy.send!({ type: "publish", envelope: control });
    expect(await legacy.peer!.next()).toMatchObject({ type: "stored", id: control.header.id });
  });
}

test("capture-only roster changes archive prior-epoch evidence before invalidation", async t => {
  const f = await lifecycle(t);
  f.reset("off");
  const actor = await f.connect(f.connector, f.source);
  const offline = await f.connect(f.b);
  const id = (offline.outcome as { session: string }).session;
  f.store.put(`session:${id}`, { ...f.store.get<object>(`session:${id}`), provider: "supabase", subject: f.account });
  f.live.delete(f.source);
  const rotate = (device: typeof f.connector.device) => ({ ...device, enc_key: randomHex(32), key_id: randomHex(16) });
  const body = { ...f.list.body, epoch: 2, previous: await digest(C(f.list)),
    connector: rotate(f.list.body.connector), devices: f.list.body.devices.map(rotate) };
  await actor.send!({ type: "register", list: { body, signer: "owner",
    signature: await signature(f.owner.signing, "device-list", { body, signer: "owner" }) } });
  expect(await actor.peer!.closed()).toMatchObject({ code: 4401, reason: "unauthenticated" });
  expect(f.store.get<{ list: { body: unknown } }>("registry")?.list.body).toEqual(body);
  expect(f.store.scan("session:", 64)).toHaveLength(0);
  expect(f.store.get(`account-admission:v1:${f.b.device.id}`)).toMatchObject({ state: "historical" });
  expect((await f.connect(f.connector)).outcome).toMatchObject({ type: "authenticated" });
  f.reset("on");
  expect((await f.connect(f.connector)).outcome).toMatchObject({ code: 4401, reason: "account_rejected" });
  expect((await f.connect(f.b)).outcome).toMatchObject({ type: "authenticated" });
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "cloud.mailbox_account_authority.blocked", errorCode: "account_rejected",
  }));
});

test("the paused ingress rejects new work while an admitted handler and close finish on capture-only", async t => {
  const f = await lifecycle(t);
  f.reset("off");
  const connector = await f.connect(f.connector, f.source);
  const legacy = await f.connect(f.b);
  const sessionId = (legacy.outcome as { session: string }).session;
  f.store.put(`session:${sessionId}`, { ...f.store.get<object>(`session:${sessionId}`), provider: "supabase", subject: f.account });
  let release!: () => void, entered!: () => void;
  const held = new Promise<void>(resolve => { release = resolve; });
  const reserving = new Promise<void>(resolve => { entered = resolve; });
  f.beforeReserve(async () => { entered(); await held; });
  const packet = await f.envelope(f.connector, 1, "silent");
  const pending = connector.send!({ type: "publish", envelope: packet });
  await reserving;
  try {
    f.pause(true);
    expect(await f.connect(f.a)).toMatchObject({ status: 503 });
    expect(f.store.scan("envelope:", 1)).toHaveLength(0);
    f.live.delete(f.source);
    f.close(legacy.server!);
    expect(f.store.get(`session:${sessionId}`)).toBeUndefined();
    expect(f.store.get(`account-admission:v1:${f.b.device.id}`)).toMatchObject({ state: "historical" });
  } finally {
    release();
    await pending;
  }
  expect(await connector.peer!.next()).toMatchObject({ type: "stored", id: packet.header.id });
  f.close(connector.server!);
  f.reset("on");
  f.pause(false);
  expect((await f.connect(f.connector)).outcome).toMatchObject({ code: 4401, reason: "account_rejected" });
  expect((await f.connect(f.b)).outcome).toMatchObject({ type: "authenticated" });
});

test("a lost deletion reply remains retryable after the original device's Auth session is revoked", async t => {
  const f = await lifecycle(t);
  const admission = await f.connect(f.a, f.source);
  expect(admission.outcome).toMatchObject({ type: "authenticated" });
  f.close(admission.server!);
  const body = { binding: f.binding, epoch: 1, list_hash: await digest(C(f.list)), time: Date.now(), nonce: randomHex(16) };
  const frame = { type: "binding_delete", body, signature: await signature(f.owner.signing, "binding-delete", body) };
  const original = await f.connect(f.a);
  f.dropDeletionReply(true);
  await original.send!(frame);
  expect(await original.peer!.next()).toMatchObject({ type: "error" });
  expect(f.store.get("deleted")).toBeDefined();
  f.close(original.server!);
  f.live.delete(f.source);
  f.reset("on");
  f.dropDeletionReply(false);
  expect(f.store.scan("session:", 1)).toEqual([]);
  const retry = await f.connect(f.a);
  expect(retry.outcome).toMatchObject({ type: "authenticated" });
  await retry.send!(frame);
  expect(await retry.peer!.next()).toEqual({ type: "binding_delete_ok" });
  expect(await f.connect(f.b)).toMatchObject({ status: 410 });
  const changed = { ...body, nonce: randomHex(16) };
  await retry.send!({ ...frame, body: changed, signature: await signature(f.owner.signing, "binding-delete", changed) });
  expect(await retry.peer!.next()).toEqual({ type: "error", code: "delete_replayed" });
  await retry.send!({ type: "lists", after_epoch: 0, limit: 1 });
  expect(await retry.peer!.next()).toEqual({ type: "error", code: "forbidden" });
  expect(f.store.scan("session:", 1)).toEqual([]);
  expect(f.logEvents()).toContainEqual(expect.objectContaining({
    code: "cloud.mailbox_delete.failed", errorCode: "delete_replayed",
  }));
});
