// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals } from "@std/assert";

const accountingMigrationUrl = new URL(
  "../../migrations/20260722140000_free_tier_atomic_accounting.sql",
  import.meta.url,
);
const ceilingsMigrationUrl = new URL(
  "../../migrations/20260724150000_free_tier_configurable_global_ceilings.sql",
  import.meta.url,
);
const requestCapMigrationUrl = new URL(
  "../../migrations/20260727122000_free_tier_request_cap.sql",
  import.meta.url,
);
const namingMigrationUrl = new URL(
  "../../migrations/20260727130000_free_tier_naming_requests.sql",
  import.meta.url,
);
const rollingWindowMigrationUrl = new URL(
  "../../migrations/20261212120000_free_tier_client_rolling_window.sql",
  import.meta.url,
);
const DEVICE = "11111111-1111-4111-8111-111111111111";
const DEVICE_TWO = "22222222-2222-4222-8222-222222222222";
const DEVICE_THREE = "33333333-3333-4333-8333-333333333333";
const CLIENT = "a".repeat(64);
const CHAT_REQUEST = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const NAMING_REQUEST = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";

function requestId(sequence: number): string {
  return `00000000-0000-4000-8000-${sequence.toString().padStart(12, "0")}`;
}

async function migratedDatabase(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE ROLE service_role BYPASSRLS;
    CREATE SCHEMA cron;
    CREATE TABLE cron.job (
      jobid BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
      jobname TEXT NOT NULL,
      schedule TEXT NOT NULL,
      command TEXT NOT NULL
    );
    CREATE FUNCTION cron.schedule(
      p_jobname TEXT,
      p_schedule TEXT,
      p_command TEXT
    )
    RETURNS BIGINT
    LANGUAGE plpgsql
    AS $$
    DECLARE
      scheduled_jobid BIGINT;
    BEGIN
      INSERT INTO cron.job(jobname, schedule, command)
      VALUES (p_jobname, p_schedule, p_command)
      RETURNING jobid INTO scheduled_jobid;
      RETURN scheduled_jobid;
    END;
    $$;
    CREATE FUNCTION cron.unschedule(p_jobid BIGINT)
    RETURNS BOOLEAN
    LANGUAGE plpgsql
    AS $$
    BEGIN
      DELETE FROM cron.job WHERE jobid = p_jobid;
      RETURN FOUND;
    END;
    $$;
    CREATE TABLE public.free_tier_usage (
      id UUID DEFAULT gen_random_uuid() PRIMARY KEY,
      device_id TEXT NOT NULL UNIQUE,
      messages_used INTEGER NOT NULL DEFAULT 0,
      total_cost_usd NUMERIC NOT NULL DEFAULT 0,
      is_exhausted BOOLEAN NOT NULL DEFAULT FALSE,
      first_used_at TIMESTAMPTZ DEFAULT now(),
      last_used_at TIMESTAMPTZ DEFAULT now()
    );
    CREATE TABLE public.free_tier_client_usage (
      client_hash TEXT PRIMARY KEY,
      messages_used INTEGER NOT NULL DEFAULT 0,
      total_cost_usd NUMERIC NOT NULL DEFAULT 0,
      is_exhausted BOOLEAN NOT NULL DEFAULT FALSE,
      first_used_at TIMESTAMPTZ DEFAULT now(),
      last_used_at TIMESTAMPTZ DEFAULT now()
    );
    CREATE TABLE public.free_tier_global_usage (
      usage_day DATE PRIMARY KEY,
      request_count INTEGER NOT NULL DEFAULT 0 CHECK (request_count >= 0),
      estimated_cost_usd NUMERIC NOT NULL DEFAULT 0
        CHECK (estimated_cost_usd >= 0),
      updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
    );
    ALTER TABLE public.free_tier_usage ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.free_tier_client_usage ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.free_tier_global_usage ENABLE ROW LEVEL SECURITY;
    GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
    GRANT ALL ON public.free_tier_usage TO service_role;
    GRANT ALL ON public.free_tier_client_usage TO service_role;
    GRANT ALL ON public.free_tier_global_usage TO service_role;
  `);
  await db.exec(await Deno.readTextFile(accountingMigrationUrl));
  await db.exec(await Deno.readTextFile(ceilingsMigrationUrl));
  await db.exec(await Deno.readTextFile(requestCapMigrationUrl));
  await db.exec(await Deno.readTextFile(namingMigrationUrl));
  return db;
}

async function rollingWindowDatabase(): Promise<PGlite> {
  const db = await migratedDatabase();
  await db.exec(await Deno.readTextFile(rollingWindowMigrationUrl));
  return db;
}

async function settledChat(
  db: PGlite,
  id: string,
  device: string,
  cost: number,
): Promise<void> {
  const reserved = await queryAsService<Record<string, unknown>>(
    db,
    `SELECT public.reserve_free_tier_request(
      '${id}', '${device}', '${CLIENT}'
    ) AS result`,
  );
  assertEquals(reserved.granted, true);
  await queryAsService(
    db,
    `SELECT public.settle_free_tier_request('${id}', TRUE, ${cost}) AS result`,
  );
}

async function queryAsService<T>(db: PGlite, sql: string): Promise<T> {
  await db.exec("SET ROLE service_role");
  try {
    const result = await db.query<{ result: T }>(sql);
    return result.rows[0].result;
  } finally {
    await db.exec("RESET ROLE");
  }
}

async function reserveNaming(
  db: PGlite,
  id: string,
): Promise<Record<string, unknown>> {
  return await queryAsService(
    db,
    `SELECT public.reserve_free_tier_naming_request(
      '${id}', '${DEVICE}', '${CLIENT}', 2000, 10
    ) AS result`,
  );
}

Deno.test("naming reservation is uncounted and coexists with chat", async () => {
  const db = await migratedDatabase();
  try {
    const reserveChat = queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.reserve_free_tier_request(
        '${CHAT_REQUEST}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    const reserveTitle = reserveNaming(db, NAMING_REQUEST);
    const [chat, naming] = await Promise.all([reserveChat, reserveTitle]);

    assertEquals(chat.granted, true);
    assertEquals(naming.granted, true);
    assertEquals(Number(naming.reserved_cost_usd) <= 0.01, true);

    const usage = await db.query<{
      device_messages: number;
      client_messages: number;
      global_requests: number;
      device_reserved: number;
      client_reserved: number;
      global_reserved: number;
    }>(`
      SELECT device.messages_used AS device_messages,
        client.messages_used AS client_messages,
        global.request_count AS global_requests,
        device.reserved_cost_usd::FLOAT8 AS device_reserved,
        client.reserved_cost_usd::FLOAT8 AS client_reserved,
        global.reserved_cost_usd::FLOAT8 AS global_reserved
      FROM public.free_tier_usage device
      JOIN public.free_tier_client_usage client
        ON client.client_hash = '${CLIENT}'
      JOIN public.free_tier_global_usage global ON TRUE
      WHERE device.device_id = '${DEVICE}'
    `);
    assertEquals(usage.rows[0], {
      device_messages: 1,
      client_messages: 1,
      global_requests: 2,
      device_reserved: 0.06,
      client_reserved: 0.06,
      global_reserved: 0.06,
    });

    const kinds = await db.query<{ kind: string; count: number }>(`
      SELECT kind, COUNT(*)::INTEGER AS count
      FROM public.free_tier_request_reservations
      GROUP BY kind ORDER BY kind
    `);
    assertEquals(kinds.rows, [
      { kind: "chat", count: 1 },
      { kind: "naming", count: 1 },
    ]);
  } finally {
    await db.close();
  }
});

Deno.test("naming refund leaves messages untouched and releases cost", async () => {
  const db = await migratedDatabase();
  try {
    await reserveNaming(db, NAMING_REQUEST);
    const refunded = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.settle_free_tier_request(
        '${NAMING_REQUEST}', FALSE, NULL
      ) AS result`,
    );
    assertEquals(refunded.code, "refunded");

    const usage = await db.query<{
      device_messages: number;
      client_messages: number;
      device_reserved: number;
      client_reserved: number;
      global_reserved: number;
    }>(`
      SELECT device.messages_used AS device_messages,
        client.messages_used AS client_messages,
        device.reserved_cost_usd::FLOAT8 AS device_reserved,
        client.reserved_cost_usd::FLOAT8 AS client_reserved,
        global.reserved_cost_usd::FLOAT8 AS global_reserved
      FROM public.free_tier_usage device
      JOIN public.free_tier_client_usage client
        ON client.client_hash = '${CLIENT}'
      JOIN public.free_tier_global_usage global ON TRUE
      WHERE device.device_id = '${DEVICE}'
    `);
    assertEquals(usage.rows[0], {
      device_messages: 0,
      client_messages: 0,
      device_reserved: 0,
      client_reserved: 0,
      global_reserved: 0,
    });
  } finally {
    await db.close();
  }
});

Deno.test("chat refund still decrements message accounting", async () => {
  const db = await migratedDatabase();
  try {
    await queryAsService(
      db,
      `SELECT public.reserve_free_tier_request(
        '${CHAT_REQUEST}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    await queryAsService(
      db,
      `SELECT public.settle_free_tier_request(
        '${CHAT_REQUEST}', FALSE, NULL
      ) AS result`,
    );

    const usage = await db.query<{
      device_messages: number;
      client_messages: number;
    }>(`
      SELECT device.messages_used AS device_messages,
        client.messages_used AS client_messages
      FROM public.free_tier_usage device
      JOIN public.free_tier_client_usage client
        ON client.client_hash = '${CLIENT}'
      WHERE device.device_id = '${DEVICE}'
    `);
    assertEquals(usage.rows[0], {
      device_messages: 0,
      client_messages: 0,
    });
  } finally {
    await db.close();
  }
});

Deno.test("the 51st naming reservation in one UTC day is denied", async () => {
  const db = await migratedDatabase();
  try {
    for (let sequence = 1; sequence <= 50; sequence++) {
      const id = requestId(sequence);
      const reserved = await reserveNaming(db, id);
      assertEquals(reserved.granted, true);
      await queryAsService(
        db,
        `SELECT public.settle_free_tier_request(
          '${id}', TRUE, 0
        ) AS result`,
      );
    }

    const denied = await reserveNaming(db, requestId(51));
    assertEquals(denied, { granted: false, code: "naming_limit" });
  } finally {
    await db.close();
  }
});

Deno.test("reaper releases stale naming cost without changing messages", async () => {
  const db = await migratedDatabase();
  try {
    await queryAsService(
      db,
      `SELECT public.reserve_free_tier_request(
        '${CHAT_REQUEST}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    await queryAsService(
      db,
      `SELECT public.settle_free_tier_request(
        '${CHAT_REQUEST}', TRUE, 0
      ) AS result`,
    );
    await reserveNaming(db, NAMING_REQUEST);
    await db.exec(`
      UPDATE public.free_tier_request_reservations
      SET created_at = statement_timestamp() - INTERVAL '16 minutes'
      WHERE request_id = '${NAMING_REQUEST}';
    `);

    const reaped = await queryAsService<number>(
      db,
      "SELECT public.reap_stale_free_tier_reservations() AS result",
    );
    assertEquals(reaped, 1);

    const usage = await db.query<{
      device_messages: number;
      client_messages: number;
      device_reserved: number;
      client_reserved: number;
      global_reserved: number;
      state: string;
    }>(`
      SELECT device.messages_used AS device_messages,
        client.messages_used AS client_messages,
        device.reserved_cost_usd::FLOAT8 AS device_reserved,
        client.reserved_cost_usd::FLOAT8 AS client_reserved,
        global.reserved_cost_usd::FLOAT8 AS global_reserved,
        reservation.state
      FROM public.free_tier_usage device
      JOIN public.free_tier_client_usage client
        ON client.client_hash = '${CLIENT}'
      JOIN public.free_tier_global_usage global ON TRUE
      JOIN public.free_tier_request_reservations reservation
        ON reservation.request_id = '${NAMING_REQUEST}'
      WHERE device.device_id = '${DEVICE}'
    `);
    assertEquals(usage.rows[0], {
      device_messages: 1,
      client_messages: 1,
      device_reserved: 0,
      client_reserved: 0,
      global_reserved: 0,
      state: "reaped",
    });
  } finally {
    await db.close();
  }
});

Deno.test("naming is refused only for per-address cost of the last 24 hours", async () => {
  const db = await rollingWindowDatabase();
  try {
    await settledChat(db, requestId(1), DEVICE_TWO, 0.6);
    await settledChat(db, requestId(2), DEVICE_THREE, 0.4);

    const denied = await reserveNaming(db, requestId(3));
    assertEquals(denied, { granted: false, code: "client_limit" });

    await db.exec(`
      UPDATE public.free_tier_request_reservations
      SET created_at = statement_timestamp() - INTERVAL '25 hours';
    `);

    const granted = await reserveNaming(db, requestId(4));
    assertEquals(granted.granted, true);
  } finally {
    await db.close();
  }
});

Deno.test("recent per-address chat messages alone never block naming", async () => {
  const db = await rollingWindowDatabase();
  try {
    for (let sequence = 1; sequence <= 20; sequence++) {
      await settledChat(
        db,
        requestId(sequence),
        sequence <= 10 ? DEVICE_TWO : DEVICE_THREE,
        0,
      );
    }

    const naming = await reserveNaming(db, requestId(21));
    assertEquals(naming.granted, true);
  } finally {
    await db.close();
  }
});
