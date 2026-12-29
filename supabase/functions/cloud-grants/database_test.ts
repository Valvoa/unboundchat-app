// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assert, assertEquals, assertRejects } from "@std/assert";
import {
  b64,
  type Challenge,
  type CloudDependencies,
  createCloudGrantsHandler,
  type GrantContext,
  hash,
} from "./legacy_handler_test_fixture.ts";
import { DAY, servicePolicy } from "./policy.ts";
import { verifyServiceGrant } from "../../../relay/src/grants/service-grant.ts";

const migration = new URL(
  "../../migrations/20261023120000_cloud_service_grants.sql",
  import.meta.url,
);
const clock = Math.floor(Date.now() / 1000);
const familyCatalog = [{
  product: "test_family",
  entitlement: "Test Cloud",
  store: "play_store",
  plan: "family" as const,
}];
const text = new TextEncoder();

async function fixture() {
  const db = new PGlite();
  await db.exec(
    "CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role;",
  );
  await db.exec(await Deno.readTextFile(migration));
  const signing = await crypto.subtle.generateKey("Ed25519", true, [
    "sign",
    "verify",
  ]) as CryptoKeyPair;
  const logs: string[] = [];
  const receipts: string[] = [];
  async function call<T>(sql: string, params: unknown[] = []): Promise<T> {
    return (await db.query<{ result: T }>(sql, params)).rows[0]!.result;
  }
  const deps: CloudDependencies = {
    now: () => clock,
    keyId: "test-v1",
    catalog: familyCatalog,
    webhookAuth: "test-webhook-bearer",
    webhookSecret: "test-webhook-hmac",
    appIds: new Set(["test-app"]),
    sign: async (message) =>
      new Uint8Array(
        await crypto.subtle.sign(
          "Ed25519",
          signing.privateKey,
          new Uint8Array(message),
        ),
      ),
    receipt: (id, _receipt) => {
      receipts.push(id);
      return Promise.resolve();
    },
    log: (outcome, code) => logs.push(`${outcome}:${code}`),
    store: {
      challenge: (key, action, data, payload, nonce) =>
        call("SELECT cloud_create_challenge($1,$2,$3::jsonb,$4,$5) AS result", [
          key,
          action,
          JSON.stringify(data),
          payload,
          nonce,
        ]),
      readChallenge: (id) =>
        call<Challenge | null>(
          "SELECT (SELECT to_jsonb(c)||jsonb_build_object('challenge_id',c.id) FROM cloud_challenges c WHERE id=$1) AS result",
          [id],
        ),
      consume: (id) =>
        call("SELECT cloud_consume_operation($1) AS result", [id]),
      billing: (p) =>
        call("SELECT cloud_apply_billing($1::jsonb) AS result", [
          JSON.stringify(p),
        ]),
      transfer: async (sources) =>
        call(
          "SELECT (SELECT to_jsonb(s) FROM cloud_subscriptions s WHERE id IN (SELECT family_id FROM cloud_purchase_identities WHERE identity_hash=ANY($1::text[])) LIMIT 1) AS result",
          [await Promise.all(sources.map(hash))],
        ),
    },
  };
  const handle = createCloudGrantsHandler(deps);
  async function post(route: string, body: unknown) {
    return handle(
      new Request(`https://cloud.test/${route}`, {
        method: "POST",
        body: JSON.stringify(body),
      }),
    );
  }
  async function device() {
    const pair = await crypto.subtle.generateKey("Ed25519", true, [
      "sign",
      "verify",
    ]) as CryptoKeyPair;
    const key = b64(
      new Uint8Array(await crypto.subtle.exportKey("raw", pair.publicKey)),
    );
    async function prepare(action: string, data: Record<string, unknown> = {}) {
      const response = await post("challenge", {
        action,
        data,
        device_key: key,
      });
      assertEquals(response.status, 200, await response.clone().text());
      const c = await response.json();
      const signature = b64(
        new Uint8Array(
          await crypto.subtle.sign(
            "Ed25519",
            pair.privateKey,
            text.encode(c.message),
          ),
        ),
      );
      return { challenge_id: c.challenge_id as string, signature };
    }
    async function run(
      action: string,
      data: Record<string, unknown> = {},
      receipt?: string,
    ) {
      return post("prove", {
        ...await prepare(action, data),
        ...(receipt ? { receipt } : {}),
      });
    }
    return { key, pair, prepare, run };
  }
  async function webhook(
    event: Record<string, unknown>,
    overrides: HeadersInit = {},
  ) {
    const raw = JSON.stringify({
      event: {
        id: crypto.randomUUID(),
        app_id: "test-app",
        environment: "PRODUCTION",
        type: "INITIAL_PURCHASE",
        product_id: "test_family",
        entitlement_ids: ["Test Cloud"],
        store: "PLAY_STORE",
        original_transaction_id: "test-store-original",
        expiration_at_ms: (clock + DAY) * 1000,
        event_timestamp_ms: clock * 1000,
        ...event,
      },
    });
    const hmacKey = await crypto.subtle.importKey(
      "raw",
      text.encode(deps.webhookSecret),
      { name: "HMAC", hash: "SHA-256" },
      false,
      ["sign"],
    );
    const sig = new Uint8Array(
      await crypto.subtle.sign("HMAC", hmacKey, text.encode(`${clock}.${raw}`)),
    );
    const hex = [...sig].map((x) => x.toString(16).padStart(2, "0")).join("");
    return handle(
      new Request("https://cloud.test/webhook", {
        method: "POST",
        body: raw,
        headers: {
          authorization: `Bearer ${deps.webhookAuth}`,
          "x-revenuecat-webhook-signature": `t=${clock},v1=${hex}`,
          ...overrides,
        },
      }),
    );
  }
  async function buy(plan = "family") {
    const owner = await device();
    const receipt = "test-store-receipt-canary";
    assertEquals(
      (await owner.run(
        "purchase",
        { receipt_hash: await hash(receipt) },
        receipt,
      )).status,
      200,
    );
    const id = receipts.at(-1)!;
    const result = await webhook({
      app_user_id: id,
      ...(plan === "legacy_pro"
        ? {
          product_id: "pro_subscription:monthly-plan",
          entitlement_ids: ["UnboundChat Pro"],
        }
        : {}),
    });
    assertEquals(await result.json(), { status: "applied" });
    const context = await call<GrantContext>(
      "SELECT jsonb_build_object('family_id',m.family_id,'member_id',m.id) AS result FROM cloud_members m JOIN cloud_devices d ON d.member_id=m.id WHERE d.device_key=$1",
      [owner.key],
    );
    return { ...owner, id, context };
  }
  return {
    db,
    deps,
    logs,
    receipts,
    signing,
    call,
    post,
    device,
    webhook,
    buy,
  };
}

Deno.test("atomic invite use, family member cap, per-member devices and revocation", async () => {
  const f = await fixture();
  try {
    const owner = await f.buy();
    const token = b64(crypto.getRandomValues(new Uint8Array(32)));
    assertEquals((await owner.run("invite", { token })).status, 200);
    const a = await f.device(), b = await f.device();
    const pa = await a.prepare("join", { token }),
      pb = await b.prepare("join", { token });
    const results = await Promise.all([
      f.post("prove", pa),
      f.post("prove", pb),
    ]);
    assertEquals(results.map((r) => r.status).sort(), [200, 400]);
    assert(f.logs.some((l) => l === "failed:cloud_invite_invalid"));
    for (let n = 0; n < 4; n++) {
      const next = await f.device();
      const t = b64(crypto.getRandomValues(new Uint8Array(32)));
      await owner.run("invite", { token: t });
      assertEquals((await next.run("join", { token: t })).status, 200);
    }
    const seventh = await f.device();
    const last = b64(crypto.getRandomValues(new Uint8Array(32)));
    await owner.run("invite", { token: last });
    const rejected = await seventh.run("join", { token: last });
    assertEquals(await rejected.json(), { error_code: "cloud_member_limit" });
    assert(f.logs.includes("failed:cloud_member_limit"));
    const active = results[0]!.status === 200 ? a : b;
    const member = await f.call<string>(
      "SELECT to_jsonb(member_id::text) AS result FROM cloud_devices WHERE device_key=$1",
      [active.key],
    );
    assertEquals(
      (await active.run("revoke_member", {
        member_id: owner.context.member_id,
      })).status,
      400,
    );
    assert(f.logs.includes("failed:cloud_owner_required"));
    assertEquals(
      (await owner.run("revoke_member", { member_id: member })).status,
      200,
    );
    assertEquals((await active.run("grant")).status, 400);
    assert(f.logs.includes("failed:cloud_member_revoked"));
    const saved = await f.call<string>(
      "SELECT to_jsonb(token_hash) AS result FROM cloud_invites LIMIT 1",
    );
    assert(saved !== token && saved.length === 64);
    assert(!f.logs.join().includes(token));
    assertEquals(
      await f.call<number>(
        "SELECT to_jsonb(grant_version::int) AS result FROM cloud_subscriptions WHERE id=$1",
        [owner.context.family_id],
      ),
      3,
    );
  } finally {
    await f.db.close();
  }
});

Deno.test("restore with new anonymous verification id keeps stable family and handles TRANSFER", async () => {
  const f = await fixture();
  try {
    const owner = await f.buy();
    const restored = await f.device();
    const receipt = "test-new-anonymous-restore-proof";
    await restored.run(
      "purchase",
      { receipt_hash: await hash(receipt) },
      receipt,
    );
    const newId = f.receipts.at(-1)!;
    assert(newId !== owner.id);
    const transfer = await f.webhook({
      type: "TRANSFER",
      transferred_from: [owner.id],
      transferred_to: [newId],
      event_timestamp_ms: clock * 1000 + 1,
    });
    assertEquals(await transfer.json(), { status: "applied" });
    const family = await f.call<string>(
      "SELECT to_jsonb(family_id::text) AS result FROM cloud_members WHERE id=(SELECT member_id FROM cloud_devices WHERE device_key=$1)",
      [restored.key],
    );
    assertEquals(family, owner.context.family_id);
    const grant = await restored.run("grant");
    assertEquals(grant.status, 200);
    assertEquals(
      await f.call<number>(
        "SELECT to_jsonb(count(*)::int) AS result FROM cloud_subscriptions WHERE plan='family'",
      ),
      1,
    );
  } finally {
    await f.db.close();
  }
});

Deno.test("first SDK purchase stays unclaimed until a receipt-bound transfer; reordered delivery retries", async () => {
  const f = await fixture();
  try {
    const device = await f.device();
    const receipt = "test-first-purchase-receipt";
    await device.run(
      "purchase",
      { receipt_hash: await hash(receipt) },
      receipt,
    );
    const destination = f.receipts.at(-1)!;
    const transfer = {
      id: "test-first-transfer",
      type: "TRANSFER",
      transferred_from: ["test-sdk-anonymous-id"],
      transferred_to: [destination],
      event_timestamp_ms: clock * 1000 + 2,
    };
    assertEquals((await f.webhook(transfer)).status, 503);
    assert(f.logs.includes("failed:cloud_transfer_pending"));
    assertEquals(
      await (await f.webhook({ app_user_id: "test-sdk-anonymous-id" })).json(),
      { status: "unclaimed" },
    );
    assertEquals(
      await f.call<number>(
        "SELECT to_jsonb(count(*)::int) AS result FROM cloud_devices",
      ),
      0,
    );
    assertEquals(await (await f.webhook(transfer)).json(), {
      status: "applied",
    });
    const result = await (await device.run("grant")).json();
    const publicKey = b64(
      new Uint8Array(await crypto.subtle.exportKey("raw", f.signing.publicKey)),
    );
    const grant = await verifyServiceGrant(result.grant, {
      keys: { "test-v1": publicKey },
      now: clock,
      deviceKey: device.key,
      authority: async () => ({
        version: 3,
        memberActive: true,
        deviceActive: true,
      }),
    });
    assertEquals(grant.plan, "family");
    assertEquals(grant.limits.storage_bytes, 50000000000);
  } finally {
    await f.db.close();
  }
});

Deno.test("Free enroll and a second trusted device work, but a third and member invites do not", async () => {
  const f = await fixture();
  try {
    const owner = await f.device();
    const enrolled = await (await owner.run("enroll")).json();
    assert(typeof enrolled.grant === "string");
    const member = await f.call<string>(
      "SELECT to_jsonb(member_id::text) AS result FROM cloud_devices WHERE device_key=$1",
      [owner.key],
    );
    for (let n = 0; n < 2; n++) {
      const token = b64(crypto.getRandomValues(new Uint8Array(32)));
      assertEquals(
        (await owner.run("invite", { token, member_id: member })).status,
        200,
      );
      const device = await f.device();
      const result = await device.run("join", { token });
      assertEquals(result.status, n === 0 ? 200 : 400);
      if (n === 0) {
        assertEquals(
          await f.call<string>(
            "SELECT to_jsonb(member_id::text) AS result FROM cloud_devices WHERE device_key=$1",
            [device.key],
          ),
          member,
        );
      }
    }
    const token = b64(crypto.getRandomValues(new Uint8Array(32)));
    assertEquals((await owner.run("invite", { token })).status, 400);
    assert(f.logs.includes("failed:cloud_device_limit"));
    assert(f.logs.includes("failed:cloud_plan_inactive"));
  } finally {
    await f.db.close();
  }
});

Deno.test("a confirmed Personal downgrade stops other members' paid service", async () => {
  const f = await fixture();
  try {
    const owner = await f.buy();
    const token = b64(crypto.getRandomValues(new Uint8Array(32)));
    await owner.run("invite", { token });
    const member = await f.device();
    await member.run("join", { token });
    f.deps.catalog.push({
      product: "test_personal",
      entitlement: "Test Cloud",
      store: "play_store",
      plan: "personal",
    });
    assertEquals(
      await (await f.webhook({
        app_user_id: owner.id,
        product_id: "test_personal",
        type: "PRODUCT_CHANGE",
        event_timestamp_ms: clock * 1000 + 2,
      })).json(),
      { status: "applied" },
    );
    assertEquals((await member.run("grant")).status, 400);
    assert(f.logs.includes("failed:cloud_member_revoked"));
    assertEquals((await owner.run("grant")).status, 200);
  } finally {
    await f.db.close();
  }
});

Deno.test("backfilled active Pro is restored without another purchase", async () => {
  const f = await fixture();
  try {
    const original = "test-old-pro-customer-id";
    assertEquals(
      await (await f.webhook({
        app_user_id: original,
        product_id: "pro_subscription:monthly-plan",
        entitlement_ids: ["UnboundChat Pro"],
      })).json(),
      { status: "unclaimed" },
    );
    const device = await f.device();
    const receipt = "test-existing-pro-store-receipt";
    await device.run(
      "purchase",
      { receipt_hash: await hash(receipt) },
      receipt,
    );
    assertEquals(
      await (await f.webhook({
        type: "TRANSFER",
        transferred_from: [original],
        transferred_to: [f.receipts.at(-1)!],
        event_timestamp_ms: clock * 1000 + 2,
      })).json(),
      { status: "applied" },
    );
    const state = await f.call<GrantContext>(
      "SELECT to_jsonb(s) AS result FROM cloud_subscriptions s JOIN cloud_members m ON m.family_id=s.id JOIN cloud_devices d ON d.member_id=m.id WHERE d.device_key=$1",
      [device.key],
    );
    assertEquals(state.plan, "legacy_pro");
    assertEquals(state.paid_until, clock + DAY);
    assertEquals((await device.run("grant")).status, 200);
  } finally {
    await f.db.close();
  }
});

Deno.test("device revocation also invalidates its outstanding invite", async () => {
  const f = await fixture();
  try {
    const owner = await f.buy();
    const token = b64(crypto.getRandomValues(new Uint8Array(32)));
    await owner.run("invite", { token, member_id: owner.context.member_id });
    await owner.run("revoke_device", { device_key: owner.key });
    const joiner = await f.device();
    assertEquals((await joiner.run("join", { token })).status, 400);
    assert(f.logs.includes("failed:cloud_invite_invalid"));
  } finally {
    await f.db.close();
  }
});

Deno.test("challenge limits, request bounds, expired challenge and invalid routes are logged", async () => {
  const f = await fixture();
  try {
    const d = await f.device();
    for (let n = 0; n < 5; n++) await d.prepare("enroll");
    assertEquals(
      (await f.post("challenge", {
        action: "enroll",
        device_key: d.key,
        data: {},
      })).status,
      400,
    );
    assert(f.logs.includes("failed:cloud_challenge_limit"));
    await f.db.exec("DELETE FROM cloud_challenges");
    const proof = await d.prepare("enroll");
    await f.db.exec(
      "UPDATE cloud_challenges SET expires_at=now()-interval '1 second'",
    );
    assertEquals((await f.post("prove", proof)).status, 400);
    assert(f.logs.includes("failed:cloud_challenge_expired"));
    assertEquals((await f.post("other", {})).status, 400);
    assert(f.logs.includes("failed:cloud_route"));
    assertEquals(
      (await f.post("challenge", {
        action: "enroll",
        device_key: d.key,
        data: { content: "private-content-canary" },
      })).status,
      400,
    );
    assert(f.logs.includes("failed:cloud_request_invalid"));
    assert(!f.logs.join().includes("private-content-canary"));
    assertEquals(
      (await f.post("challenge", {
        action: "enroll",
        device_key: "!",
        data: {},
      })).status,
      400,
    );
    assert(f.logs.includes("failed:cloud_encoding"));
    assertEquals(
      (await f.post("challenge", { content: "x".repeat(66000) })).status,
      413,
    );
    assert(f.logs.includes("failed:cloud_request_invalid"));
  } finally {
    await f.db.close();
  }
});

Deno.test("duplicate/stale webhooks, cancellation, refund and Pro paid-term mapping", async () => {
  const f = await fixture();
  try {
    const owner = await f.buy("legacy_pro");
    const e = {
      id: "test-renewal-id",
      app_user_id: owner.id,
      product_id: "pro_subscription:monthly-plan",
      entitlement_ids: ["UnboundChat Pro"],
      type: "CANCELLATION",
      event_timestamp_ms: clock * 1000 + 2,
    };
    assertEquals(await (await f.webhook(e)).json(), { status: "applied" });
    assertEquals(await (await f.webhook(e)).json(), { status: "duplicate" });
    assertEquals(
      await (await f.webhook({
        ...e,
        id: "test-stale-id",
        event_timestamp_ms: clock * 1000 + 1,
      })).json(),
      { status: "stale" },
    );
    assert(
      f.logs.includes("ok:cloud_duplicate") &&
        f.logs.includes("ok:cloud_stale"),
    );
    assertEquals(
      await f.call<string>(
        "SELECT to_jsonb(plan) AS result FROM cloud_subscriptions WHERE id=$1",
        [owner.context.family_id],
      ),
      "legacy_pro",
    );
    assertEquals(
      await f.call<number>(
        "SELECT to_jsonb(revoked_at::int) AS result FROM cloud_subscriptions WHERE id=$1",
        [owner.context.family_id],
      ),
      0,
    );
    assertEquals(
      await (await f.webhook({
        ...e,
        id: "test-refund-id",
        type: "CANCELLATION",
        cancel_reason: "CUSTOMER_SUPPORT",
        event_timestamp_ms: clock * 1000 + 3,
      })).json(),
      { status: "applied" },
    );
    const state = await f.call<
      { plan: "legacy_pro"; paid_until: number; revoked_at: number }
    >("SELECT to_jsonb(s) AS result FROM cloud_subscriptions s WHERE id=$1", [
      owner.context.family_id,
    ]);
    assert(state.revoked_at > 0);
    assertEquals(servicePolicy(state, state.revoked_at).phase, "download");
    assertEquals(
      servicePolicy(state, state.revoked_at + 30 * DAY).phase,
      "free",
    );
    assertEquals(await (await f.webhook(e)).json(), { status: "duplicate" });
    assertEquals(
      await (await f.webhook({
        ...e,
        id: "test-post-refund-expiration",
        type: "EXPIRATION",
        event_timestamp_ms: clock * 1000 + 4,
      })).json(),
      { status: "applied" },
    );
    assertEquals(
      await f.call<number>(
        "SELECT to_jsonb(revoked_at::int) AS result FROM cloud_subscriptions WHERE id=$1",
        [owner.context.family_id],
      ),
      state.revoked_at,
    );
    assertEquals(
      (await owner.run("invite", { token: b64(new Uint8Array(32)) })).status,
      400,
    );
    assert(f.logs.includes("failed:cloud_plan_inactive"));
  } finally {
    await f.db.close();
  }
});

Deno.test("seven-day grace then thirty-day download; bounded grants at each edge", () => {
  const b = { plan: "personal" as const, paid_until: 1000, revoked_at: 0 };
  assertEquals(servicePolicy(b, 999).phase, "active");
  assertEquals(servicePolicy(b, 1000).phase, "grace");
  assertEquals(servicePolicy(b, 1000 + 7 * DAY - 1).exp, 1000 + 7 * DAY);
  const download = servicePolicy(b, 1000 + 7 * DAY);
  assertEquals(download.phase, "download");
  assertEquals(download.limits.paid_writes, false);
  assertEquals(download.limits.offline_alerts, false);
  assertEquals(download.limits.full_history, true);
  assertEquals(servicePolicy(b, 1000 + 37 * DAY).phase, "free");
  assertEquals(
    servicePolicy({ plan: "free", paid_until: 0, revoked_at: 0 }, 1000).limits
      .storage_bytes,
    268435456,
  );
});

Deno.test("challenge replay, bad proof, expired/cancelled invite, device revoke and RLS", async () => {
  const f = await fixture();
  try {
    const owner = await f.buy();
    const p = await owner.prepare("grant");
    assertEquals(
      (await f.post("prove", { ...p, signature: b64(new Uint8Array(64)) }))
        .status,
      400,
    );
    assert(f.logs.includes("failed:cloud_device_proof"));
    assertEquals((await f.post("prove", p)).status, 200);
    assertEquals((await f.post("prove", p)).status, 400);
    assert(f.logs.includes("failed:cloud_challenge_expired"));
    const t = b64(crypto.getRandomValues(new Uint8Array(32)));
    await owner.run("invite", { token: t });
    await owner.run("cancel_invite", { token: t });
    const joiner = await f.device();
    assertEquals((await joiner.run("join", { token: t })).status, 400);
    const expired = b64(crypto.getRandomValues(new Uint8Array(32)));
    await owner.run("invite", { token: expired });
    await f.db.exec(
      "UPDATE cloud_invites SET expires_at=now()-interval '1 second'",
    );
    assertEquals((await joiner.run("join", { token: expired })).status, 400);
    assertEquals(
      (await owner.run("revoke_device", { device_key: owner.key })).status,
      200,
    );
    assertEquals((await owner.run("grant")).status, 400);
    assert(f.logs.includes("failed:cloud_device_revoked"));
    await f.db.exec("SET ROLE anon");
    await assertRejects(() => f.db.query("SELECT * FROM cloud_devices"));
    await assertRejects(() =>
      f.db.query("SELECT cloud_consume_operation(gen_random_uuid())")
    );
    await f.db.exec("RESET ROLE");
    assertEquals(
      await f.call<number>(
        "SELECT to_jsonb(count(*)::int) AS result FROM pg_class WHERE relname LIKE 'cloud_%' AND relkind='r' AND relrowsecurity",
      ),
      8,
    );
  } finally {
    await f.db.close();
  }
});

Deno.test("Personal rejects second member; trusted devices stay grouped and cap at ten", async () => {
  const f = await fixture();
  try {
    const owner = await f.buy();
    await f.db.query(
      "UPDATE cloud_subscriptions SET plan='personal' WHERE id=$1",
      [owner.context.family_id],
    );
    const token = b64(crypto.getRandomValues(new Uint8Array(32)));
    await owner.run("invite", { token });
    const joiner = await f.device();
    assertEquals((await joiner.run("join", { token })).status, 400);
    assert(f.logs.includes("failed:cloud_member_limit"));
    for (let n = 0; n < 10; n++) {
      const t = b64(crypto.getRandomValues(new Uint8Array(32)));
      await owner.run("invite", {
        token: t,
        member_id: owner.context.member_id,
      });
      const d = await f.device();
      const response = await d.run("join", { token: t });
      assertEquals(response.status, n === 9 ? 400 : 200);
    }
    assert(f.logs.includes("failed:cloud_device_limit"));
  } finally {
    await f.db.close();
  }
});

Deno.test("untrusted purchase identity, webhook scope/auth, malformed requests and provider timeout log codes only", async () => {
  const f = await fixture();
  try {
    const d = await f.device();
    assertEquals(
      (await f.post("challenge", {
        action: "purchase",
        device_key: d.key,
        data: { revenuecat_id: "victim-id" },
      })).status,
      400,
    );
    assertEquals((await f.webhook({ app_user_id: "victim-id" })).status, 200);
    assertEquals(
      await f.call<number>(
        "SELECT to_jsonb(count(*)::int) AS result FROM cloud_devices",
      ),
      0,
    );
    assertEquals(
      (await f.webhook({}, { authorization: "Bearer wrong-test-value" }))
        .status,
      400,
    );
    assertEquals((await f.webhook({ environment: "SANDBOX" })).status, 400);
    assertEquals((await f.webhook({ app_id: "other" })).status, 400);
    assertEquals((await f.webhook({ product_id: "unknown" })).status, 400);
    assertEquals((await f.webhook({ event_timestamp_ms: 0 })).status, 400);
    assert(f.logs.includes("failed:cloud_webhook_time"));
    const receipt = "private-receipt-canary";
    f.deps.receipt = () =>
      Promise.reject(
        new DOMException("private-receipt-canary", "TimeoutError"),
      );
    assertEquals(
      (await d.run("purchase", { receipt_hash: await hash(receipt) }, receipt))
        .status,
      504,
    );
    assert(f.logs.includes("timedOut:cloud_upstream_timeout"));
    assert(!f.logs.join().includes(receipt));
    for (
      const code of [
        "cloud_receipt_invalid",
        "cloud_webhook_auth",
        "cloud_webhook_scope",
        "cloud_product_rejected",
      ]
    ) assert(f.logs.includes(`failed:${code}`));
  } finally {
    await f.db.close();
  }
});
