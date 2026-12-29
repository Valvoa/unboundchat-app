// SPDX-License-Identifier: MIT
/** Independent-session lock contracts; PG_CHAIN_URL must name a disposable loopback database with the migration chain applied. */
import { b64 } from "./handler.ts";
import { Client } from "@db/postgres";
import { assert, assertEquals, assertRejects } from "@std/assert";

const url = Deno.env.get("PG_CHAIN_URL");
if (
  url && !["127.0.0.1", "localhost", "[::1]"].includes(new URL(url).hostname)
) {
  throw new Error("cloud_postgres_test_requires_loopback");
}
async function connections() {
  const clients = [new Client(url!), new Client(url!), new Client(url!)];
  await Promise.all(clients.map((c) => c.connect()));
  for (const c of clients) {
    await c.queryArray("SET statement_timeout='8s'; SET lock_timeout='6s'");
  }
  return clients;
}
async function close(clients: Client[]) {
  const result = await Promise.allSettled(clients.map((c) => c.end()));
  if (result.some((r) => r.status === "rejected")) {
    throw new Error("cloud_postgres_close_failed");
  }
}
async function account(c: Client, _suffix: string) {
  const id = crypto.randomUUID();
  await c.queryArray("INSERT INTO auth.users(id) VALUES($1)", [id]);
  await c.queryArray(
    "UPDATE cloud_rollout_controls SET account_grants_enabled=true",
  );
  await c.queryArray(
    "INSERT INTO cloud_account_cohorts(account_id,enabled) VALUES($1,true)",
    [id],
  );
  return id;
}
function deviceKey() {
  return b64(crypto.getRandomValues(new Uint8Array(32)));
}
async function challenge(c: Client, id: string, key: string) {
  const result = await c.queryObject<{ value: { challenge_id: string } }>(
    "SELECT cloud_account_challenge($1,$2,'enroll','e30','test-nonce') AS value",
    [id, key],
  );
  return result.rows[0].value.challenge_id;
}
async function consume(c: Client, id: string, proof: string) {
  const result = await c.queryObject<
    { value: { member_id: string; status?: string } }
  >(
    "SELECT cloud_account_consume($1,$2) AS value",
    [id, proof],
  );
  return result.rows[0].value;
}
async function pid(c: Client) {
  return (await c.queryObject<{ pid: number }>(
    "SELECT pg_backend_pid() AS pid",
  )).rows[0].pid;
}
async function blocked(
  observer: Client,
  backend: number,
  pending: Promise<unknown>,
) {
  let completed = false;
  let failure: unknown;
  pending.then(() => {
    completed = true;
  }, (error) => {
    completed = true;
    failure = error;
  });
  for (let attempt = 0; attempt < 100; attempt++) {
    if (completed) {
      if (failure) throw failure;
      throw new Error("cloud_expected_lock_wait_missing");
    }
    const result = await observer.queryObject<{ waiting: boolean }>(
      "SELECT wait_event_type='Lock' AS waiting FROM pg_stat_activity WHERE pid=$1",
      [backend],
    );
    if (result.rows[0]?.waiting) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error("cloud_expected_lock_wait_missing");
}
function test(name: string, fn: (clients: Client[]) => Promise<void>) {
  Deno.test({
    name: `PostgreSQL account authority: ${name}`,
    ignore: !url,
    async fn() {
      const clients = await connections();
      try {
        await fn(clients);
      } finally {
        await close(clients);
      }
    },
  });
}

async function snapshot(
  c: Client,
  account: string,
  observed: number,
  event: number,
  paid: boolean,
) {
  const result = await c.queryObject<{ value: string }>(
    `SELECT apply_revenuecat_subscription_snapshot(
      p_user_id:=$1::uuid,p_revenuecat_app_user_id:=$1::text,
      p_plan_id:=CASE WHEN $4::boolean THEN 'pro_monthly' ELSE 'free' END,
      p_is_pro:=$4,p_status:=CASE WHEN $4 THEN 'active' ELSE 'none' END,
      p_started_at:=NULL,p_expires_at:=CASE WHEN $4 THEN now()+interval '1 day' ELSE NULL END,
      p_auto_renew:=$4,p_store:=CASE WHEN $4 THEN 'play_store' ELSE NULL END,
      p_verified_at:=now(),p_product_id:=CASE WHEN $4 THEN 'pro_subscription:monthly-plan' ELSE NULL END,
      p_entitlement_id:=CASE WHEN $4 THEN 'UnboundChat Pro' ELSE NULL END,
      p_environment:='production',p_app_id:='test-app',p_observed_at_ms:=$2,
      p_event_id:=$5,p_event_timestamp_ms:=$3,p_event_type:='TRANSFER') AS value`,
    [account, observed, event, paid, crypto.randomUUID()],
  );
  return result.rows[0].value;
}

test("transfer source and destination snapshots serialize against racing stale events", async ([a, b, observer]) => {
  const source = await account(a, "501");
  const destination = await account(a, "502");
  const now = Date.now();
  assertEquals(await snapshot(a, source, now - 2, now - 2, true), "applied");
  await a.queryArray("BEGIN");
  assertEquals(await snapshot(a, source, now, now, false), "applied");
  let backend = await pid(b);
  let pending = snapshot(b, source, now - 1, now - 1, true);
  await blocked(observer, backend, pending);
  await a.queryArray("COMMIT");
  assertEquals(await pending, "stale");

  await a.queryArray("BEGIN");
  assertEquals(
    await snapshot(a, destination, now - 1, now - 1, false),
    "applied",
  );
  backend = await pid(b);
  pending = snapshot(b, destination, now, now, true);
  await blocked(observer, backend, pending);
  await a.queryArray("COMMIT");
  assertEquals(await pending, "applied");
  const rows = await observer.queryObject<
    { account_id: string; revoked: boolean; event_ms: bigint }
  >(
    "SELECT account_id,revoked_at>0 AS revoked,event_ms FROM cloud_account_billing WHERE account_id=ANY($1::uuid[]) ORDER BY revoked DESC",
    [[source, destination]],
  );
  assertEquals(
    rows.rows.map((row) => [row.account_id, row.revoked, Number(row.event_ms)]),
    [
      [source, true, now],
      [destination, false, now],
    ],
  );
});

test("concurrent devices of one account reuse a single member", async ([a, b, observer]) => {
  const id = await account(a, "101");
  const p1 = await challenge(a, id, deviceKey());
  const p2 = await challenge(a, id, deviceKey());
  await a.queryArray("BEGIN");
  const first = await consume(a, id, p1);
  const backend = await pid(b);
  const pending = consume(b, id, p2);
  await blocked(observer, backend, pending);
  await a.queryArray("COMMIT");
  assertEquals((await pending).member_id, first.member_id);
});

test("competing accounts cannot transfer one device through enrollment", async ([a, b, observer]) => {
  const key = deviceKey();
  const first = await account(a, "201");
  const second = await account(a, "202");
  const p1 = await challenge(a, first, key);
  const p2 = await challenge(a, second, key);
  await a.queryArray("BEGIN");
  await consume(a, first, p1);
  const backend = await pid(b);
  const pending = consume(b, second, p2);
  const refusal = assertRejects(
    () => pending,
    Error,
    "cloud_device_already_bound",
  );
  await blocked(observer, backend, pending);
  await a.queryArray("COMMIT");
  await refusal;
  const rows = await observer.queryObject<{ n: number }>(
    "SELECT count(*)::int AS n FROM cloud_account_members WHERE account_id=$1",
    [second],
  );
  assertEquals(rows.rows[0].n, 0);
});

test("deletion waiting for enrollment revokes its committed result", async ([a, b, observer]) => {
  const key = deviceKey();
  const id = await account(a, "301");
  const proof = await challenge(a, id, key);
  await a.queryArray("BEGIN");
  await consume(a, id, proof);
  const backend = await pid(b);
  const pending = b.queryArray(
    "INSERT INTO account_deletion_receipts(user_id,actor_user_id,capability_hash,caller_kind,status,quiesce_until,expires_at) VALUES($1,$1,$2,'self','quiescing',now()+interval '18 minutes',NULL)",
    [id, "b".repeat(64)],
  );
  await blocked(observer, backend, pending);
  await a.queryArray("COMMIT");
  await pending;
  const state = await observer.queryObject<
    { retired: boolean; active: boolean }
  >(
    "SELECT EXISTS(SELECT 1 FROM cloud_account_tombstones WHERE account_id=$1) AS retired,EXISTS(SELECT 1 FROM cloud_devices WHERE device_key=$2 AND NOT revoked) AS active",
    [id, key],
  );
  assertEquals(state.rows[0], { retired: true, active: false });
});

test("proof waiting behind deletion cannot resurrect an account", async ([a, b, observer]) => {
  const key = deviceKey();
  const id = await account(a, "401");
  const proof = await challenge(a, id, key);
  await a.queryArray("BEGIN");
  await a.queryArray(
    "INSERT INTO account_deletion_receipts(user_id,actor_user_id,capability_hash,caller_kind,status,quiesce_until,expires_at) VALUES($1,$1,$2,'self','quiescing',now()+interval '18 minutes',NULL)",
    [id, "c".repeat(64)],
  );
  const backend = await pid(b);
  const pending = consume(b, id, proof);
  const refusal = assertRejects(() => pending, Error, "cloud_account_retired");
  await blocked(observer, backend, pending);
  await a.queryArray("COMMIT");
  await refusal;
  const state = await observer.queryObject<{ n: number }>(
    "SELECT count(*)::int AS n FROM cloud_account_members WHERE account_id=$1",
    [id],
  );
  assertEquals(state.rows[0].n, 0);
  assert(
    (await observer.queryObject(
      "SELECT * FROM cloud_devices WHERE device_key=$1",
      [key],
    )).rows.length === 0,
  );
});
