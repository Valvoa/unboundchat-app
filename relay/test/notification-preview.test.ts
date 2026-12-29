// SPDX-License-Identifier: MIT
import "./hermes-preview-cases.test";
import { connectStockFixtureHermes, fixtureClientIp, fixtureRpcOutcome, fixtureRpcValue } from "./stock-fixture";
import { env, SELF, runInDurableObject } from "cloudflare:test";
import { afterEach, expect, it, vi, type TestContext } from "vitest";
import { createRelayWorker, type GatewayRelay } from "../src/index";
import { observeSqlCursor } from "../src/sql-budget";
import { encryptContent, deriveAbuseBucketNames, selectAbuseBucketKeys } from "../src/crypto";
import { PRE_AUTH_RATE_LIMIT, PRE_AUTH_RATE_WINDOW_MS } from "../src/limits";
import { notificationPreview } from "../src/notification-preview";
import { enrollGateway, type SocketDriver } from "./helpers";
import { captureRelayClockOwner, pinRelayClock } from "./relay-clock";

// Workerd exposes SELF through a proxy. Give these tests a spyable fetch
// while forwarding unmocked calls to the actual service binding.
vi.mock("cloudflare:test", async importOriginal => {
  const actual = await importOriginal<typeof import("cloudflare:test")>();
  return {
    ...actual,
    SELF: {
      fetch: (...args: Parameters<typeof actual.SELF.fetch>) => actual.SELF.fetch(...args),
      connect: (...args: Parameters<typeof actual.SELF.connect>) => actual.SELF.connect(...args),
    },
  };
});

const keys = JSON.stringify({ active: "k1", keys: { k1: btoa("x".repeat(32)) } });
const sockets: SocketDriver[] = [];
const ownedFixtures = new Set<Promise<unknown>>();
afterEach(async () => {
  // Vitest runs afterEach before onTestFinished: join original native work before
  // restoring global mocks. Its original errors are propagated by the test or
  // its registered finish hook, including timeout/cancellation outcomes.
  await Promise.all(ownedFixtures);
  ownedFixtures.clear();
  for (const socket of sockets.splice(0)) socket.close();
  vi.restoreAllMocks();
});

async function fixture(ownSocket?: (socket: SocketDriver) => void, signal?: AbortSignal) {
  const gateway = await enrollGateway(undefined, undefined, undefined, signal);
  const deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  await gateway.stub.registerPushToken({ ...gateway.access, deviceId, provider: "fcm", token: "c123456789012345678901" });
  const binding = { ...env, RELAY_PREVIEW_KEYS: keys };
  async function setKeys(value: string) {
    binding.RELAY_PREVIEW_KEYS = value;
    await runInDurableObject(gateway.stub, (instance) => {
      Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), RELAY_PREVIEW_KEYS: value });
    });
  }
  await setKeys(keys);
  const worker = createRelayWorker(async (request) => request.headers.get("authorization") === "Bearer test"
    ? { ok: true, account: { accountId: gateway.accountId } }
    : { ok: false, status: 401, code: "unauthorized" });
  const origin = `https://relay.test/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}`;
  const ip = fixtureClientIp(gateway.accountId);
  async function request(path: string, method: string, authorization: string, requestBinding = binding) {
    signal?.throwIfAborted();
    return worker.fetch(new Request(path, { method, signal, headers: { authorization, "cf-connecting-ip": ip } }), requestBinding);
  }
  const mint = () => request(`${origin}/preview-credential`, "POST", "Bearer test");
  const minted = await mint();
  expect(minted.status).toBe(200);
  const body = await minted.json() as { credential: string; expiresAt: number };
  expect(Object.keys(body).sort()).toEqual(["credential", "expiresAt"]);
  expect(body.credential.length).toBeLessThanOrEqual(512);
  const expiry = await runInDurableObject(gateway.stub, (_i, s) =>
    s.storage.sql.exec<{ expires_at: number }>("SELECT expires_at FROM devices WHERE device_id=?", deviceId).one().expires_at);
  expect(body.expiresAt).toBeLessThanOrEqual(expiry);
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Preview" });
  await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
  signal?.throwIfAborted();
  const socket = await connectStockFixtureHermes(gateway);
  if (!signal) sockets.push(socket);
  ownSocket?.(socket);
  signal?.throwIfAborted();
  socket.send({ type: "hello", platform: "relay", botId: "" });
  await socket.next();
  signal?.throwIfAborted();
  async function emit(action: Record<string, unknown> = { op: "send", content: "The answer" }) {
    socket.send({ type: "outbound", requestId: crypto.randomUUID().replaceAll("-", ""), action: { chat_id: channel.channelId, ...action } });
    expect(await socket.next()).toMatchObject({ result: { success: true } });
    return runInDurableObject(gateway.stub, (_instance, state) =>
      state.storage.sql.exec<{ event_id: string; sequence: number; message_id: string }>("SELECT event_id,sequence,message_id FROM app_events ORDER BY sequence DESC LIMIT 1").one());
  }
  const event = await emit();
  function url(e = event) {
    return `${origin}/notification-preview?channel_id=${channel.channelId}&event_id=${e.event_id}&cursor=${e.sequence}`;
  }
  const fetchPreview = (credential = body.credential, e = event) => request(url(e), "GET", `HermesPreview ${credential}`);
  return { socket, gateway, deviceId, device, binding, worker, origin, ip, request, mint, body, channel, emit, event, url, fetchPreview, setKeys };
}
type Fixture = Awaited<ReturnType<typeof fixture>>;

async function withOwnedPreviewFixture(ctx: TestContext, exercise: (f: Fixture) => Promise<void>) {
  const { signal } = ctx;
  let socket: SocketDriver | undefined;
  const close = () => {
    if (socket?.socket.readyState === WebSocket.OPEN) socket.close();
  };
  signal.addEventListener("abort", close, { once: true });
  const joined = fixtureRpcOutcome(Promise.resolve().then(async () => {
    try {
      signal.throwIfAborted();
      const f = await fixture(acquired => {
        socket = acquired;
        if (signal.aborted) close();
      }, signal);
      signal.throwIfAborted();
      await exercise(f);
    } finally {
      signal.removeEventListener("abort", close);
      close();
    }
  }));
  ctx.onTestFinished(async () => {
    const outcome = await joined;
    if (signal.aborted && "error" in outcome && outcome.error !== signal.reason) throw outcome.error;
  });
  fixtureRpcValue(await joined);
}

async function mutate(f: Fixture, query: string, ...values: SqlStorageValue[]) {
  await runInDurableObject(f.gateway.stub, (_i, state) => { state.storage.sql.exec(query, ...values).toArray(); });
}
async function unauthorized(response: Response) {
  expect(response.status).toBe(401);
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(await response.json()).toEqual({ error: "unauthorized" });
}

async function withPreviewDecryptBarrier(ctx: TestContext, f: Fixture,
  change: (instance: GatewayRelay, state: DurableObjectState) => void | Promise<void>) {
  const joined = fixtureRpcOutcome(runInDurableObject(f.gateway.stub, async (instance, state) => {
    instance.testArmCryptoBarrier("decrypt", { kind: "event", recordId: f.event.event_id });
    // Mutate the live instance here: cached client stubs belong to the test's
    // I/O context. Release follows the finished mutation with no extra RPC.
    const release = () => instance.testReleaseCryptoBarrier();
    ctx.signal.addEventListener("abort", release, { once: true });
    const pending = fixtureRpcOutcome(f.fetchPreview());
    const failures: unknown[] = [];
    let response: Response | undefined;
    try {
      try {
        ctx.signal.throwIfAborted();
        await Promise.race([instance.testWaitForCryptoBarrier(), pending.then(outcome => {
          const early = fixtureRpcValue(outcome);
          throw new Error(`preview_completed_before_decrypt_${early.status}`);
        })]);
        ctx.signal.throwIfAborted();
        await change(instance, state);
      } catch (error) { failures.push(error); }
      finally { release(); }
      try { response = fixtureRpcValue(await pending); }
      catch (error) { failures.push(error); }
      if (failures.length === 1) throw failures[0];
      if (failures.length > 1) throw new AggregateError(failures, "preview_barrier_and_request_failed");
      return response!;
    } finally { ctx.signal.removeEventListener("abort", release); }
  }));
  ownedFixtures.add(joined);
  ctx.onTestFinished(async () => {
    const outcome = await joined;
    if (ctx.signal.aborted) fixtureRpcValue(outcome);
  });
  return fixtureRpcValue(await joined);
}

function fetchPreviewWithFailedAccountLookup(f: Fixture, binding = f.binding) {
  const failLookup = () => { throw new Error("synthetic_internal_failure"); };
  return f.request(f.url(), "GET", `HermesPreview ${f.body.credential}`, {
    ...binding,
    RELAY_ACCOUNT: { getByName: failLookup } as unknown as Env["RELAY_ACCOUNT"],
  });
}

it("mints a preview-only credential and fetches exactly one event without ACK side effects", ctx => withOwnedPreviewFixture(ctx, async f => {
  const before = await runInDurableObject(f.gateway.stub, (_i, s) => ({
    device: s.storage.sql.exec("SELECT * FROM devices").toArray(),
    recipients: s.storage.sql.exec("SELECT * FROM event_recipients").toArray(),
    dispatch: s.storage.sql.exec("SELECT * FROM push_dispatches").toArray(),
  }));
  const response = await f.fetchPreview();
  expect(response.status).toBe(200);
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(await response.json()).toEqual({ eventId: f.event.event_id, class: "final", title: "Preview", sender: "Hermes", text: "The answer", mediaKind: null });
  await runInDurableObject(f.gateway.stub, (_i, s) => {
    expect(s.storage.sql.exec("SELECT * FROM devices").toArray()).toEqual(before.device);
    expect(s.storage.sql.exec("SELECT * FROM event_recipients").toArray()).toEqual(before.recipients);
    expect(s.storage.sql.exec("SELECT * FROM push_dispatches").toArray()).toEqual(before.dispatch);
  });
  for (const [path, method] of [[`${f.origin}/preview-credential`, "POST"], [f.origin, "DELETE"],
    [`${f.origin}/push-token`, "POST"], [`${f.origin}/ack`, "POST"],
    [`https://relay.test/v1/relay/gateways/${f.gateway.gatewayId}/events`, "GET"]]) {
    const denied = await f.request(path!, method!, `HermesPreview ${f.body.credential}`);
    if (path!.endsWith("preview-credential")) {
      expect(denied.headers.get("x-hermes-preview-reason")).toBe("account_inactive");
    }
    await unauthorized(denied);
  }
  const failed = await fetchPreviewWithFailedAccountLookup(f);
  expect(failed.status).toBe(503);
  expect(failed.headers.get("x-hermes-preview-reason")).toBe("internal_error");
}));

it("enrollment cancellation reaches an in-flight redemption", async () => {
  const controller = new AbortController();
  const reason = new Error("synthetic_enrollment_cancelled");
  let enter!: () => void, release!: () => void, finish!: () => void;
  const entered = new Promise<void>(resolve => { enter = resolve; });
  const released = new Promise<void>(resolve => { release = resolve; });
  const finished = new Promise<void>(resolve => { finish = resolve; });
  let redemptionEntered = false;
  let observedAbort: unknown;
  const fetch = vi.spyOn(SELF, "fetch")
    .mockResolvedValueOnce(Response.json({ enrollmentToken: "test-token" }, { status: 201 }))
    .mockImplementationOnce(async (_input, init) => {
      const signal = init?.signal;
      let onAbort!: () => void;
      const aborted = new Promise<never>((_resolve, reject) => {
        onAbort = () => {
          observedAbort = signal?.reason;
          reject(observedAbort);
        };
        signal?.addEventListener("abort", onAbort, { once: true });
      });
      redemptionEntered = true;
      enter();
      try {
        await Promise.race([released, aborted]);
        return new Response(null, { status: 503 });
      } finally {
        signal?.removeEventListener("abort", onAbort);
        finish();
      }
    });
  const enrollment = fixtureRpcOutcome(enrollGateway(undefined, "gw-enrollment-test", undefined, controller.signal));
  try {
    await Promise.race([entered, enrollment.then(() => { throw new Error("redemption_barrier_not_reached"); })]);
    controller.abort(reason);
    expect(observedAbort).toBe(reason);
    const outcome = await enrollment;
    expect("error" in outcome ? outcome.error : undefined).toBe(reason);
    expect(fetch.mock.calls[0]?.[1]?.signal).toBe(controller.signal);
  } finally {
    release();
    await enrollment;
    if (redemptionEntered) await finished;
    fetch.mockRestore();
  }
});

it("enrollment cancellation during token parsing prevents redemption", async () => {
  const controller = new AbortController();
  const reason = new Error("synthetic_token_parsing_cancelled");
  let enter!: () => void, release!: () => void;
  const entered = new Promise<void>(resolve => { enter = resolve; });
  const released = new Promise<void>(resolve => { release = resolve; });
  const token = Response.json({ enrollmentToken: "test-token" }, { status: 201 });
  const read = token.json.bind(token);
  vi.spyOn(token, "json").mockImplementation(async () => {
    enter();
    await released;
    return read();
  });
  const fetch = vi.spyOn(SELF, "fetch")
    .mockResolvedValueOnce(token)
    .mockResolvedValueOnce(new Response(null, { status: 503 }));
  const enrollment = fixtureRpcOutcome(enrollGateway(undefined, "gw-enrollment-test", undefined, controller.signal));
  try {
    await Promise.race([entered, enrollment.then(() => { throw new Error("token_parsing_barrier_not_reached"); })]);
    controller.abort(reason);
    release();
    const outcome = await enrollment;
    expect(fetch).toHaveBeenCalledTimes(1);
    expect("error" in outcome ? outcome.error : undefined).toBe(reason);
  } finally {
    release();
    await enrollment;
    fetch.mockRestore();
  }
});

it("enrollment keeps a redemption response that settles before cancellation", async () => {
  const controller = new AbortController();
  const reason = new Error("synthetic_enrollment_cancelled");
  let entered!: () => void;
  const dispatched = new Promise<void>(resolve => { entered = resolve; });
  const fetch = vi.spyOn(SELF, "fetch").mockImplementationOnce(() => {
    const response = Promise.resolve(new Response(null, { status: 503 }));
    entered();
    return response;
  });
  const token = () => Promise.resolve(Response.json({ enrollmentToken: "test-token" }, { status: 201 }));
  const pending = fixtureRpcOutcome(enrollGateway(undefined, "gw-enrollment-test", token, controller.signal));
  try {
    await Promise.race([dispatched, pending.then(() => { throw new Error("redemption_not_dispatched"); })]);
    controller.abort(reason);
    expect(await pending).toHaveProperty("error.message", "enrollment_failed_503");
  } finally {
    await pending;
    fetch.mockRestore();
  }
});

it("isolates a failing preview lookup from an overlapping enrollment", ctx => withOwnedPreviewFixture(ctx, async f => {
  const accountId = crypto.randomUUID();
  const token = await SELF.fetch("https://relay.test/v1/relay/enrollment-tokens", {
    method: "POST",
    signal: ctx.signal,
    headers: { authorization: `Bearer test-account:${accountId}`, "content-type": "application/json" },
    body: "{}",
  });
  expect(token.status).toBe(201);
  ctx.signal.throwIfAborted();
  let enter!: () => void, unblock!: () => void;
  const entered = new Promise<void>(resolve => { enter = resolve; });
  const released = new Promise<void>(resolve => { unblock = resolve; });
  const directory = {
    getByName: (name: string) => ({
      async getBindingMode(gatewayId: string) {
        enter();
        await released;
        return f.binding.GATEWAY_DIRECTORY.getByName(name).getBindingMode(gatewayId);
      },
    }),
  };
  const pending = fixtureRpcOutcome(fetchPreviewWithFailedAccountLookup(f, {
    ...f.binding, GATEWAY_DIRECTORY: directory as unknown as Env["GATEWAY_DIRECTORY"],
  }));
  ctx.signal.addEventListener("abort", unblock, { once: true });
  try {
    await Promise.race([entered, pending.then(outcome => {
      throw new Error(`preview_completed_before_lookup_barrier_${fixtureRpcValue(outcome).status}`);
    })]);
    ctx.signal.throwIfAborted();
    const enrollment = fixtureRpcOutcome(enrollGateway(accountId, undefined, async () => token, ctx.signal));
    expect(fixtureRpcValue(await enrollment).gatewayId).not.toBe(f.gateway.gatewayId);
  } finally {
    unblock();
    ctx.signal.removeEventListener("abort", unblock);
    await pending;
  }
  const failed = fixtureRpcValue(await pending);
  expect(failed.status).toBe(503);
  expect(failed.headers.get("x-hermes-preview-reason")).toBe("internal_error");
}));

it.each([
  ["revoked device", "UPDATE devices SET revoked_at=1"],
  ["expired device", "UPDATE devices SET expires_at=1"],
  ["missing device", "DELETE FROM devices"],
  ["device generation", "UPDATE devices SET device_generation='other'"],
  ["push revision", "UPDATE devices SET push_revision=push_revision+1"],
  ["missing push", "DELETE FROM device_push_registrations"],
  ["push row revision", "UPDATE device_push_registrations SET token_revision=token_revision+1"],
  ["account", "UPDATE gateway_meta SET account_id='other'"],
  ["account generation", "UPDATE gateway_meta SET account_generation='other'"],
  ["gateway generation", "UPDATE gateway_meta SET gateway_generation='other'"],
  ["gateway deleted", "UPDATE gateway_meta SET state='TOMBSTONED'"],
])("uniformly rejects %s", async (_name, sql) => {
  const f = await fixture();
  await mutate(f, sql);
  const response = await f.fetchPreview();
  if (["account", "account generation", "gateway generation"].includes(_name)) {
    expect(response.status).toBe(503);
    expect(response.headers.get("x-hermes-preview-reason")).toBe("operation_unavailable");
  } else {
    if (_name === "push revision" || _name === "push row revision")
      expect(response.headers.get("x-hermes-preview-reason")).toBe("push_revision_changed");
    await unauthorized(response);
  }
});

it.each([
  ["missing recipient", "DELETE FROM event_recipients"],
  ["wrong recipient generation", "UPDATE event_recipients SET device_generation='other'"],
  ["acknowledged", "UPDATE event_recipients SET acknowledged=1"],
  ["expired event", "UPDATE app_events SET expires_at=1"],
  ["expired dispatch", "UPDATE push_dispatches SET expires_at=1"],
  ["missing dispatch", "DELETE FROM push_dispatches"],
  ["missing channel", "DELETE FROM channels"],
  ["unknown event kind", "UPDATE app_events SET event_type='unknown'"],
])("shows nothing for %s", async (_name, sql) => {
  const f = await fixture();
  await mutate(f, sql);
  const logs = _name === "acknowledged" ? vi.spyOn(console, "log") : null;
  const response = await f.fetchPreview();
  expect(response.status).toBe(204);
  const expected = ({ "missing recipient": "recipient_missing", "wrong recipient generation": "generation_changed",
    acknowledged: "recipient_acked", "expired event": "event_expired", "expired dispatch": "dispatch_expired",
    "missing dispatch": "dispatch_missing", "missing channel": "channel_missing", "unknown event kind": "event_ineligible" } as Record<string, string>)[_name];
  expect(response.headers.get("x-hermes-preview-reason")).toBe(expected);
  if (logs !== null) expect(logs).toHaveBeenCalledWith(JSON.stringify({
    kind: "hermes_preview_refusal", route: "notification", reason: expected, status: 204,
  }));
  expect(await response.text()).toBe("");
});

it.each([
  { op: "send", content: "Answer", metadata: { notify: false } },
  { op: "send", content: "📚 Listing skills" },
  { op: "send", content: "📚 Listing skills", metadata: { notify: true } },
  { op: "send", content: "⏳ Working — please wait", metadata: { job_id: "job" } },
])("keeps silent/tool/lifecycle content generic: %j", async (action) => {
  const f = await fixture();
  const event = await f.emit(action);
  await runInDurableObject(f.gateway.stub, (instance) => {
    instance["backfillPushDeliveries"](Date.now(), f.deviceId);
  });
  const response = await f.fetchPreview(f.body.credential, event);
  expect(response.status).toBe(204);
});

it("keeps edits and app-to-Hermes events generic", async () => {
  const f = await fixture();
  const edit = await f.emit({ op: "edit", message_id: f.event.message_id, content: "Edited" });
  expect((await f.fetchPreview(f.body.credential, edit)).status).toBe(204);
  const sent = await f.gateway.stub.submitUserMessage({ ...f.gateway.access, channelId: f.channel.channelId,
    clientMessageId: "own", text: "Owner text" });
  const own = await runInDurableObject(f.gateway.stub, (_i, s) =>
    s.storage.sql.exec<{ event_id: string; sequence: number; message_id: string }>("SELECT event_id,sequence,message_id FROM app_events WHERE event_id=?", sent.eventId).one());
  expect((await f.fetchPreview(f.body.credential, own)).status).toBe(204);
});

it("requires all three wake identifiers to agree", async () => {
  const f = await fixture();
  for (const url of [f.url().replace(f.event.event_id, crypto.randomUUID()),
    f.url().replace(f.channel.channelId, crypto.randomUUID()), f.url().replace(/cursor=\d+/, "cursor=999")]) {
    const mismatch = await f.request(url, "GET", `HermesPreview ${f.body.credential}`);
    expect(mismatch.status).toBe(204);
    expect(mismatch.headers.get("x-hermes-preview-reason")).toBe(url.includes("cursor=999") ? "event_missing" : "event_mismatch");
  }
  for (const suffix of ["&cursor=1", "&credential=secret"]) {
    const invalid = await f.request(f.url() + suffix, "GET", `HermesPreview ${f.body.credential}`);
    expect(invalid.status).toBe(400);
    expect(invalid.headers.get("x-hermes-preview-reason")).toBe("invalid_request");
  }
  await unauthorized(await f.request(f.url(), "GET", "Bearer test"));
  await unauthorized(await f.request(f.url().replace(f.deviceId, crypto.randomUUID()), "GET", `HermesPreview ${f.body.credential}`));
  const other = await enrollGateway();
  await unauthorized(await f.request(f.url().replace(f.gateway.gatewayId, other.gatewayId), "GET", `HermesPreview ${f.body.credential}`));
});

it("preserves overlap during key rotation and rejects retired or changed keys", async () => {
  const f = await fixture();
  const next = { active: "k2", keys: { k1: btoa("x".repeat(32)), k2: btoa("y".repeat(32)) } };
  await f.setKeys(JSON.stringify(next));
  expect((await f.fetchPreview()).status).toBe(200);
  const newer = await (await f.mint()).json() as { credential: string };
  expect(newer.credential.startsWith("1.k2.")).toBe(true);
  await f.setKeys(JSON.stringify({ active: "k2", keys: { k2: next.keys.k2 } }));
  await unauthorized(await f.fetchPreview());
  expect((await f.fetchPreview(newer.credential)).status).toBe(200);
  await f.setKeys(JSON.stringify({ active: "k2", keys: { k2: btoa("z".repeat(32)) } }));
  await unauthorized(await f.fetchPreview(newer.credential));
});

it("holds only the preview event when other decrypts run first", async () => {
  const f = await fixture();
  // Sending again in the same channel supersedes its old preview dispatch.
  const otherChannel = await f.gateway.stub.createChannel({ ...f.gateway.access, displayName: "Other preview" });
  const other = await f.emit({ op: "send", chat_id: otherChannel.channelId, content: "Another answer" });
  await runInDurableObject(f.gateway.stub, async (instance) => {
    instance.testArmCryptoBarrier("decrypt", { kind: "event", recordId: f.event.event_id });
    const entered = instance.testWaitForCryptoBarrier().then(() => "barrier_entered" as const);
    const registration = fixtureRpcOutcome(instance.testReadPushRegistration({ ...f.gateway.access, deviceId: f.deviceId }));
    let message: ReturnType<typeof fixtureRpcOutcome<string>> | undefined;
    let otherPreview: ReturnType<typeof fixtureRpcOutcome<Response>> | undefined;
    let preview: ReturnType<typeof fixtureRpcOutcome<Response>> | undefined;
    try {
      const first = await Promise.race([registration, entered]);
      if (first === "barrier_entered") throw new Error("push_decrypt_entered_preview_barrier");
      expect(fixtureRpcValue(first)).toMatchObject({ provider: "fcm", tokenRevision: 1 });
      message = fixtureRpcOutcome(instance.testReadMessageContent({ access: f.gateway.access,
        channelId: f.channel.channelId, messageId: f.event.message_id }));
      const second = await Promise.race([message, entered]);
      if (second === "barrier_entered") throw new Error("message_decrypt_entered_preview_barrier");
      expect(fixtureRpcValue(second)).toBe("The answer");
      otherPreview = fixtureRpcOutcome(f.request(f.url(other).replace(f.channel.channelId, otherChannel.channelId),
        "GET", `HermesPreview ${f.body.credential}`));
      const third = await Promise.race([otherPreview, entered]);
      if (third === "barrier_entered") throw new Error("other_event_entered_preview_barrier");
      expect(fixtureRpcValue(third).status).toBe(200);
      preview = fixtureRpcOutcome(f.fetchPreview());
      expect(await Promise.race([entered, preview])).toBe("barrier_entered");
    } finally {
      instance.testReleaseCryptoBarrier();
      fixtureRpcValue(await registration);
      if (message !== undefined) fixtureRpcValue(await message);
      if (otherPreview !== undefined) fixtureRpcValue(await otherPreview);
      if (preview !== undefined) expect(fixtureRpcValue(await preview).status).toBe(200);
    }
  });
});

it.for([
  ["push removal", "DELETE FROM device_push_registrations", 401],
  ["generation change", "UPDATE devices SET device_generation='other'", 401],
  ["expiry", "UPDATE devices SET expires_at=1", 401],
  ["acknowledgement", "UPDATE event_recipients SET acknowledged=1", 204],
  ["recipient removal", "DELETE FROM event_recipients", 204],
  ["event expiry", "UPDATE app_events SET expires_at=1", 204],
  ["dispatch expiry", "UPDATE push_dispatches SET expires_at=1", 204],
] as const)("rechecks %s during decrypt", async ([_name, sql, status], ctx) => {
  const f = await fixture();
  const response = await withPreviewDecryptBarrier(ctx, f, (_instance, state) => {
    state.storage.sql.exec(sql).toArray();
  });
  expect(response.status).toBe(status);
});

it.for(["pause", "account deletion", "terminal purge", "key retirement"])("fences %s during decrypt", async (kind, ctx) => {
  const f = await fixture();
  const response = await withPreviewDecryptBarrier(ctx, f, async (instance) => {
    if (kind === "pause") {
      expect(instance.changeOperation({ identity: { kind: "gateway", ...f.gateway.access },
        operationId: crypto.randomUUID(), targetBindingHash: "a".repeat(64), planHash: "b".repeat(64),
        expectedRevision: 0, action: "pause" })).toMatchObject({ ok: true });
    } else if (kind === "terminal purge") {
      expect(await instance.purge(f.gateway.access)).toBe(true);
    } else if (kind === "key retirement") {
      const retired = JSON.stringify({ active: "k2", keys: { k2: btoa("y".repeat(32)) } });
      f.binding.RELAY_PREVIEW_KEYS = retired;
      Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), RELAY_PREVIEW_KEYS: retired });
    } else {
      await runInDurableObject(env.RELAY_ACCOUNT.getByName(f.gateway.accountId), (_i, s) => {
        s.storage.sql.exec("UPDATE account_meta SET state='DELETING'");
      });
    }
  });
  expect(response.status).toBe(kind === "key retirement" || kind === "pause" ? 503 : 401);
});

it("reports a preview that returns before decrypt without waiting for the barrier", async (ctx) => {
  const f = await fixture();
  await mutate(f, "DELETE FROM event_recipients");
  const change = vi.fn(async () => {});
  await expect(withPreviewDecryptBarrier(ctx, f, change)).rejects.toThrow("preview_completed_before_decrypt_204");
  expect(change).not.toHaveBeenCalled();
});

it("releases and joins the preview when the fenced change fails", async (ctx) => {
  const f = await fixture();
  await expect(withPreviewDecryptBarrier(ctx, f, async () => {
    throw new Error("synthetic_fence_change_failed");
  })).rejects.toThrow("synthetic_fence_change_failed");
  expect((await f.fetchPreview()).status).toBe(200);
});

it("caps title and text, keeps sender bounded, and exposes no media details", async () => {
  const f = await fixture();
  await mutate(f, "UPDATE channels SET display_name=?", "😀".repeat(100));
  const event = await f.emit({ op: "send", content: "😀".repeat(150) });
  const response = await f.fetchPreview(f.body.credential, event);
  const raw = await response.text();
  expect(new TextEncoder().encode(raw).length).toBeLessThanOrEqual(4096);
  const body = JSON.parse(raw);
  expect(body.title).toBe("😀".repeat(40));
  expect(body.text).toBe("😀".repeat(80));
  expect(body.sender.length).toBeLessThanOrEqual(40);
  for (const kind of ["image", "video", "audio", "voice", "document"] as const) {
    const result = notificationPreview("event", "title", { storageVersion: 2, contentKind: "media",
      caption: "private caption", fallbackText: "private filename", rich: { textFormat: "plain", replyToMessageId: null, reactions: [] },
      media: { mediaId: "private-id", kind, mime: "private-mime", filename: "private-file", size: 1, sha256: "private-hash" } });
    expect(result).toEqual({ eventId: "event", class: "final", title: "title", sender: "Hermes", text: null, mediaKind: kind });
  }
});

type RateClock = Awaited<ReturnType<typeof pinRelayClock>>;
type ClockStubs = Parameters<typeof pinRelayClock>[2];

async function withOwnedRateFixture(ctx: TestContext,
  exercise: (f: Fixture, pinClock: (at: number, stubs: ClockStubs) => Promise<RateClock>) => Promise<void>) {
  let socket: SocketDriver | undefined;
  let clock: RateClock | undefined;
  let clockStubs: ClockStubs = [];
  const run = async () => {
    const failures: unknown[] = [];
    try {
      const f = await fixture(owner => { socket = owner; });
      ctx.signal.throwIfAborted();
      await exercise(f, async (at, stubs) => {
        // Register every clock target before the first native setup await.
        clockStubs = stubs;
        clock = await pinRelayClock(owner, at, stubs);
        ctx.signal.throwIfAborted();
        return clock;
      });
    } catch (error) { failures.push(error); }
    let restoreRemainingClocks = clock === undefined;
    if (clock !== undefined) {
      try { await clock.restore(); }
      catch (error) { failures.push(error); restoreRemainingClocks = true; }
    }
    if (restoreRemainingClocks) {
      // A rejected setup/restore still owns each already-pinned isolate.
      // Continue all remaining cleanup while retaining the original failure.
      // The Worker mock is restored by afterEach only after this run joins.
      for (const stub of [...clockStubs].reverse()) {
        try {
          await runInDurableObject(stub, (instance) => {
            const prior = Reflect.get(instance, "__testClockOriginalNow") as (() => number) | undefined;
            if (prior !== undefined) Date.now = prior;
            Reflect.deleteProperty(instance, "__testClockOriginalNow");
          });
        } catch (error) { failures.push(error); }
      }
    }
    if (socket !== undefined) {
      const index = sockets.indexOf(socket);
      if (index !== -1) sockets.splice(index, 1);
      let timer: ReturnType<typeof setTimeout> | undefined;
      try {
        if (socket.socket.readyState === WebSocket.OPEN) socket.close();
        // Reciprocal gateway Close follows its original maintenance join.
        await Promise.race([socket.closed(), new Promise<never>((_resolve, reject) => {
          timer = setTimeout(() => reject(new Error("fixture_socket_close_unknown")), 2000);
        })]);
      } catch (error) { failures.push(error); }
      finally { if (timer !== undefined) clearTimeout(timer); }
    }
    if (failures.length === 1) throw failures[0];
    if (failures.length > 1) throw new AggregateError(failures, "preview_fixture_original_and_cleanup_failures");
  };
  ctx.onTestFinished(async () => {
    const outcome = await joined;
    if (ctx.signal.aborted) fixtureRpcValue(outcome);
  });
  const owner = captureRelayClockOwner(ctx);
  const joined = fixtureRpcOutcome(run());
  ownedFixtures.add(joined);
  fixtureRpcValue(await joined);
}

async function fillActualAbuseBuckets(ctx: TestContext,
  stubs: DurableObjectStub<import("../src/abuse-guard").AbuseGuard>[], limit: number, windowMs: number) {
  for (const stub of stubs) {
    ctx.signal.throwIfAborted();
    // One native callback per real bucket. Every production consume retains
    // its own transaction/commit and is fully awaited before the next call.
    await runInDurableObject(stub, async (instance) => {
      for (let n = 0; n < limit; n++) {
        ctx.signal.throwIfAborted();
        expect(await instance.consume({ limit, windowMs })).toEqual({ allowed: true, retryAfter: 0 });
      }
    });
  }
  ctx.signal.throwIfAborted();
}

// Alone: under 5 s on the gate runner (#1992), 7.6 s at best on a disk-backed sandbox. 30 s is headroom for full-list load at VITEST_MAX_WORKERS=2.
it("rate limits before account or gateway storage", async (ctx) => {
  await withOwnedRateFixture(ctx, async (f, pinClock) => {
    const names = await deriveAbuseBucketNames(selectAbuseBucketKeys(f.binding), "app_auth", f.ip);
    const stubs = names.map((name) => env.ABUSE_GUARD.getByName(name));
    const minute = Math.ceil(Date.now() / PRE_AUTH_RATE_WINDOW_MS) * PRE_AUTH_RATE_WINDOW_MS;
    const clock = await pinClock(minute + 1_000, [f.gateway.stub, ...stubs]);
    // Fill the real ingress bucket. No account/gateway call may follow denial.
    await fillActualAbuseBuckets(ctx, stubs, PRE_AUTH_RATE_LIMIT, PRE_AUTH_RATE_WINDOW_MS);
    const account = vi.spyOn(f.binding.RELAY_ACCOUNT, "getByName");
    const gateway = vi.spyOn(f.binding.GATEWAY_RELAY, "getByName");
    const limited = await f.fetchPreview();
    expect(limited.status).toBe(429);
    expect(limited.headers.get("x-hermes-preview-reason")).toBe("rate_limited");
    expect(account).not.toHaveBeenCalled();
    expect(gateway).not.toHaveBeenCalled();
    ctx.signal.throwIfAborted();
    await clock.set(minute + PRE_AUTH_RATE_WINDOW_MS + 1);
    ctx.signal.throwIfAborted();
    expect((await f.fetchPreview()).status).toBe(200);
  });
}, 30_000);

it.for(["account", "device"])("rate limits a verified %s independently of IP", async (kind, ctx) => {
  await withOwnedRateFixture(ctx, async (f, pinClock) => {
    const subject = kind === "account" ? `preview-account:${f.gateway.accountId}`
      : `preview-device:${f.gateway.accountId}:${f.gateway.gatewayId}:${f.deviceId}`;
    const limit = kind === "account" ? 240 : 60;
    const names = await deriveAbuseBucketNames(selectAbuseBucketKeys(f.binding), "app_auth", subject);
    const stubs = names.map((name) => env.ABUSE_GUARD.getByName(name));
    const minute = Math.ceil(Date.now() / 60_000) * 60_000;
    const clock = await pinClock(minute + 1_000, [f.gateway.stub, ...stubs]);
    await fillActualAbuseBuckets(ctx, stubs, limit, 60_000);
    const limited = await f.fetchPreview();
    expect(limited.status).toBe(429);
    expect(limited.headers.get("x-hermes-preview-reason")).toBe("rate_limited");
    ctx.signal.throwIfAborted();
    await clock.set(minute + 60_001);
    ctx.signal.throwIfAborted();
    expect((await f.fetchPreview()).status).toBe(200);
  });
});

it("measures both objects for a full preview route with 1500 retained events", async () => {
  const f = await fixture();
  let accountRows = 0;
  const accountQueries = new Map<string, number>();
  const account = env.RELAY_ACCOUNT.getByName(f.gateway.accountId);
  let restoreAccount = () => {};
  await runInDurableObject(account, (_instance, state) => {
    const sql = state.storage.sql;
    const exec = sql.exec;
    sql.exec = function<T extends Record<string, SqlStorageValue>>(query: string, ...values: SqlStorageValue[]) {
      return observeSqlCursor(exec.call(sql, query, ...values) as SqlStorageCursor<T>, (delta) => {
        accountRows += delta;
        accountQueries.set(query, (accountQueries.get(query) ?? 0) + delta);
      }, () => { throw new Error("measurement incomplete"); });
    };
    restoreAccount = () => { sql.exec = exec; };
  });
  const measured = await runInDurableObject(f.gateway.stub, async (instance, state) => {
    const sql = state.storage.sql;
    const prefix = "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<1500)";
    sql.exec(`${prefix} INSERT INTO app_events
      (event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
      SELECT 'seed-'||x,?,'message_created',?,'seed-'||x,'hermes_to_app',2,1,zeroblob(12),zeroblob(16),?,1,1 FROM n`, Date.now(), f.channel.channelId, Date.now() + 86_400_000);
    sql.exec(`${prefix} INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
      SELECT x+1,?,0,? FROM n`, f.deviceId, f.device.deviceGeneration);
    sql.exec(`${prefix} INSERT INTO push_dispatches(sequence,payload_json,expires_at) SELECT x+1,'{}',? FROM n`, Date.now() + 86_400_000);
    const exec = sql.exec;
    let rows = 0;
    const gatewayQueries = new Map<string, number>();
    sql.exec = function<T extends Record<string, SqlStorageValue>>(query: string, ...values: SqlStorageValue[]) {
      expect(query).not.toMatch(/COUNT\(\*\)/i);
      const cursor = exec.call(sql, query, ...values) as SqlStorageCursor<T>;
      return observeSqlCursor(cursor, (delta) => { rows += delta; gatewayQueries.set(query, (gatewayQueries.get(query) ?? 0) + delta); }, () => { throw new Error("measurement incomplete"); });
    };
    const purge = vi.spyOn(instance as unknown as { purgeExpiredRows: () => void }, "purgeExpiredRows");
    try {
      const response = await f.fetchPreview();
      expect(response.status).toBe(200);
      expect((await response.json() as { text: string }).text).toBe("The answer");
      expect(purge).not.toHaveBeenCalled();
      console.log(JSON.stringify({ kind: "preview_read_budget", gatewayRows: rows, gatewayQueries: [...gatewayQueries], accountRows, accountQueries: [...accountQueries] }));
      return rows;
    } finally { sql.exec = exec; purge.mockRestore(); restoreAccount(); }
  });
  expect(accountRows).toBeGreaterThan(0);
  expect(accountRows).toBeLessThanOrEqual(100);
  expect(measured).toBeGreaterThan(0);
  expect(measured).toBeLessThan(120);
  // Measured 2026-09-19: gateway 85 + account 68 = 153 rows on a seeded
  // gateway. 54 of the account rows are that object's per-request schema
  // checks, which every account route pays (tracked separately); the
  // `reservations` lookup is bounded by MAX_GATEWAYS_PER_ACCOUNT. A preview is
  // fetched once per notification, so ~150 rows is acceptable. The bound
  // still fails on any table scan (thousands of rows on this fixture).
  expect(measured + accountRows).toBeLessThan(200);
});

it("projects a stored prompt as needs_input", async () => {
  const f = await fixture();
  const event = await f.emit({ op: "prompt", content: "May I?", prompt_kind: "approval", prompt_id: "a1b2c3.1234abcd",
    options: [{ id: "once", label: "Allow Once", style: "primary" }, { id: "deny", label: "Deny", style: "danger" }],
    reply_to: null, metadata: {} });
  const response = await f.fetchPreview(f.body.credential, event);
  expect(response.status).toBe(200);
  expect(await response.json()).toMatchObject({ class: "needs_input", eventId: event.event_id, mediaKind: null });
});

it.each(["image", "video", "audio", "voice", "document"] as const)("decrypts stored %s but returns only its media kind", async (kind) => {
  const f = await fixture();
  await runInDurableObject(f.gateway.stub, async (_i, s) => {
    const row = s.storage.sql.exec<{ created_at: number; expires_at: number; revision: number }>(
      "SELECT created_at,expires_at,revision FROM app_events WHERE sequence=?", f.event.sequence).one();
    const payload = { storageVersion: 2, contentKind: "media", caption: "Secret caption",
      fallbackText: "Secret caption", rich: { textFormat: "plain", replyToMessageId: null, reactions: [] },
      media: { mediaId: crypto.randomUUID(), kind, mime: { image: "image/png", video: "video/mp4", audio: "audio/mpeg", voice: "audio/ogg", document: "application/pdf" }[kind], filename: "secret.txt", size: 1, sha256: "a".repeat(64) } };
    const sealed = await encryptContent(JSON.stringify(payload), {
      ...f.gateway.access, kind: "event", recordId: f.event.event_id,
      direction: "hermes_to_app", channelId: f.channel.channelId, messageId: f.event.message_id,
      eventType: "message_created", createdAt: row.created_at, expiresAt: row.expires_at, revision: row.revision,
    }, env, "media_payload_v1");
    s.storage.sql.exec("UPDATE app_events SET aad_version=?,key_version=?,nonce=?,ciphertext=? WHERE sequence=?",
      sealed.aadVersion, sealed.keyVersion, sealed.nonce, sealed.ciphertext, f.event.sequence);
  });
  const response = await f.fetchPreview();
  expect(response.status).toBe(200);
  expect(await response.json()).toEqual({ eventId: f.event.event_id, class: "final", title: "Preview", sender: "Hermes", text: null, mediaKind: kind });
});

it("limits mint lifetime and needs both device and push registration", async () => {
  const f = await fixture();
  const now = Date.now();
  await mutate(f, "UPDATE devices SET expires_at=?", now + 60 * 86_400_000);
  const minted = await (await f.mint()).json() as { expiresAt: number };
  expect(minted.expiresAt).toBeGreaterThanOrEqual(now + 28 * 86_400_000);
  expect(minted.expiresAt).toBeLessThanOrEqual(Date.now() + 28 * 86_400_000);
  await f.gateway.stub.revokePushToken({ ...f.gateway.access, deviceId: f.deviceId });
  await unauthorized(await f.mint());
  await unauthorized(await f.fetchPreview());
});

it("never accepts a malformed, tampered, expired or oversized credential", async () => {
  const f = await fixture();
  const parts = f.body.credential.split(".");
  for (const [index, credential] of ["", "x".repeat(513), `2.${parts.slice(1).join(".")}`,
    f.body.credential.replace(parts[2]!, crypto.randomUUID()),
    f.body.credential.replace(parts[3]!, "1"),
    f.body.credential.replace(parts[3]!, String(Date.now() + 29 * 86_400_000)),
    f.body.credential.slice(0, -43) + "A".repeat(43)].entries()) {
    const denied = await f.fetchPreview(credential);
    expect(denied.headers.get("x-hermes-preview-reason")).toBe(
      index === 0 ? "credential_missing" : index === 4 ? "credential_expired" :
      index === 3 || index === 6 ? "signature_invalid" : "credential_invalid");
    await unauthorized(denied);
  }
});

// Alone: under 5 s on the gate runner (#1992), 6.5 s and 3.8 s at best on a disk-backed sandbox. 30 s is headroom for full-list load at VITEST_MAX_WORKERS=2.
it.each(["paused", "quarantine"])("keeps the deployment %s fence", async (mode) => {
  const f = await fixture();
  const response = await f.worker.fetch(new Request(f.url(), {
    headers: { authorization: `HermesPreview ${f.body.credential}` },
  }), { ...f.binding, RELAY_OPERATIONS_MODE: mode });
  expect(response.status).toBe(503);
  expect(response.headers.get("x-hermes-preview-reason")).toBe("operation_unavailable");
}, 30_000);


it("rejects fake MACs before ownership or query checks", async () => {
  const f = await fixture();
  const fake = f.body.credential.slice(0, -43) + "A".repeat(43);
  const responses = [];
  const account = vi.spyOn(f.binding.RELAY_ACCOUNT, "getByName");
  const gateway = vi.spyOn(f.binding.GATEWAY_RELAY, "getByName");
  for (const unknown of [false, true]) for (const query of [false, true]) {
    const url = (query ? f.url() : `${f.origin}/notification-preview`)
      .replace(f.gateway.gatewayId, unknown ? `gw-${"a".repeat(64)}` : f.gateway.gatewayId);
    const token = unknown ? fake.replace(f.gateway.accountId, crypto.randomUUID()) : fake;
    const response = await f.request(url, "GET", `HermesPreview ${token}`);
    responses.push({ status: response.status, headers: [...response.headers], body: await response.text() });
  }
  expect(responses[0]!.status).toBe(401);
  for (const response of responses) expect(response).toEqual(responses[0]);
  expect(account).not.toHaveBeenCalled();
  expect(gateway).not.toHaveBeenCalled();
});

it.each(["approval", "clarify"])("returns only the %s question", async (kind) => {
  const f = await fixture();
  const event = await f.emit({ op: "prompt", content: "May I?", prompt_kind: kind, prompt_id: "a1b2c3.1234abcd",
    options: kind === "clarify" ? [{ id: "c0", label: "First" }, { id: "other", label: "✏️ Other (type your answer)" }] : [{ id: "once", label: "Allow Once", style: "primary" }, { id: "deny", label: "Deny", style: "danger" }],
    reply_to: null, metadata: {} });
  const response = await f.fetchPreview(f.body.credential, event);
  expect(response.status).toBe(200);
  expect((await response.json() as { text: string }).text).toBe("May I?");
});

it("never writes gateway KV while a preview is decrypting", async (ctx) => {
  const f = await fixture();
  const snapshotState = (s: DurableObjectState) => ({
    kv: [...s.storage.kv.list()],
    sql: s.storage.sql.exec<{ name: string }>("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT GLOB '_cf_*'").toArray()
      .map(({ name }) => [name, s.storage.sql.exec(`SELECT * FROM "${name.replaceAll('"', '""')}"`).toArray()]),
  });
  const snapshot = () => runInDurableObject(f.gateway.stub, (_i, s) => snapshotState(s));
  const before = await snapshot();
  let during;
  const response = await withPreviewDecryptBarrier(ctx, f, (_instance, state) => { during = snapshotState(state); });
  expect(response.status).toBe(200);
  expect(during).toEqual(before);
  expect(await snapshot()).toEqual(before);
});


it.each(["preview-credential", "notification-preview"])("handles HEAD and OPTIONS on %s", async (endpoint) => {
  const f = await fixture();
  for (const method of ["HEAD", "OPTIONS"]) {
    const response = await f.request(`${f.origin}/${endpoint}`, method, "Bearer test");
    expect(response.status).toBe(405);
    expect(response.headers.get("x-hermes-preview-reason")).toBe("method_not_allowed");
    expect(response.headers.get("allow")).toBe(endpoint === "preview-credential" ? "POST" : "GET");
    expect(await response.text()).toBe(method === "HEAD" ? "" : '{"error":"method_not_allowed"}');
  }
});


it("checks live device bindings before reporting malformed queries", async () => {
  const f = await fixture();
  await mutate(f, "DELETE FROM device_push_registrations");
  await unauthorized(await f.request(`${f.origin}/notification-preview`, "GET", `HermesPreview ${f.body.credential}`));
});
