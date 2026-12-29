// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";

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
const REQUEST_ONE = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const REQUEST_TWO = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const REQUEST_THREE = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";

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
  return db;
}

async function rollingWindowDatabase(): Promise<PGlite> {
  const db = await migratedDatabase();
  await db.exec(await Deno.readTextFile(namingMigrationUrl));
  await db.exec(await Deno.readTextFile(rollingWindowMigrationUrl));
  return db;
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

async function reserveChat(
  db: PGlite,
  id: string,
  device: string,
): Promise<Record<string, unknown>> {
  return await queryAsService(
    db,
    `SELECT public.reserve_free_tier_request(
      '${id}', '${device}', '${CLIENT}'
    ) AS result`,
  );
}

async function settle(
  db: PGlite,
  id: string,
  delivered: boolean,
  cost: number | null,
): Promise<void> {
  await queryAsService(
    db,
    `SELECT public.settle_free_tier_request(
      '${id}', ${delivered}, ${cost ?? "NULL"}
    ) AS result`,
  );
}

async function backdateReservations(db: PGlite, where = "TRUE"): Promise<void> {
  await db.exec(`
    UPDATE public.free_tier_request_reservations
    SET created_at = statement_timestamp() - INTERVAL '25 hours'
    WHERE ${where};
  `);
}

/** Twenty settled chat messages at $0.05 each: ten from each of two devices. */
async function useWholeClientAllowance(db: PGlite): Promise<void> {
  for (let sequence = 1; sequence <= 20; sequence++) {
    const id = requestId(sequence);
    const reserved = await reserveChat(
      db,
      id,
      sequence <= 10 ? DEVICE : DEVICE_TWO,
    );
    assertEquals(reserved.granted, true);
    await settle(db, id, true, 0.05);
  }
}

Deno.test("reservation atomically covers every quota bucket and is idempotent", async () => {
  const db = await migratedDatabase();
  try {
    const first = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUEST_ONE}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    assertEquals(first.granted, true);
    assertEquals(Number(first.reserved_cost_usd), 0.05);

    const repeated = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUEST_ONE}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    assertEquals(repeated.code, "idempotent_reserved");

    const rows = await db.query<{
      device_messages: number;
      client_messages: number;
      global_requests: number;
    }>(`
      SELECT device.messages_used AS device_messages,
        client.messages_used AS client_messages,
        global.request_count AS global_requests
      FROM public.free_tier_usage device
      JOIN public.free_tier_client_usage client
        ON client.client_hash = '${CLIENT}'
      JOIN public.free_tier_global_usage global ON TRUE
      WHERE device.device_id = '${DEVICE}'
    `);
    assertEquals(rows.rows[0], {
      device_messages: 1,
      client_messages: 1,
      global_requests: 1,
    });
  } finally {
    await db.close();
  }
});

Deno.test("authoritative settlement releases reserve and charges exact cost", async () => {
  const db = await migratedDatabase();
  try {
    await queryAsService(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUEST_ONE}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    const settlement = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.settle_free_tier_request(
        '${REQUEST_ONE}', TRUE, 0.012345
      ) AS result`,
    );
    assertEquals(settlement.code, "settled");
    assertEquals(Number(settlement.charged_cost_usd), 0.012345);

    const usage = await db.query<{
      total_cost_usd: number;
      reserved_cost_usd: number;
    }>(`
      SELECT total_cost_usd::FLOAT8 AS total_cost_usd,
        reserved_cost_usd::FLOAT8 AS reserved_cost_usd
      FROM public.free_tier_usage WHERE device_id = '${DEVICE}'
    `);
    assertEquals(usage.rows[0], {
      total_cost_usd: 0.012345,
      reserved_cost_usd: 0,
    });

    const second = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUEST_TWO}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    assertEquals(second.granted, true);
    assertEquals(Number(second.reserved_cost_usd), 0.05);
  } finally {
    await db.close();
  }
});

Deno.test("undelivered requests refund while missing delivered cost fails safe", async () => {
  const db = await migratedDatabase();
  try {
    await queryAsService(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUEST_ONE}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    const refunded = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.settle_free_tier_request(
        '${REQUEST_ONE}', FALSE, NULL
      ) AS result`,
    );
    assertEquals(refunded.code, "refunded");

    await queryAsService(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUEST_TWO}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    const failSafe = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.settle_free_tier_request(
        '${REQUEST_TWO}', TRUE, NULL
      ) AS result`,
    );
    assertEquals(failSafe.code, "fail_safe_charged");
    assertEquals(Number(failSafe.charged_cost_usd), 0.05);

    const usage = await db.query<{
      messages_used: number;
      total_cost_usd: number;
      is_exhausted: boolean;
    }>(`
      SELECT messages_used, total_cost_usd::FLOAT8 AS total_cost_usd,
        is_exhausted
      FROM public.free_tier_usage WHERE device_id = '${DEVICE}'
    `);
    assertEquals(usage.rows[0], {
      messages_used: 1,
      total_cost_usd: 0.05,
      is_exhausted: false,
    });
  } finally {
    await db.close();
  }
});

Deno.test("two concurrent request IDs on a fresh device are both reserved", async () => {
  const db = await migratedDatabase();
  try {
    const reserve = async (requestId: string) => {
      const result = await db.query<{ result: Record<string, unknown> }>(
        `SELECT public.reserve_free_tier_request(
          '${requestId}', '${DEVICE}', '${CLIENT}'
        ) AS result`,
      );
      return result.rows[0].result;
    };

    const [first, second] = await Promise.all([
      reserve(REQUEST_ONE),
      reserve(REQUEST_TWO),
    ]);

    assertEquals(first.granted, true);
    assertEquals(second.granted, true);
    assertEquals(Number(first.reserved_cost_usd), 0.05);
    assertEquals(Number(second.reserved_cost_usd), 0.05);

    const usage = await db.query<{
      messages_used: number;
      reserved_cost_usd: number;
    }>(`
      SELECT messages_used,
        reserved_cost_usd::FLOAT8 AS reserved_cost_usd
      FROM public.free_tier_usage
      WHERE device_id = '${DEVICE}'
    `);
    assertEquals(usage.rows[0], {
      messages_used: 2,
      reserved_cost_usd: 0.1,
    });
  } finally {
    await db.close();
  }
});

Deno.test("an old full-budget hold reports device_busy instead of exhaustion", async () => {
  const db = await migratedDatabase();
  try {
    await queryAsService(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUEST_ONE}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    await db.exec(`
      UPDATE public.free_tier_global_usage SET reserved_cost_usd = 0.50;
      UPDATE public.free_tier_client_usage SET reserved_cost_usd = 0.50
        WHERE client_hash = '${CLIENT}';
      UPDATE public.free_tier_usage SET reserved_cost_usd = 0.50
        WHERE device_id = '${DEVICE}';
      UPDATE public.free_tier_request_reservations
        SET reserved_cost_usd = 0.50
        WHERE request_id = '${REQUEST_ONE}';
    `);

    const result = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUEST_TWO}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    assertEquals(result, { granted: false, code: "device_busy" });
  } finally {
    await db.close();
  }
});

Deno.test("a positive remainder below the request cap is still reservable", async () => {
  const db = await migratedDatabase();
  try {
    await db.exec(`
      INSERT INTO public.free_tier_usage(
        device_id, total_cost_usd
      ) VALUES ('${DEVICE}', 0.49);
    `);

    const result = await queryAsService<Record<string, unknown>>(
      db,
      `SELECT public.reserve_free_tier_request(
        '${REQUEST_ONE}', '${DEVICE}', '${CLIENT}'
      ) AS result`,
    );
    assertEquals(result.granted, true);
    assertEquals(Number(result.reserved_cost_usd), 0.01);
  } finally {
    await db.close();
  }
});

Deno.test("reaper refunds only stale pending reservations", async () => {
  const db = await migratedDatabase();
  try {
    for (const requestId of [REQUEST_ONE, REQUEST_TWO, REQUEST_THREE]) {
      await queryAsService(
        db,
        `SELECT public.reserve_free_tier_request(
          '${requestId}', '${DEVICE}', '${CLIENT}'
        ) AS result`,
      );
    }
    await queryAsService(
      db,
      `SELECT public.settle_free_tier_request(
        '${REQUEST_TWO}', TRUE, 0.01
      ) AS result`,
    );
    await queryAsService(
      db,
      `SELECT public.settle_free_tier_request(
        '${REQUEST_THREE}', FALSE, NULL
      ) AS result`,
    );
    await db.exec(`
      UPDATE public.free_tier_request_reservations
      SET created_at = statement_timestamp() - INTERVAL '16 minutes';
    `);

    const terminalBefore = await db.query<{
      request_id: string;
      state: string;
      actual_cost_usd: number;
      settled_at: string;
    }>(`
      SELECT request_id::TEXT, state,
        actual_cost_usd::FLOAT8 AS actual_cost_usd,
        settled_at::TEXT
      FROM public.free_tier_request_reservations
      WHERE request_id IN ('${REQUEST_TWO}', '${REQUEST_THREE}')
      ORDER BY request_id
    `);

    const reaped = await queryAsService<number>(
      db,
      "SELECT public.reap_stale_free_tier_reservations() AS result",
    );
    assertEquals(reaped, 1);

    const pending = await db.query<{
      state: string;
      actual_cost_usd: number;
      has_settled_at: boolean;
    }>(`
      SELECT state, actual_cost_usd::FLOAT8 AS actual_cost_usd,
        settled_at IS NOT NULL AS has_settled_at
      FROM public.free_tier_request_reservations
      WHERE request_id = '${REQUEST_ONE}'
    `);
    assertEquals(pending.rows[0], {
      state: "reaped",
      actual_cost_usd: 0,
      has_settled_at: true,
    });

    const terminalAfter = await db.query<{
      request_id: string;
      state: string;
      actual_cost_usd: number;
      settled_at: string;
    }>(`
      SELECT request_id::TEXT, state,
        actual_cost_usd::FLOAT8 AS actual_cost_usd,
        settled_at::TEXT
      FROM public.free_tier_request_reservations
      WHERE request_id IN ('${REQUEST_TWO}', '${REQUEST_THREE}')
      ORDER BY request_id
    `);
    assertEquals(terminalAfter.rows, terminalBefore.rows);

    const usage = await db.query<{
      messages_used: number;
      total_cost_usd: number;
      reserved_cost_usd: number;
      is_exhausted: boolean;
    }>(`
      SELECT messages_used,
        total_cost_usd::FLOAT8 AS total_cost_usd,
        reserved_cost_usd::FLOAT8 AS reserved_cost_usd,
        is_exhausted
      FROM public.free_tier_usage
      WHERE device_id = '${DEVICE}'
    `);
    assertEquals(usage.rows[0], {
      messages_used: 1,
      total_cost_usd: 0.01,
      reserved_cost_usd: 0,
      is_exhausted: false,
    });
  } finally {
    await db.close();
  }
});

Deno.test("reapplying the migration leaves one five-minute reaper job", async () => {
  const db = await migratedDatabase();
  try {
    await db.exec(await Deno.readTextFile(requestCapMigrationUrl));

    const jobs = await db.query<{
      job_count: number;
      schedule: string;
    }>(`
      SELECT COUNT(*)::INTEGER AS job_count, MIN(schedule) AS schedule
      FROM cron.job
      WHERE jobname = 'unboundchat-free-tier-reservation-reaper-v1'
    `);
    assertEquals(jobs.rows[0], {
      job_count: 1,
      schedule: "*/5 * * * *",
    });
  } finally {
    await db.close();
  }
});

Deno.test("public roles cannot call accounting RPCs", async () => {
  const db = await migratedDatabase();
  try {
    for (const role of ["anon", "authenticated"]) {
      await db.exec(`SET ROLE ${role}`);
      try {
        await assertRejects(() =>
          db.exec(`SELECT public.reserve_free_tier_request(
            '${REQUEST_ONE}', '${DEVICE}', '${CLIENT}'
          )`)
        );
      } finally {
        await db.exec("RESET ROLE");
      }
    }
  } finally {
    await db.close();
  }
});

Deno.test("the per-address limit recovers once its usage is older than 24 hours", async () => {
  const db = await rollingWindowDatabase();
  try {
    await useWholeClientAllowance(db);

    const denied = await reserveChat(db, REQUEST_ONE, DEVICE_THREE);
    assertEquals(denied, { granted: false, code: "client_limit" });

    await backdateReservations(db);

    const granted = await reserveChat(db, REQUEST_TWO, DEVICE_THREE);
    assertEquals(granted.granted, true);
    assertEquals(Number(granted.reserved_cost_usd), 0.05);
  } finally {
    await db.close();
  }
});

Deno.test("a recent in-flight hold counts toward the per-address limit and a refund does not", async () => {
  const db = await rollingWindowDatabase();
  try {
    for (let sequence = 1; sequence <= 20; sequence++) {
      const id = requestId(sequence);
      await reserveChat(db, id, sequence <= 10 ? DEVICE : DEVICE_TWO);
      if (sequence < 20) await settle(db, id, true, 0.01);
    }

    const denied = await reserveChat(db, REQUEST_ONE, DEVICE_THREE);
    assertEquals(denied, { granted: false, code: "client_limit" });

    await settle(db, requestId(20), false, null);

    const granted = await reserveChat(db, REQUEST_TWO, DEVICE_THREE);
    assertEquals(granted.granted, true);
  } finally {
    await db.close();
  }
});

Deno.test("per-address cost counts only the last 24 hours", async () => {
  const db = await rollingWindowDatabase();
  try {
    await reserveChat(db, requestId(1), DEVICE);
    await settle(db, requestId(1), true, 0.6);
    await reserveChat(db, requestId(2), DEVICE_TWO);
    await settle(db, requestId(2), true, 0.4);

    const denied = await reserveChat(db, REQUEST_ONE, DEVICE_THREE);
    assertEquals(denied, { granted: false, code: "client_limit" });

    await backdateReservations(db);

    const granted = await reserveChat(db, REQUEST_TWO, DEVICE_THREE);
    assertEquals(granted.granted, true);
    assertEquals(Number(granted.reserved_cost_usd), 0.05);
  } finally {
    await db.close();
  }
});

Deno.test("public roles cannot read per-address window usage", async () => {
  const db = await rollingWindowDatabase();
  try {
    for (const role of ["anon", "authenticated"]) {
      await db.exec(`SET ROLE ${role}`);
      try {
        await assertRejects(() =>
          db.exec(
            `SELECT * FROM public.free_tier_client_window_usage('${CLIENT}')`,
          )
        );
      } finally {
        await db.exec("RESET ROLE");
      }
    }
  } finally {
    await db.close();
  }
});
