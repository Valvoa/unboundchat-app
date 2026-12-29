// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assert, assertEquals, assertRejects } from "@std/assert";

const migration = await Deno.readTextFile(
  new URL(
    "../../migrations/20261029120000_failure_alerts.sql",
    import.meta.url,
  ),
);
const legacyMigration = await Deno.readTextFile(
  new URL(
    "../../migrations/20261031120000_failure_alert_legacy_uncoded.sql",
    import.meta.url,
  ),
);
const proxyDetailsMigration = await Deno.readTextFile(
  new URL(
    "../../migrations/20261102060602_failure_proxy_details.sql",
    import.meta.url,
  ),
);
const registryMigrations: string[] = [];
for await (
  const file of Deno.readDir(new URL("../../migrations/", import.meta.url))
) {
  if (file.name.endsWith("_failure_alert_registry.sql")) {
    registryMigrations.push(file.name);
  }
}
registryMigrations.sort();
async function applyRegistries(db: PGlite) {
  assert(registryMigrations.length > 0, "missing deployable registry snapshot");
  for (const file of registryMigrations) {
    await db.exec(
      await Deno.readTextFile(
        new URL(`../../migrations/${file}`, import.meta.url),
      ),
    );
  }
}
const base = "2026-10-29T05:00:00Z";
async function database(beforeSchema = "", beforeLegacy = "") {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(
    `CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role BYPASSRLS; CREATE ROLE authenticator;
    CREATE SCHEMA cron;
    CREATE FUNCTION cron.schedule(text,text,text) RETURNS bigint LANGUAGE sql AS 'SELECT 1::bigint';
    CREATE TABLE user_milestones(id integer GENERATED ALWAYS AS IDENTITY, device_id text, platform text,reached_at timestamptz DEFAULT now());
    CREATE TABLE app_logs(created_at timestamptz NOT NULL,level text,event text,error_code text,device_id text,app_version text,os_version text,fields jsonb,message text);`,
  );
  if (beforeSchema) await db.exec(beforeSchema);
  // pg_cron is the only unavailable server extension in the offline harness;
  // retain and execute the real schedule statement against a signature stub.
  await db.exec(
    migration.replace("CREATE EXTENSION IF NOT EXISTS pg_cron;", ""),
  );
  await applyRegistries(db);
  if (beforeLegacy) await db.exec(beforeLegacy);
  await db.exec(legacyMigration);
  await db.exec(proxyDetailsMigration);
  return db;
}
async function evaluate(db: PGlite, date = base) {
  await db.query("SELECT evaluate_failure_alerts($1)", [date]);
}
async function count(db: PGlite, kind = "opened") {
  return Number(
    (await db.query<{ n: string }>(
      "SELECT count(*) AS n FROM failure_alert_outbox WHERE kind=$1",
      [kind],
    )).rows[0].n,
  );
}
async function seed(
  db: PGlite,
  devices: number,
  repetitions = 1,
  when = base,
  code = "provider_invalid_request",
) {
  await db.query(
    `INSERT INTO app_logs SELECT $1::timestamptz-interval '1 minute','error','api.provider.failed',$2,
    'private-device-'||d, '1.5.'||(190+d%5), CASE d%3 WHEN 0 THEN 'Android 16' WHEN 1 THEN 'Windows 11' ELSE 'Linux' END,
    '{"private":"CONTENT_SENTINEL"}'::jsonb,'CONTENT_SENTINEL' FROM generate_series(1,$3) d CROSS JOIN generate_series(1,$4) r`,
    [when, code, devices, repetitions],
  );
}

Deno.test("failure SQL: proxy dimensions preserve legacy rows and accumulate nullable identities", async () => {
  const db = await database(
    "",
    `
    INSERT INTO failure_proxy_buckets(bucket_start,operation,reason,status_class,outcome,n)
    VALUES(date_trunc('minute',statement_timestamp()),'chat','upstream_http_error',4,'failure',3);
  `,
  );
  try {
    assertEquals(
      (await db.query(
        "SELECT upstream_status,detail,n::text n FROM failure_proxy_buckets",
      )).rows,
      [{ upstream_status: null, detail: null, n: "3" }],
    );
    await db.exec(`
      SELECT record_failure_proxy_outcome('chat','upstream_http_error',429,'failure') FROM generate_series(1,2);
      SELECT record_failure_proxy_outcome('chat','upstream_http_error',429,'failure',429,'status_429') FROM generate_series(1,2);
      SELECT record_failure_proxy_outcome('chat','upstream_http_error',402,'failure',402,'status_402');
      SELECT record_failure_proxy_outcome('chat','upstream_http_error',429,'failure',429,NULL) FROM generate_series(1,2);
      SELECT record_failure_proxy_outcome('chat','messages_invalid',400,'failure',NULL,'role') FROM generate_series(1,2);
      SELECT record_failure_proxy_outcome('chat','messages_invalid',400,'failure',NULL,'content_type');
    `);
    assertEquals(
      (await db.query(`
      SELECT reason,upstream_status,detail,n::text n FROM failure_proxy_buckets
      ORDER BY reason,upstream_status NULLS FIRST,detail NULLS FIRST
    `)).rows,
      [
        {
          reason: "messages_invalid",
          upstream_status: null,
          detail: "content_type",
          n: "1",
        },
        {
          reason: "messages_invalid",
          upstream_status: null,
          detail: "role",
          n: "2",
        },
        {
          reason: "upstream_http_error",
          upstream_status: null,
          detail: null,
          n: "5",
        },
        {
          reason: "upstream_http_error",
          upstream_status: 402,
          detail: "status_402",
          n: "1",
        },
        {
          reason: "upstream_http_error",
          upstream_status: 429,
          detail: null,
          n: "2",
        },
        {
          reason: "upstream_http_error",
          upstream_status: 429,
          detail: "status_429",
          n: "2",
        },
      ],
    );
    assertEquals(
      (await db.query(
        "SELECT reason,n FROM failure_proxy_hours ORDER BY reason",
      )).rows,
      [{ reason: "messages_invalid", n: "3" }, {
        reason: "upstream_http_error",
        n: "10",
      }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: proxy status and token constraints refuse content and invalid bounds", async () => {
  const db = await database();
  const record = (status: number | null, detail: string | null) =>
    db.query(
      "SELECT record_failure_proxy_outcome('chat','upstream_http_error',502,'failure',$1,$2)",
      [status, detail],
    );
  try {
    for (const status of [0, 99, 600, 999]) {
      await assertRejects(
        () => record(status, null),
        Error,
        "violates check constraint",
      );
    }
    for (
      const detail of [
        "",
        "CONTENT_SENTINEL",
        "private prompt",
        "https://example.test/private",
        "key=private",
        "role\n",
        "status_429\r\n",
        "a".repeat(65),
      ]
    ) {
      await assertRejects(
        () => record(null, detail),
        Error,
        "violates check constraint",
      );
    }
    await record(100, "a".repeat(64));
    await record(599, "status_599");
    await record(null, null);
    assertEquals(
      (await db.query("SELECT count(*)::int n FROM failure_proxy_buckets"))
        .rows,
      [{ n: 3 }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: upgraded proxy RPC retains service-role-only execution and private RLS tables", async () => {
  const db = await database();
  try {
    assertEquals(
      (await db.query(`
      SELECT relrowsecurity FROM pg_class WHERE oid='failure_proxy_buckets'::regclass
    `)).rows,
      [{ relrowsecurity: true }],
    );
    assertEquals(
      (await db.query(`
      SELECT count(*)::int n FROM pg_proc p JOIN pg_namespace ns ON ns.oid=p.pronamespace
      WHERE ns.nspname='public' AND p.proname='record_failure_proxy_outcome'
    `)).rows,
      [{ n: 1 }],
    );
    for (const role of ["anon", "authenticated", "service_role"]) {
      await db.exec(`SET ROLE ${role}`);
      await assertRejects(() => db.exec("SELECT * FROM failure_proxy_buckets"));
      await assertRejects(() => db.exec("SELECT * FROM failure_proxy_hours"));
      await assertRejects(() =>
        db.exec("UPDATE failure_proxy_buckets SET detail='role'")
      );
      for (const args of ["", ",429,'status_429'"]) {
        const write = () =>
          db.exec(
            `SELECT record_failure_proxy_outcome('chat','upstream_http_error',429,'failure'${args})`,
          );
        if (role === "service_role") await write();
        else await assertRejects(write);
      }
      await db.exec("RESET ROLE");
    }
    assertEquals(
      (await db.query("SELECT sum(n)::int n FROM failure_proxy_buckets")).rows,
      [{ n: 2 }],
    );
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: replay 60 devices across every version fires in first hour, once, and recovers", async () => {
  const db = await database();
  try {
    await db.exec(
      `INSERT INTO app_logs SELECT '${base}'::timestamptz + d*interval '50 seconds','error',
      'api.provider.failed','provider_invalid_request','PRIVATE_DEVICE_'||d,'1.5.'||(190+d%5),
      CASE d%3 WHEN 0 THEN 'Android 16' WHEN 1 THEN 'Windows 11' ELSE 'Linux' END,'{}','CONTENT_SENTINEL'
      FROM generate_series(1,60) d CROSS JOIN generate_series(1,20) r`,
    );
    await evaluate(db, "2026-10-29T05:15:00Z");
    assertEquals(await count(db), 1);
    const payload =
      (await db.query<{ payload: { keys: { devices_hour: number }[] } }>(
        "SELECT payload FROM failure_alert_outbox WHERE kind='opened'",
      )).rows[0].payload;
    assert(payload.keys[0].devices_hour >= 5);
    assert(!JSON.stringify(payload).includes("PRIVATE_DEVICE"));
    assert(!JSON.stringify(payload).includes("CONTENT_SENTINEL"));
    for (const minute of [30, 45]) {
      await evaluate(db, `2026-10-29T05:${minute}:00Z`);
    }
    await evaluate(db, "2026-10-29T06:00:00Z");
    assertEquals(await count(db), 1);
    const snapshot = (await db.query<
      {
        s: {
          devices_day: number;
          rows_day: number;
          versions: string[];
          platforms: string[];
        }[];
      }
    >("SELECT failure_snapshot('2026-10-29T06:00:00Z') s")).rows[0].s;
    assertEquals(snapshot[0].devices_day, 60);
    assertEquals(snapshot[0].rows_day, 1200);
    assertEquals(snapshot[0].versions.length, 5);
    assertEquals(snapshot[0].platforms.length, 3);
    await evaluate(db, "2026-10-29T08:00:00Z");
    await evaluate(db, "2026-10-29T08:15:00Z");
    assertEquals(await count(db, "recovered"), 1);
    // A recurrence during the configured cooldown does not create a new storm.
    await seed(db, 10, 1, "2026-10-29T08:16:00Z");
    await evaluate(db, "2026-10-29T08:17:00Z");
    assertEquals(await count(db), 1);
    await seed(db, 10, 1, "2026-10-29T15:00:00Z");
    await evaluate(db, "2026-10-29T15:01:00Z");
    assertEquals(await count(db), 2);
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: new keys, minimum devices, relative baseline, configurable absolute threshold", async () => {
  const db = await database();
  try {
    await seed(db, 2, 100);
    await evaluate(db);
    assertEquals(await count(db), 0);
    await seed(db, 3, 1, base, "provider_server_error");
    await evaluate(db);
    assertEquals(await count(db), 1);
    await db.exec(
      `INSERT INTO app_logs SELECT '${base}'::timestamptz-interval '2 hours','error','api.provider.failed','provider_rate_limited','old','1.5.195','Linux','{}','' FROM generate_series(1,1008)`,
    );
    await seed(db, 3, 1, base, "provider_rate_limited");
    await evaluate(db);
    assertEquals(await count(db), 1);
    await seed(db, 3, 5, base, "provider_rate_limited");
    await evaluate(db);
    assertEquals(await count(db), 2);
    await db.exec("UPDATE failure_alert_config SET devices_hour=2");
    await evaluate(db);
    assertEquals(await count(db), 3);
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: proxy low-volume outage, high ratio, quota refusals stay outside operational ratios", async () => {
  const db = await database();
  try {
    await db.exec(`INSERT INTO failure_proxy_buckets VALUES
      ('${base}'::timestamptz-interval '2 minutes','chat','messages_invalid',4,'failure',4),
      ('${base}'::timestamptz-interval '2 minutes','chat','quota',4,'refused',100),
      ('${base}'::timestamptz-interval '2 minutes','chat','timeout',5,'unknown',1)`);
    await evaluate(db);
    assertEquals(await count(db), 0);
    await db.exec(
      "UPDATE failure_proxy_buckets SET n=5 WHERE outcome='failure'",
    );
    await evaluate(db);
    assertEquals(await count(db), 1);
    await db.exec(`INSERT INTO failure_proxy_buckets VALUES
      ('${base}'::timestamptz-interval '2 minutes','naming','upstream_error',5,'failure',8),
      ('${base}'::timestamptz-interval '2 minutes','naming','complete',2,'success',2)`);
    await evaluate(db);
    assertEquals(await count(db), 2);
    await db.exec("SET ROLE service_role");
    await db.exec(
      "SELECT record_failure_proxy_outcome('chat','body_invalid',400,'failure')",
    );
    await db.exec("RESET ROLE");
    assertEquals(
      Number(
        (await db.query<{ n: string }>(
          "SELECT sum(n) n FROM failure_proxy_hours",
        )).rows[0].n,
      ),
      117,
    );
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: Zagreb 08:00 digest catches both DST seasons, top ten, previous day, one per local date", async () => {
  const db = await database();
  try {
    for (
      const [before, at] of [["2026-07-02T05:59:00Z", "2026-07-02T06:00:00Z"], [
        "2026-10-29T06:59:00Z",
        "2026-10-29T07:00:00Z",
      ]]
    ) {
      await seed(db, 6, 1, at);
      await seed(db, 3, 1, new Date(Date.parse(at) - 86400000).toISOString());
      await evaluate(db, before);
      const prior = await count(db, "digest");
      await evaluate(db, at);
      await evaluate(db, at);
      assertEquals(await count(db, "digest"), prior + 1);
    }
    const digests = (await db.query<
      { payload: { keys: { previous_rows: number; first_seen: string }[] } }
    >("SELECT payload FROM failure_alert_outbox WHERE kind='digest'")).rows;
    assertEquals(digests[1].payload.keys[0].previous_rows, 3);
    assert(digests[1].payload.keys[0].first_seen.startsWith("2026-07-01"));
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: dispatcher claims are idempotent; no public mutation or log access", async () => {
  const db = await database();
  try {
    // Fresh installation gets the same 45-minute grace as a successful tick.
    assertEquals(
      (await db.query<{ item: unknown }>("SELECT claim_failure_alert() item"))
        .rows[0].item,
      null,
    );
    await seed(db, 5);
    await evaluate(db);
    await db.exec("UPDATE failure_alert_config SET last_evaluated_at=now()");
    for (const role of ["anon", "authenticated"]) {
      await db.exec(`SET ROLE ${role}`);
      await assertRejects(() => db.exec("SELECT * FROM failure_client_events"));
      await assertRejects(() => db.exec("SELECT * FROM failure_registry"));
      await assertRejects(() => db.exec("SELECT * FROM failure_alert_outbox"));
      await assertRejects(() => db.exec("SELECT evaluate_failure_alerts()"));
      await assertRejects(() => db.exec("SELECT failure_snapshot(now())"));
      await assertRejects(() => db.exec("SELECT admin_get_failures()"));
      await assertRejects(() =>
        db.exec(
          "SELECT record_failure_proxy_outcome('chat','complete',200,'success')",
        )
      );
      await assertRejects(() => db.exec("SELECT claim_failure_alert()"));
      await assertRejects(() => db.exec("SELECT finish_failure_alert(1,true)"));
      await db.exec("RESET ROLE");
    }
    assertEquals(
      (await db.query(
        "SELECT rolname FROM pg_roles WHERE rolname='failure_alert_dispatcher'",
      )).rows,
      [],
    );
    await db.exec("SET ROLE service_role");
    await assertRejects(() => db.exec("SELECT * FROM failure_registry"));
    await assertRejects(() => db.exec("SELECT * FROM failure_alert_outbox"));
    const first = (await db.query<{ item: { id: number } }>(
      "SELECT claim_failure_alert() item",
    )).rows[0].item;
    assert(first.id > 0);
    assertEquals(
      (await db.query<{ item: unknown }>("SELECT claim_failure_alert() item"))
        .rows[0].item,
      null,
    );
    await db.query("SELECT finish_failure_alert($1,true)", [first.id]);
    await db.query("SELECT finish_failure_alert($1,false)", [first.id]);
    await db.exec("RESET ROLE");
    assertEquals(
      (await db.query<{ delivery: string }>(
        "SELECT delivery FROM failure_alert_outbox",
      )).rows[0].delivery,
      "sent",
    );
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: proxy recovery needs observed success; stale scheduler and abandoned delivery stay visible", async () => {
  const db = await database();
  try {
    await db.exec(
      `INSERT INTO failure_proxy_buckets VALUES ('${base}'::timestamptz-interval '1 minute','chat','upstream_invalid_request',4,'failure',5)`,
    );
    await evaluate(db);
    assertEquals(await count(db), 1);
    await evaluate(db, "2026-10-29T07:00:00Z");
    assertEquals(await count(db, "recovered"), 0);
    await db.exec(
      "INSERT INTO failure_proxy_buckets VALUES ('2026-10-29T07:01:00Z','chat','complete',2,'success',1)",
    );
    await evaluate(db, "2026-10-29T07:02:00Z");
    assertEquals(await count(db, "recovered"), 1);
    await db.exec(
      "UPDATE failure_alert_config SET last_evaluated_at=now()-interval '1 hour'",
    );
    await db.exec(
      "SELECT claim_failure_alert(); SELECT claim_failure_alert(); SELECT claim_failure_alert();",
    );
    assertEquals(await count(db, "evaluator_stale"), 1);
    await db.exec(
      "UPDATE failure_alert_outbox SET attempted_at=now()-interval '16 minutes' WHERE delivery='sending'",
    );
    await db.exec(
      "SELECT claim_failure_alert(); SELECT claim_failure_alert();",
    );
    assertEquals(await count(db, "evaluator_stale"), 1);
    assert(
      Number(
        (await db.query<{ n: string }>(
          "SELECT count(*) n FROM failure_alert_outbox WHERE delivery='unknown'",
        )).rows[0].n,
      ) >= 1,
    );
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: Linux platform fallback, sanitized legacy fields, top ten, durable first-seen and proxy day comparison", async () => {
  const db = await database();
  try {
    await db.exec(
      `INSERT INTO user_milestones(device_id,platform) VALUES ('private-device-1','linux');
      INSERT INTO app_logs VALUES ('2026-10-29T06:50:00Z','error','api.provider.failed','provider_invalid_request','private-device-1','1.5.195+580','44','{}','CONTENT_SENTINEL');
      INSERT INTO app_logs SELECT '2026-10-29T06:50:00Z','error','api.provider.failed',token,'private-device-'||token,'1.5.195','Linux','{}','' FROM (SELECT token FROM failure_registry WHERE kind='code' ORDER BY token LIMIT 12) codes;
      INSERT INTO app_logs VALUES ('2026-10-29T06:50:00Z','error','private CONTENT_SENTINEL','CONTENT_SENTINEL','private-device-1','CONTENT_SENTINEL','CONTENT_SENTINEL','{}','CONTENT_SENTINEL');
      INSERT INTO failure_proxy_buckets VALUES ('2026-10-28T06:50:00Z','chat','http_502',5,'failure',2),('2026-10-29T06:50:00Z','chat','http_502',5,'failure',8);`,
    );
    await evaluate(db, "2026-10-29T07:00:00Z");
    const payload = (await db.query<{ payload: { keys: unknown[] } }>(
      "SELECT payload FROM failure_alert_outbox WHERE kind='digest'",
    )).rows[0].payload;
    assertEquals(payload.keys.length, 10);
    const snapshot = (await db.query<
      {
        s: {
          source: string;
          event: string;
          platforms: string[];
          previous_rows: number;
          rows_day: number;
        }[];
      }
    >("SELECT failure_snapshot('2026-10-29T07:00:00Z') s")).rows[0].s;
    const client = snapshot.find((r) =>
      r.source === "client" && r.event === "api.provider.failed" &&
      r.platforms.includes("linux")
    );
    assert(client);
    const proxy = snapshot.find((r) => r.source === "proxy");
    assert(proxy);
    assertEquals(proxy.previous_rows, 2);
    assertEquals(proxy.rows_day, 8);
    assert(!JSON.stringify(snapshot).includes("CONTENT_SENTINEL"));
    assert(!JSON.stringify(snapshot).includes("private-device"));
    assert(migration.includes("'*/15 * * * *'"));
    assert(migration.includes("'unboundchat-failure-alerts-v1'"));
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: timeout spikes alert as unknown outcomes, separately from confirmed failures", async () => {
  const db = await database();
  try {
    await db.exec(
      `INSERT INTO failure_proxy_buckets VALUES ('${base}'::timestamptz-interval '1 minute','chat','stream_timeout',5,'unknown',5)`,
    );
    await evaluate(db);
    assertEquals(await count(db), 1);
    const incident =
      (await db.query<{ event: string }>("SELECT event FROM failure_incidents"))
        .rows[0];
    assertEquals(incident.event, "proxy.chat.timedOut");
    assertEquals(
      Number(
        (await db.query<{ n: string }>(
          "SELECT coalesce(sum(n),0) n FROM failure_proxy_buckets WHERE outcome='failure'",
        )).rows[0].n,
      ),
      0,
    );
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: current unregistered codes open specific content-free incidents", async () => {
  const db = await database();
  try {
    await seed(db, 5, 1, base, "new_failure_code");
    await evaluate(db);
    assertEquals(
      (await db.query("SELECT event,error_code FROM failure_incidents")).rows,
      [{
        event: "unregistered:api.provider.failed/new_failure_code",
        error_code: "new_failure_code",
      }],
    );
    const payload = JSON.stringify(
      (await db.query("SELECT payload FROM failure_alert_outbox")).rows,
    );
    assert(
      payload.includes("unregistered:api.provider.failed/new_failure_code"),
    );
    assert(!payload.includes("CONTENT_SENTINEL"));
    assert(!payload.includes("private-device"));
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: legacy errors never open and always get one digest summary outside top ten", async () => {
  const db = await database();
  try {
    await db.exec(
      `INSERT INTO app_logs SELECT '${base}'::timestamptz-interval '1 minute','error',
      'api.provider.failed',c.code,'same-device-'||d,v.version,'Android 16',
      '{"private":"CONTENT_SENTINEL"}','CONTENT_SENTINEL'
      FROM (VALUES ('1.5.168+553'),('1.5.198+583')) v(version)
      CROSS JOIN (VALUES (NULL::text)) c(code) CROSS JOIN generate_series(1,6) d;
      INSERT INTO app_logs SELECT '${base}'::timestamptz-interval '1 minute','error',
      'api.provider.failed','provider_invalid_request','same-device-'||d,'1.5.86+471','Linux','{}',''
      FROM generate_series(1,6) d;`,
    );
    await evaluate(db);
    assertEquals(await count(db), 0);
    assertEquals((await db.query("SELECT * FROM failure_incidents")).rows, []);
    await db.exec(
      `INSERT INTO app_logs SELECT '${base}'::timestamptz-interval '1 minute','error',
      'api.provider.failed',token,'current','1.5.198','Linux','{}',''
      FROM (SELECT token FROM failure_registry WHERE kind='code' ORDER BY token LIMIT 12) codes`,
    );
    await evaluate(db, "2026-10-29T07:00:00Z");
    await evaluate(db, "2026-10-29T07:15:00Z");
    assertEquals(await count(db), 0);
    assertEquals(await count(db, "digest"), 1);
    const payload = (await db.query<
      {
        payload: {
          keys: { event: string }[];
          legacy_uncoded: {
            rows_day: number;
            devices_day: number;
            versions: string[];
          };
        };
      }
    >(
      "SELECT payload FROM failure_alert_outbox WHERE kind='digest'",
    )).rows[0].payload;
    assertEquals(payload.keys.length, 10);
    assert(!payload.keys.some((k) => k.event === "legacy_uncoded"));
    assertEquals(payload.legacy_uncoded.rows_day, 18);
    assertEquals(payload.legacy_uncoded.devices_day, 6);
    assertEquals(payload.legacy_uncoded.versions, [
      "1.5.168+553",
      "1.5.198+583",
      "1.5.86+471",
    ]);
    await db.exec("UPDATE failure_alert_config SET last_evaluated_at=now();");
    const claimed =
      (await db.query<{ item: { kind: string; payload: typeof payload } }>(
        "SELECT claim_failure_alert() item",
      )).rows[0].item;
    assertEquals(claimed.kind, "digest");
    assertEquals(claimed.payload.legacy_uncoded, payload.legacy_uncoded);
    assert(!JSON.stringify(claimed).includes("CONTENT_SENTINEL"));
    assert(!JSON.stringify(claimed).includes("same-device"));
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: configurable numeric floor, unknown versions and malformed labels fail closed", async () => {
  const db = await database();
  try {
    assertEquals(
      (await db.query(
        "SELECT client_code_version_floor FROM failure_alert_config",
      )).rows,
      [{ client_code_version_floor: "1.5.87" }],
    );
    await db.exec(
      "UPDATE failure_alert_config SET client_code_version_floor='1.5.196'",
    );
    await db.exec(
      `INSERT INTO app_logs SELECT '${base}'::timestamptz-interval '1 minute','error',
      'api.provider.failed','new_code','d',v,'Linux','{}','CONTENT_SENTINEL'
      FROM (VALUES ('1.5.99'),('1.5.195+999'),('1.5.196+1'),('1.5.1000'),('2.0.0'),('CONTENT_SENTINEL'),(NULL)) versions(v)`,
    );
    assertEquals(
      (await db.query(
        "SELECT version,event FROM failure_client_events ORDER BY version",
      )).rows,
      [
        {
          version: "1.5.1000",
          event: "unregistered:api.provider.failed/new_code",
        },
        { version: "1.5.195+999", event: "legacy_uncoded" },
        {
          version: "1.5.196+1",
          event: "unregistered:api.provider.failed/new_code",
        },
        { version: "1.5.99", event: "legacy_uncoded" },
        {
          version: "2.0.0",
          event: "unregistered:api.provider.failed/new_code",
        },
        { version: "unknown", event: "legacy_uncoded" },
        { version: "unknown", event: "legacy_uncoded" },
      ],
    );
    await db.exec(
      `INSERT INTO app_logs VALUES ('${base}','error','CONTENT SENTINEL','CONTENT SENTINEL','d','1.5.198','Linux','{}','CONTENT_SENTINEL')`,
    );
    assertEquals(
      (await db.query(
        "SELECT event,error_code FROM failure_client_events WHERE created_at=$1",
        [base],
      )).rows,
      [{ event: "unregistered:unknown/unknown", error_code: "unknown" }],
    );
    await assertRejects(() =>
      db.exec(
        "UPDATE failure_alert_config SET client_code_version_floor='private content'",
      )
    );
  } finally {
    await db.close();
  }
});

Deno.test("security: pre-admission spikes cannot suppress admitted upstream health", async () => {
  const db = await database();
  try {
    await db.exec(`INSERT INTO failure_proxy_buckets VALUES
      ('${base}'::timestamptz-interval '1 minute','chat','upstream_http_error',5,'failure',8),
      ('${base}'::timestamptz-interval '1 minute','chat','complete',2,'success',2),
      ('${base}'::timestamptz-interval '1 minute','chat','admission_invalid',4,'failure',100)`);
    await evaluate(db);
    const codes = (await db.query<{ error_code: string }>(
      "SELECT error_code FROM failure_incidents",
    )).rows.map((r) => r.error_code);
    assert(codes.includes("upstream_http_error_5xx"));
    assert(codes.includes("admission_invalid_4xx"));
    const snapshot =
      (await db.query<{ s: { error_code: string; sample: number }[] }>(
        "SELECT failure_snapshot($1) s",
        [base],
      )).rows[0].s;
    assertEquals(
      snapshot.find((r) => r.error_code === "upstream_http_error_5xx")?.sample,
      10,
    );
  } finally {
    await db.close();
  }
});

Deno.test("security: global rolling budgets include recovery and reserve a summary; high impact claims first", async () => {
  const db = await database();
  try {
    await db.exec("UPDATE failure_alert_config SET last_evaluated_at=now()");
    const metric = {
      source: "client",
      event: "api.provider.failed",
      error_code: "provider_invalid_request",
      rows_hour: 3,
      devices_hour: 3,
      rows_day: 3,
      devices_day: 3,
      previous_rows: 0,
      first_seen: base,
      versions: [],
      platforms: [],
    };
    for (let i = 0; i < 40; i++) {
      await db.query(
        "INSERT INTO failure_alert_outbox(dedupe_key,kind,payload) VALUES($1,'opened',$2)",
        ["noise:" + i, { keys: [metric] }],
      );
    }
    await db.query(
      "INSERT INTO failure_alert_outbox(dedupe_key,kind,payload) VALUES('genuine','opened',$1)",
      [{ keys: [{ ...metric, devices_hour: 60, devices_day: 60 }] }],
    );
    const first = (await db.query<
      { item: { id: number; payload: { keys: { devices_hour: number }[] } } }
    >("SELECT claim_failure_alert() item")).rows[0].item;
    assertEquals(first.payload.keys[0].devices_hour, 60);
    await db.query("SELECT finish_failure_alert($1,true)", [first.id]);
    for (let i = 0; i < 40; i++) {
      await db.query(
        "INSERT INTO failure_alert_outbox(dedupe_key,kind,payload) VALUES($1,$2,$3)",
        ["wave:" + i, i % 2 ? "recovered" : "opened", { keys: [metric] }],
      );
      await db.exec("SELECT claim_failure_alert()");
    }
    const attempted = Number(
      (await db.query<{ n: string }>(
        "SELECT count(*) n FROM failure_alert_outbox WHERE attempted_at>now()-interval '1 hour'",
      )).rows[0].n,
    );
    assert(attempted <= 6, `hour budget exceeded: ${attempted}`);
    assertEquals(
      Number(
        (await db.query<{ n: string }>(
          "SELECT count(*) n FROM failure_alert_outbox WHERE kind='summary' AND attempted_at IS NOT NULL",
        )).rows[0].n,
      ),
      1,
    );
    await db.exec(
      "UPDATE failure_alert_outbox SET attempted_at=now()-interval '2 hours' WHERE attempted_at IS NOT NULL",
    );
    await db.query(
      `INSERT INTO failure_alert_outbox(dedupe_key,kind,payload,delivery,attempted_at)
      SELECT 'prior:'||i,'digest','{}','unknown',now()-interval '2 hours' FROM generate_series(1,23) i`,
    );
    for (let i = 0; i < 10; i++) await db.exec("SELECT claim_failure_alert()");
    assert(
      Number(
        (await db.query<{ n: string }>(
          "SELECT count(*) n FROM failure_alert_outbox WHERE attempted_at>now()-interval '24 hours'",
        )).rows[0].n,
      ) <= 30,
    );
  } finally {
    await db.close();
  }
});

Deno.test("security: registered-key flood is capped by devices, coalesced and old histories pruned", async () => {
  const db = await database();
  try {
    await db.exec(
      `INSERT INTO app_logs SELECT '${base}'::timestamptz-interval '1 minute','error',
      'api.provider.failed',token,'device-'||d,'1.5.195','Linux','{}',''
      FROM (SELECT token FROM failure_registry WHERE kind='code' AND token<>'provider_invalid_request' ORDER BY token LIMIT 110) codes
      CROSS JOIN generate_series(1,3) d`,
    );
    await seed(db, 60);
    await db.exec(
      `INSERT INTO failure_keys(source,event,error_code,first_seen,last_seen) VALUES
      ('proxy','proxy.other.failed','upstream_failed_5xx','2026-07-01','2026-07-01');
      INSERT INTO failure_incidents(source,event,error_code,opened_at,last_breach_at,metrics)
      VALUES('proxy','proxy.other.failed','upstream_failed_5xx','2026-07-01','2026-07-01','{}')`,
    );
    await evaluate(db);
    assertEquals(
      (await db.query<{ n: number }>(
        "SELECT count(*)::int n FROM failure_incidents",
      )).rows[0].n,
      100,
    );
    assertEquals(
      (await db.query<{ n: number }>(
        "SELECT count(*)::int n FROM failure_keys",
      )).rows[0].n,
      100,
    );
    assertEquals(await count(db), 1);
    const item = (await db.query<
      { payload: { keys: { devices_hour: number }[]; alert_count: number } }
    >("SELECT payload FROM failure_alert_outbox WHERE kind='opened'"))
      .rows[0];
    assertEquals(item.payload.keys[0].devices_hour, 60);
    assertEquals(item.payload.keys.length, 100);
    assertEquals(item.payload.alert_count, 100);
    assert(migration.includes("SET statement_timeout='5s'"));
  } finally {
    await db.close();
  }
});

Deno.test("security: a queued small incident that grows outranks earlier noise at delivery", async () => {
  const db = await database();
  try {
    await db.exec(
      `INSERT INTO app_logs SELECT '${base}'::timestamptz-interval '1 minute','error',
      'api.provider.failed',token,'device-'||d,'1.5.195','Linux','{}',''
      FROM (SELECT token FROM failure_registry WHERE kind='code' AND token<>'provider_invalid_request' ORDER BY token LIMIT 12) codes
      CROSS JOIN generate_series(1,4) d`,
    );
    await seed(db, 3);
    await evaluate(db);
    await seed(db, 60);
    await evaluate(db);
    await db.exec("UPDATE failure_alert_config SET last_evaluated_at=now()");
    const item = (await db.query<
      { item: { payload: { keys: { devices_hour: number }[] } } }
    >("SELECT claim_failure_alert() item")).rows[0].item;
    assertEquals(item.payload.keys[0].devices_hour, 60);
    assert(item.payload.keys.length <= 10);
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: registry snapshots restore missing tokens and remove retired tokens idempotently", async () => {
  const db = await database();
  try {
    const before =
      (await db.query("SELECT * FROM failure_registry ORDER BY kind,token"))
        .rows;
    assert(before.length > 0);
    await db.exec(
      "DELETE FROM failure_registry WHERE token='provider_invalid_request'; INSERT INTO failure_registry VALUES ('code','retired_fixture')",
    );
    await applyRegistries(db);
    await applyRegistries(db);
    assertEquals(
      (await db.query("SELECT * FROM failure_registry ORDER BY kind,token"))
        .rows,
      before,
    );
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: first install backfills registered history after the snapshot; repeat sync preserves older first-seen", async () => {
  const db = await database(
    `INSERT INTO app_logs(created_at,level,event,error_code,device_id,app_version)
    VALUES(now()-interval '29 days','error','api.provider.failed','provider_invalid_request','private-fixture','1.5.195')`,
  );
  try {
    assertEquals(
      (await db.query(`SELECT event,error_code,
      first_seen=(SELECT min(created_at) FROM app_logs) AS original
      FROM failure_keys`)).rows,
      [{
        event: "api.provider.failed",
        error_code: "provider_invalid_request",
        original: true,
      }],
    );
    await db.exec(
      "UPDATE failure_keys SET first_seen=first_seen-interval '30 days'",
    );
    const earlier =
      (await db.query("SELECT first_seen FROM failure_keys")).rows;
    await applyRegistries(db);
    assertEquals(
      (await db.query("SELECT first_seen FROM failure_keys")).rows,
      earlier,
    );
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: migration retires mixed incidents and queued mail without a recovery alert", async () => {
  const db = await database(
    `INSERT INTO app_logs(created_at,level,event,error_code,device_id,app_version)
    VALUES(now()-interval '1 minute','error','api.provider.failed',NULL,'legacy-device','1.5.168+553')`,
    `
    INSERT INTO failure_keys(source,event,error_code,first_seen) VALUES ('client','unregistered','unregistered',now()) ON CONFLICT DO NOTHING;
    INSERT INTO failure_incidents(source,event,error_code,opened_at,last_breach_at,metrics)
    VALUES ('client','unregistered','unregistered',now(),now(),'{}');
    INSERT INTO failure_alert_outbox(dedupe_key,kind,payload) VALUES
    ('old-open','opened','{"keys":[{"source":"client","event":"unregistered","error_code":"unregistered"}]}'),
    ('old-digest','digest','{"keys":[{"source":"client","event":"unregistered","error_code":"unregistered"}]}'),
    ('mixed','opened','{"alert_count":2,"keys":[{"source":"client","event":"unregistered","error_code":"unregistered"},{"source":"client","event":"api.provider.failed","error_code":"provider_invalid_request"}]}');
  `,
  );
  try {
    assertEquals(
      (await db.query(
        "SELECT count(*)::int n FROM failure_incidents WHERE recovered_at IS NULL",
      )).rows,
      [{ n: 0 }],
    );
    assertEquals(
      (await db.query(
        "SELECT count(*)::int n FROM failure_keys WHERE event='unregistered'",
      )).rows,
      [{ n: 0 }],
    );
    assertEquals(
      (await db.query(
        "SELECT delivery FROM failure_alert_outbox WHERE dedupe_key='old-open'",
      )).rows,
      [{ delivery: "coalesced" }],
    );
    assertEquals(
      (await db.query(
        "SELECT payload->'keys' keys FROM failure_alert_outbox WHERE dedupe_key='mixed'",
      )).rows,
      [{
        keys: [{
          source: "client",
          event: "api.provider.failed",
          error_code: "provider_invalid_request",
        }],
      }],
    );
    assertEquals(
      (await db.query(
        "SELECT (payload->>'alert_count')::int n FROM failure_alert_outbox WHERE dedupe_key='mixed'",
      )).rows,
      [{ n: 1 }],
    );
    const digest = (await db.query<
      {
        payload: {
          keys: unknown[];
          legacy_uncoded: { rows_day: number };
          open_incidents: unknown[];
          open_incident_count: number;
        };
      }
    >(
      "SELECT payload FROM failure_alert_outbox WHERE dedupe_key='old-digest'",
    )).rows[0].payload;
    assertEquals(digest.keys, []);
    assertEquals(digest.legacy_uncoded.rows_day, 1);
    assertEquals(digest.open_incidents, []);
    assertEquals(digest.open_incident_count, 0);
    assertEquals(await count(db, "recovered"), 0);
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: incident budget summaries never consume the legacy daily digest", async () => {
  const db = await database();
  try {
    await db.exec(`UPDATE failure_alert_config SET last_evaluated_at=now();
      INSERT INTO failure_alert_outbox(dedupe_key,kind,payload,delivery,attempted_at)
      SELECT 'sent:'||i,'opened','{"keys":[]}','sent',now() FROM generate_series(1,5) i;
      INSERT INTO failure_alert_outbox(dedupe_key,kind,payload) VALUES
      ('digest:test','digest','{"keys":[],"legacy_uncoded":{"rows_day":120}}'),
      ('incident:test','opened','{"keys":[{"source":"client","event":"api.provider.failed","error_code":"provider_invalid_request","devices_hour":60,"rows_hour":60}]}');`);
    const summary = (await db.query<
      { item: { id: number; kind: string; payload: Record<string, unknown> } }
    >("SELECT claim_failure_alert() item")).rows[0].item;
    assertEquals(summary.kind, "summary");
    assertEquals(summary.payload.legacy_uncoded, undefined);
    assertEquals(
      (await db.query(
        "SELECT delivery FROM failure_alert_outbox WHERE dedupe_key='digest:test'",
      )).rows,
      [{ delivery: "pending" }],
    );
    await db.query("SELECT finish_failure_alert($1,true)", [summary.id]);
    await db.exec(
      "UPDATE failure_alert_outbox SET attempted_at=now()-interval '2 hours' WHERE attempted_at IS NOT NULL",
    );
    const digest = (await db.query<
      { item: { kind: string; payload: Record<string, unknown> } }
    >("SELECT claim_failure_alert() item")).rows[0].item;
    assertEquals(digest.kind, "digest");
    assertEquals(digest.payload.legacy_uncoded, { rows_day: 120 });
  } finally {
    await db.close();
  }
});

Deno.test("failure SQL: legacy-only digest has no incident keys or spurious more-alerts count", async () => {
  const db = await database();
  try {
    await db.exec(`UPDATE failure_alert_config SET last_evaluated_at=now();
      INSERT INTO app_logs(created_at,level,event,error_code,device_id,app_version)
      SELECT '2026-10-29T06:59:00Z','error','api.provider.failed',NULL,'d-'||d,'1.5.198+583' FROM generate_series(1,6) d;`);
    await evaluate(db, "2026-10-29T07:00:00Z");
    await db.exec("UPDATE failure_alert_config SET last_evaluated_at=now()");
    assertEquals(await count(db), 0);
    const item = (await db.query<
      {
        item: {
          kind: string;
          payload: {
            keys: unknown[];
            alert_count: number;
            legacy_uncoded: { rows_day: number };
          };
        };
      }
    >("SELECT claim_failure_alert() item")).rows[0].item;
    assertEquals(item.kind, "digest");
    assertEquals(item.payload.keys, []);
    assertEquals(item.payload.alert_count, 0);
    assertEquals(item.payload.legacy_uncoded.rows_day, 6);
  } finally {
    await db.close();
  }
});
