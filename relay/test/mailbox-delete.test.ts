// SPDX-License-Identifier: MIT
import { env, SELF, runInDurableObject, evictDurableObject } from "cloudflare:test";
import { expect, test, vi } from "vitest";
import { canonical, C, digest, randomHex, type AuthChallenge } from "../src/mailbox/wire";
import { SqlMailboxStorage } from "../src/mailbox/storage";
import { fixture, signature, type Identity } from "./mailbox-fixture";
import { SocketDriver } from "./helpers";
import { setCloudMode } from "./cloud-mode-fixture";

async function hosted() {
  const f = await fixture(), stub = env.GATEWAY_RELAY.getByName(f.binding);
  await stub.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  await setCloudMode(stub, "off");
  async function connect(who: Identity) {
    const response = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${who.device.id}`, { headers: { upgrade: "websocket" } });
    expect(response.status).toBe(101); response.webSocket!.accept();
    const socket = new SocketDriver(response.webSocket!);
    const challenge = await socket.next() as { body: AuthChallenge };
    socket.socket.send(canonical({ type: "auth", provider: "device-key", challenge: challenge.body, token: null, signature: await signature(who.signing, "transport-auth", challenge.body) }));
    expect(await socket.next()).toMatchObject({ type: "authenticated" });
    return socket;
  }
  const registration = await connect(f.connector);
  registration.socket.send(canonical({ type: "register", list: f.list }));
  await registration.closed();
  async function deletion(changes: Record<string, unknown> = {}, signer = f.owner) {
    const body = { binding: f.binding, epoch: 1, list_hash: await digest(C(f.list)), time: Date.now(), nonce: randomHex(16), ...changes };
    return { type: "binding_delete", body, signature: await signature(signer.signing, "binding-delete", body) };
  }
  return { ...f, stub, connect, deletion };
}

test("owner delete erases targets, list, ciphertext and witness; only exact authenticated receipt retries survive", async () => {
  const f = await hosted(), phone = await f.connect(f.a), connector = await f.connect(f.connector);
  phone.socket.send(canonical({ type: "push_target", body: { target: { provider: "fcm", fid: "cAAAAAAAAAAAAAAAAAAAAA" } } }));
  expect(await phone.next()).toEqual({ type: "push_target_ok" });
  connector.socket.send(canonical({ type: "publish", envelope: await f.envelope() }));
  expect(await connector.next()).toMatchObject({ type: "stored" });
  await runInDurableObject(f.stub, (_instance, state) => {
    const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
    store.put("witness:v1:head", { through: 1, hash: "11".repeat(32) });
  });
  const frame = await f.deletion();
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    phone.socket.send(canonical(frame));
    expect(await phone.next()).toEqual({ type: "binding_delete_ok" });
    phone.socket.send(canonical(frame));
    expect(await phone.next()).toEqual({ type: "binding_delete_ok" });
    phone.close(); await phone.closed(); await connector.closed();
    await evictDurableObject(f.stub);
    const retry = await f.connect(f.a);
    retry.socket.send(canonical(frame));
    expect(await retry.next()).toEqual({ type: "binding_delete_ok" });
    retry.socket.send(canonical(await f.deletion()));
    expect(await retry.next()).toEqual({ type: "error", code: "delete_replayed" });
    retry.socket.send(canonical({ type: "fetch", epoch: 1, sender: f.connector.device.id, after: 0, limit: 10 }));
    expect(await retry.next()).toEqual({ type: "error", code: "forbidden" });
    await retry.closed();
    await runInDurableObject(f.stub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.scan("", 1000)).toEqual([{ key: "deleted", value: true }]);
      const receipt = state.storage.kv.get<Record<string, unknown>>("mailbox-delete:v1")!;
      expect(Object.keys(receipt).sort()).toEqual(["binding", "endpoint", "epoch", "listHash", "requestHash", "signKey"]);
      expect(store.scan("witness:v1:", 10)).toEqual([]);
    });
    const logs = JSON.stringify(log.mock.calls);
    expect(logs).toContain("cloud.mailbox_delete.ok");
    expect(logs).toContain("delete_replayed");
    for (const value of [f.binding, frame.signature, frame.body.nonce, f.a.device.sign_key]) expect(logs).not.toContain(value);
  } finally { log.mockRestore(); phone.close(); connector.close(); }
});

test.each(["non-owner", "forged", "connector", "stale-epoch", "stale-list", "stale-time", "future-time", "wrong-binding", "extra", "nonce", "live-session"])("%s deletion is refused with no mutation", async kind => {
  const f = await hosted(), socket = await f.connect(kind === "connector" ? f.connector : f.a);
  if (kind === "live-session") {
    socket.socket.send(canonical({ type: "live_open", extension: "desktop_stream_v1" }));
    expect(await socket.next()).toEqual({ type: "live_ready", extension: "desktop_stream_v1" });
  }
  const changes: Record<string, unknown> = {};
  if (kind === "stale-epoch") changes.epoch = 2;
  if (kind === "stale-list") changes.list_hash = randomHex(32);
  if (kind === "stale-time") changes.time = Date.now() - 60001;
  if (kind === "future-time") changes.time = Date.now() + 120000;
  if (kind === "wrong-binding") changes.binding = "gw-foreign";
  if (kind === "extra") changes.extra = true;
  if (kind === "nonce") changes.nonce = "01";
  const frame = await f.deletion(changes, kind === "non-owner" ? f.a : f.owner);
  if (kind === "forged") frame.signature = "00".repeat(64);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    socket.socket.send(canonical(frame));
    const code = ["non-owner", "forged"].includes(kind) ? "invalid_envelope" : ["connector", "wrong-binding", "live-session"].includes(kind) ? "forbidden" : kind.startsWith("stale-") && kind !== "stale-time" ? "stale_epoch" : ["stale-time", "future-time"].includes(kind) ? "delete_expired" : "invalid_shape";
    expect(await socket.next()).toEqual({ type: "error", code });
    await runInDurableObject(f.stub, (_instance, state) => {
      const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      expect(store.get("deleted")).toBeUndefined();
      expect(store.get("registry")).toMatchObject({ list: f.list });
      expect(state.storage.kv.get("mailbox-delete:v1")).toBeUndefined();
    });
    expect(log.mock.calls.flat().join("\n")).toContain(`"errorCode":"${code}"`);
    expect(JSON.stringify(log.mock.calls)).toContain("mailbox_delete.failed");
  } finally { log.mockRestore(); socket.close(); await socket.closed(); }
});


test("an account-authenticated session cannot delete even with a valid owner signature", async () => {
  const f = await hosted(), account = crypto.randomUUID();
  await runInDurableObject(f.stub, (instance, state) => {
    (Reflect.get(instance, "env") as Env).UNBOUND_SUPABASE_SECRET_KEY = "synthetic-authority-key";
    const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
    const current = store.get<{ provisional: { accountId?: string } }>("registry")!;
    current.provisional.accountId = account; store.put("registry", current);
  });
  const response = await SELF.fetch(`https://relay.test/e2e/v1?binding=${f.binding}&endpoint=${f.a.device.id}`, { headers: { upgrade: "websocket" } });
  expect(response.status).toBe(101); response.webSocket!.accept();
  const socket = new SocketDriver(response.webSocket!);
  const challenge = await socket.next() as { body: AuthChallenge };
  const bearer = `synthetic.${btoa(JSON.stringify({ sub: account, session_id: crypto.randomUUID() }))}.fixture`;
  const auth = vi.spyOn(globalThis, "fetch").mockImplementation(async input =>
    Response.json(String(input).endsWith("/auth/v1/user") ? { id: account } : true));
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    socket.socket.send(canonical({ type: "auth", provider: "supabase", challenge: challenge.body, token: bearer, signature: await signature(f.a.signing, "transport-auth", challenge.body) }));
    expect(await socket.next()).toMatchObject({ type: "authenticated" });
    socket.socket.send(canonical(await f.deletion()));
    expect(await socket.next()).toEqual({ type: "error", code: "forbidden" });
    await socket.closed();
    await runInDurableObject(f.stub, (_instance, state) => {
      expect(new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work)).get("deleted")).toBeUndefined();
    });
    expect(log.mock.calls.flat().join("\n")).toContain('"errorCode":"forbidden"');
  } finally { auth.mockRestore(); log.mockRestore(); socket.close(); await socket.closed(); }
});
