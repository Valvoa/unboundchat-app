// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from "cloudflare:test";
import { expect, test, vi, type TestContext } from "vitest";
import { MailboxAccountAuthority } from "../src/mailbox/account-authority";
import { BootPairingMailbox } from "../src/mailbox/boot-pairing";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { MailboxTransport } from "../src/mailbox/transport";
import { C, canonical, digest, randomHex } from "../src/mailbox/wire";
import { setCloudMode } from "./cloud-mode-fixture";
import { fixture, signature } from "./mailbox-fixture";

async function fixtureBoot() {
  const f = await fixture({ admin: ["a"] });
  const now = Date.now();
  const setup = { extension: "boot_pairing_v1", mode: "e2e_v1", url: "wss://relay.test/e2e/v1",
    operation_id: randomHex(16), binding: f.binding, pair_id: randomHex(16), issued: now, expires: now + 600000,
    owner_key: f.owner.device.sign_key, device: f.a.device, device_nonce: randomHex(32), provider: "hetzner" };
  const reservation = { setup, setup_signature: await signature(f.a.signing, "boot-setup", setup) };
  return { ...f, phone: f.a, setup, reservation, envelope: () => f.envelope(f.connector, 1, "silent") };
}

test("pre-marker service reservation retries its commitment without backfilling provenance", async () => {
  const f = await fixtureBoot();
  const store = new MemoryMailboxStorage();
  const runtimeEnv = { ...env, MAILBOX_ACCOUNT_ADMISSION_FENCE: "on" };
  const authority = new MailboxAccountAuthority(store, runtimeEnv);
  const mailbox = new BootPairingMailbox(store, Date.now, authority);
  const old = { ...f.reservation, account: crypto.randomUUID(), candidate_hash: randomHex(32), admitted: false };
  store.put("boot:route", old);
  const slots = new Set([f.setup.binding]);
  const commit = vi.fn(async () => { slots.add(f.setup.binding); });
  expect(await mailbox.request({ extension: "boot_pairing_v1", operation: "reserve",
    body: { ...f.reservation, grant: randomHex(32) } }, "https://relay.test", async () => ({
    account: old.account, serviceAdmitted: true, candidateHash: old.candidate_hash, commit,
  }))).toEqual({ type: "reserved" });
  expect(commit).toHaveBeenCalledOnce();
  expect(slots.size).toBe(1);
  expect(store.get("boot:route")).toEqual({ ...old, admitted: true });
});

async function bootRecovery(t: TestContext) {
  const f = await fixtureBoot();
  const store = new MemoryMailboxStorage();
  const account = crypto.randomUUID(), source = crypto.randomUUID();
  let live = true;
  const candidate = { connector: f.connector.device, envelope: await f.envelope() };
  const receipt = await f.envelope();
  const route = { ...f.reservation, account, admitted: true, candidate_hash: randomHex(32) };
  store.put("boot:route", { ...route, receipt });
  const runtimeEnv = { ...env, UNBOUND_SUPABASE_SECRET_KEY: "synthetic-boot-authority", MAILBOX_ACCOUNT_ADMISSION_FENCE: "on" };
  const fetch = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const url = new URL(String(input));
    const args = JSON.parse(String(init?.body));
    expect(url.origin).toBe("https://supabase.invalid");
    expect(args.p_binding).toBe(f.setup.binding);
    if (url.pathname.endsWith("/register_mailbox_account_admission")) {
      expect(args.p_session).toBe(source);
      return Response.json(live);
    }
    expect(url.pathname).toBe("/rest/v1/rpc/check_mailbox_auth_admission");
    expect(args.p_endpoints).toEqual([f.phone.device.id]);
    return Response.json(live);
  });
  t.onTestFinished(() => fetch.mockRestore());
  const authority = new MailboxAccountAuthority(store, runtimeEnv);
  await authority.pinBoot(f.setup.binding, await digest(C(f.setup)), f.setup.owner_key, f.phone.device, { accountId: account, sessionId: source });
  return { ...f, store, candidate, receipt, runtimeEnv, authority,
    revoke: () => { live = false; } };
}

test("boot rejection orders exact root revocation after candidate hashing", async t => {
  const f = await bootRecovery(t);
  const hash = await digest(C(f.candidate));
  const body = { candidate_hash: hash, signature: await signature(f.phone.signing, "boot-reject", { candidate_hash: hash }) };
  const key = `boot:candidate:${f.connector.device.id}`;
  f.store.put(key, f.candidate);
  const request = { extension: "boot_pairing_v1", operation: "reject", body };
  const mailbox = new BootPairingMailbox(f.store, Date.now, f.authority);
  const first = await mailbox.request(request, "https://relay.test", async () => null);
  expect(first).toEqual({ type: "rejected" });
  f.store.delete(`boot:rejected:${hash}`);
  f.store.put(key, f.candidate);
  const original = crypto.subtle.digest.bind(crypto.subtle);
  const watched = canonical(f.candidate);
  const hashSpy = vi.spyOn(crypto.subtle, "digest").mockImplementation(async (algorithm, bytes) => {
    const result = await original(algorithm, bytes);
    if (new TextDecoder().decode(bytes) === watched) f.revoke();
    return result;
  });
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  t.onTestFinished(() => { hashSpy.mockRestore(); logs.mockRestore(); });
  await expect(mailbox.request(request, "https://relay.test", async () => null)).rejects.toMatchObject({ status: 401 });
  expect(f.store.get(key)).toEqual(f.candidate);
  expect(f.store.get(`boot:rejected:${hash}`)).toBeUndefined();
  expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
    expect.objectContaining({ code: "cloud.mailbox_account_authority.blocked", errorCode: "account_rejected" }),
  );
});

test("signed poll rechecks exact authority after scheduling and omits the receipt when revoked", async t => {
  const f = await bootRecovery(t);
  let fire = () => {};
  const transport = new MailboxTransport(f.store, {
    accept() {}, sockets: () => [], async sendWake() { return true; }, async alarm() { fire(); },
  }, f.runtimeEnv);
  const poll = { endpoint: f.phone.device.id, expires: Date.now() + 30000 };
  const wire = canonical({ extension: "boot_pairing_v1", operation: "poll",
    body: { ...poll, signature: await signature(f.phone.signing, "boot-poll", poll) } });
  const request = () => new Request(`https://relay.test/e2e/v1?binding=${f.setup.binding}`, { method: "POST", body: wire });
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  t.onTestFinished(() => logs.mockRestore());
  expect(await (await transport.fetch(request())).json()).toMatchObject({ receipt: f.receipt });
  fire = f.revoke;
  const refused = await transport.fetch(request());
  expect(refused.status).toBe(401);
  expect(await refused.json()).toEqual({ error: "unauthenticated" });
  expect(logs.mock.calls.map(([line]) => JSON.parse(String(line)))).toContainEqual(
    expect.objectContaining({ code: "cloud.mailbox_account_authority.blocked", errorCode: "account_rejected" }),
  );
});

async function bootAdmissionR2(t: TestContext, account = crypto.randomUUID()) {
  const operationId = randomHex(16), binding = `gw-byoc-${operationId}`;
  const f = await fixture({ admin: ["a"] });
  const now = Date.now();
  const setup = { extension: "boot_pairing_v1", mode: "e2e_v1", url: "wss://relay.test/e2e/v1",
    operation_id: operationId, binding, pair_id: randomHex(16), issued: now, expires: now + 600000,
    owner_key: f.owner.device.sign_key, device: f.a.device, device_nonce: randomHex(32), provider: "hetzner" };
  const reservation = { setup, setup_signature: await signature(f.a.signing, "boot-setup", setup) };
  const stub = env.GATEWAY_RELAY.getByName(binding);
  await setCloudMode(stub, "off");
  await runInDurableObject(stub, instance => {
    const runtimeEnv = Reflect.get(instance, "env") as Env & { MAILBOX_ACCOUNT_ADMISSION_FENCE?: string };
    runtimeEnv.MAILBOX_ACCOUNT_ADMISSION_FENCE = "on";
    runtimeEnv.UNBOUND_SUPABASE_SECRET_KEY = "synthetic-boot-authority";
  });

  let source = crypto.randomUUID(), candidateToken: string | undefined;
  const live = new Set([source]);
  let root: { endpoint: string; source: string } | undefined;
  const fetch = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const url = new URL(String(input));
    expect(url.origin).toBe("https://supabase.invalid");
    const bearer = new Headers(init?.headers).get("authorization");
    const payload = bearer?.split(".")[1];
    const session = payload ? JSON.parse(atob(payload)).session_id : undefined;
    switch (url.pathname) {
      case "/auth/v1/user":
        return session === source ? Response.json({ id: account }) : new Response(null, { status: 401 });
      case "/rest/v1/rpc/is_own_auth_session_live":
        return Response.json(live.has(session));
      case "/rest/v1/rpc/register_mailbox_account_admission": {
        const claim = JSON.parse(String(init?.body));
        expect(claim).toMatchObject({ p_binding: binding, p_account: account, p_is_root: true, p_endpoint: f.a.device.id });
        if (!live.has(claim.p_session)) return Response.json(false);
        root = { endpoint: claim.p_endpoint, source: claim.p_session };
        return Response.json(true);
      }
      case "/rest/v1/rpc/check_mailbox_auth_admission": {
        const { p_binding, p_endpoints, p_session } = JSON.parse(String(init?.body));
        return Response.json(p_binding === binding && (!p_session || live.has(p_session)) &&
          p_endpoints.every((endpoint: string) => root?.endpoint === endpoint && live.has(root.source)));
      }
      default: throw new Error("Unexpected synthetic boot authority operation");
    }
  });
  t.onTestFinished(() => fetch.mockRestore());

  async function post(operation: string, body: object): Promise<{ status: number; body: unknown; logs: string }> {
    if (operation === "reserve" && !("grant" in body)) {
      const issued = await post("grant", body);
      if (issued.status !== 200) return issued;
      const grant = issued.body as { grant: string; candidate_token: string };
      candidateToken = grant.candidate_token;
      body = { ...body, grant: grant.grant };
    }
    if (operation === "announce") body = { ...body, candidate_token: candidateToken };
    const bearer = `synthetic.${btoa(JSON.stringify({ sub: account, session_id: source }))}.fixture`;
    return runInDurableObject(stub, async instance => {
      const log = vi.spyOn(console, "log").mockImplementation(() => {});
      try {
        const response = await instance.fetch(new Request(`https://relay.test/e2e/v1?binding=${binding}`, {
          method: "POST", headers: { authorization: `Bearer ${bearer}` },
          body: canonical({ extension: "boot_pairing_v1", operation, body }),
        }));
        return { status: response.status, body: await response.json(), logs: log.mock.calls.flat().join("\n") };
      } finally {
        log.mockRestore();
      }
    });
  }

  return { reservation, connector: f.connector, post,
    replaceSource() { source = crypto.randomUUID(); live.add(source); },
    revokeSource() { live.delete(source); },
    async envelope() {
      const { header, wraps, ciphertext } = await f.envelope(f.connector, 1, "silent", {
        ...f.list, body: { ...f.list.body, devices: [f.a.device] },
      });
      const unsigned = { header: { ...header, binding }, wraps, ciphertext };
      return { ...unsigned, signature: await signature(f.connector.signing, "envelope", unsigned) };
    },
  };
}

test("boot reserve requires the exact source session that received the grant", async t => {
  const account = crypto.randomUUID();
  const original = await bootAdmissionR2(t, account);
  const issued = await original.post("grant", original.reservation);
  expect(issued.status).toBe(200);
  const body = { ...original.reservation, grant: (issued.body as { grant: string }).grant };
  original.replaceSource();
  const refused = await original.post("reserve", body);
  expect(refused).toMatchObject({ status: 401, body: { error: "unauthenticated" } });
  expect(refused.logs).toContain('"code":"boot_pairing_mailbox_failed"');
});

test("boot traffic checks persisted root proof after signing out", async t => {
  const f = await bootAdmissionR2(t);
  expect((await f.post("reserve", f.reservation)).status).toBe(200);
  const announcement = { connector: f.connector.device, envelope: await f.envelope() };
  expect(await f.post("announce", announcement)).toMatchObject({ status: 200, body: { type: "announced" } });
  f.revokeSource();
  const response = await f.post("announce", announcement);
  expect(response).toMatchObject({ status: 401, body: { error: "unauthenticated" } });
  expect(response.logs).toContain('"errorCode":"account_rejected"');
  expect(response.logs).toContain('"code":"boot_pairing_mailbox_failed"');
});
