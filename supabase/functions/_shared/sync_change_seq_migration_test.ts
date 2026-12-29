// SPDX-License-Identifier: MIT
/**
 * PGlite honestly verifies migration execution, deterministic backfill,
 * transactional allocation/rollback in one connection, trigger ordering for
 * sequential writes, the admin fallback, client-value overwrite, and the
 * authenticated horizon RPC.
 *
 * Verified by sync_change_seq_postgres_concurrency_test.ts on real PostgreSQL:
 * - T1 starts early, T2 commits first, and T1 later receives the higher seq.
 * - T2 blocks while T1 holds the head lock, with a third session observing the
 *   prior committed horizon.
 * - A third session reads the prior horizon while T1 remains uncommitted.
 * - Administrative sorted-head locking and SQLSTATE 40P01 retry under actual
 *   contention.
 *
 * PGlite is a single-connection embedded database and cannot prove
 * cross-backend lock blocking or visibility.
 */

import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";

const OWNER = "11111111-1111-4111-8111-111111111111";
const OTHER = "22222222-2222-4222-8222-222222222222";

const migrationUrl = new URL(
  "../../migrations/20260724140000_sync_change_seq_v2.sql",
  import.meta.url,
);

const pullTables = [
  "sync_folders",
  "sync_conversations",
  "sync_messages",
  "sync_tool_data",
  "sync_agent_memories",
  "sync_cost_events",
] as const;

async function migratedDatabase(): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE ROLE service_role;
    CREATE SCHEMA auth;

    CREATE TABLE auth.users (
      id UUID PRIMARY KEY
    );

    CREATE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
      SELECT NULLIF(
        current_setting('request.jwt.claim.sub', TRUE),
        ''
      )::UUID
    $$;

    INSERT INTO auth.users (id) VALUES ('${OWNER}'), ('${OTHER}');

    CREATE TABLE public.sync_folders (
      user_id UUID NOT NULL REFERENCES auth.users(id),
      sync_id TEXT NOT NULL,
      created_at TIMESTAMPTZ DEFAULT now(),
      updated_at TIMESTAMPTZ DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );
    CREATE TABLE public.sync_conversations (
      user_id UUID NOT NULL REFERENCES auth.users(id),
      sync_id TEXT NOT NULL,
      created_at TIMESTAMPTZ DEFAULT now(),
      updated_at TIMESTAMPTZ DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );
    CREATE TABLE public.sync_messages (
      user_id UUID NOT NULL REFERENCES auth.users(id),
      sync_id TEXT NOT NULL,
      created_at TIMESTAMPTZ DEFAULT now(),
      updated_at TIMESTAMPTZ DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );
    CREATE TABLE public.sync_tool_data (
      user_id UUID NOT NULL REFERENCES auth.users(id),
      sync_id TEXT NOT NULL,
      created_at TIMESTAMPTZ DEFAULT now(),
      updated_at TIMESTAMPTZ DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );
    CREATE TABLE public.sync_agent_memories (
      user_id UUID NOT NULL REFERENCES auth.users(id),
      sync_id TEXT NOT NULL,
      created_at TIMESTAMPTZ DEFAULT now(),
      updated_at TIMESTAMPTZ DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );
    CREATE TABLE public.sync_cost_events (
      user_id UUID NOT NULL REFERENCES auth.users(id),
      sync_id TEXT NOT NULL,
      created_at TIMESTAMPTZ DEFAULT now(),
      updated_at TIMESTAMPTZ DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );
    CREATE TABLE public.sync_attachments (
      user_id UUID NOT NULL REFERENCES auth.users(id),
      sync_id TEXT NOT NULL,
      created_at TIMESTAMPTZ DEFAULT now(),
      updated_at TIMESTAMPTZ DEFAULT now(),
      PRIMARY KEY (user_id, sync_id)
    );

    INSERT INTO public.sync_agent_memories (
      user_id, sync_id, created_at, updated_at
    ) VALUES (
      '${OWNER}', 'memory-a', '2026-01-01T00:00:00Z', NULL
    );
    INSERT INTO public.sync_conversations (
      user_id, sync_id, created_at, updated_at
    ) VALUES
      ('${OWNER}', 'conversation-a', '2025-01-01T00:00:00Z',
       '2026-01-01T00:00:00Z'),
      ('${OWNER}', 'conversation-b', '2025-01-01T00:00:00Z',
       '2026-01-01T00:00:00Z');
    INSERT INTO public.sync_cost_events (
      user_id, sync_id, created_at, updated_at
    ) VALUES (
      '${OWNER}', 'cost-a', '2025-01-01T00:00:00Z',
      '2026-01-01T00:00:00Z'
    );
    INSERT INTO public.sync_folders (
      user_id, sync_id, created_at, updated_at
    ) VALUES (
      '${OWNER}', 'folder-a', '2025-01-01T00:00:00Z',
      '2026-01-01T00:00:00Z'
    );
    INSERT INTO public.sync_messages (
      user_id, sync_id, created_at, updated_at
    ) VALUES
      ('${OWNER}', 'message-a', '2025-01-01T00:00:00Z',
       '2026-01-01T00:00:00Z'),
      ('${OTHER}', 'other-message', '2025-01-01T00:00:00Z',
       '2026-01-01T00:00:00.001Z');
    INSERT INTO public.sync_tool_data (
      user_id, sync_id, created_at, updated_at
    ) VALUES (
      '${OWNER}', 'tool-a', '2025-01-01T00:00:00Z',
      '2026-01-01T00:00:00Z'
    );

    DO $setup$
    DECLARE
      table_name TEXT;
    BEGIN
      FOREACH table_name IN ARRAY ARRAY[
        'sync_folders',
        'sync_conversations',
        'sync_messages',
        'sync_tool_data',
        'sync_agent_memories',
        'sync_cost_events'
      ] LOOP
        EXECUTE format(
          'ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',
          table_name
        );
        EXECUTE format(
          'GRANT SELECT, INSERT, UPDATE ON public.%I TO authenticated',
          table_name
        );
        EXECUTE format(
          'CREATE POLICY %I ON public.%I FOR ALL TO authenticated
           USING (user_id = auth.uid())
           WITH CHECK (user_id = auth.uid())',
          'test_' || table_name || '_owner',
          table_name
        );
      END LOOP;
    END
    $setup$;
  `);

  await db.exec(await Deno.readTextFile(migrationUrl));
  return db;
}

async function authenticate(db: PGlite, userId = OWNER): Promise<void> {
  await db.query(
    "SELECT set_config('request.jwt.claim.sub', $1, FALSE)",
    [userId],
  );
  await db.exec("SET ROLE authenticated");
}

async function clearAuthentication(db: PGlite): Promise<void> {
  await db.exec("RESET ROLE");
  await db.query(
    "SELECT set_config('request.jwt.claim.sub', '', FALSE)",
  );
}

Deno.test("change-seq migration backfills deterministic per-user values and heads", async () => {
  const db = await migratedDatabase();
  try {
    const union = pullTables.map((table) =>
      `SELECT '${table}'::TEXT AS table_name, user_id, sync_id,
              change_seq::TEXT
       FROM public.${table}`
    ).join(" UNION ALL ");
    const rows = await db.query<{
      table_name: string;
      user_id: string;
      sync_id: string;
      change_seq: string;
    }>(
      `SELECT table_name, user_id::TEXT, sync_id, change_seq
       FROM (${union}) AS changes
       ORDER BY user_id, change_seq::BIGINT, table_name, sync_id`,
    );

    assertEquals(rows.rows, [
      {
        table_name: "sync_agent_memories",
        user_id: OWNER,
        sync_id: "memory-a",
        change_seq: "1",
      },
      {
        table_name: "sync_conversations",
        user_id: OWNER,
        sync_id: "conversation-a",
        change_seq: "2",
      },
      {
        table_name: "sync_conversations",
        user_id: OWNER,
        sync_id: "conversation-b",
        change_seq: "3",
      },
      {
        table_name: "sync_cost_events",
        user_id: OWNER,
        sync_id: "cost-a",
        change_seq: "4",
      },
      {
        table_name: "sync_folders",
        user_id: OWNER,
        sync_id: "folder-a",
        change_seq: "5",
      },
      {
        table_name: "sync_messages",
        user_id: OWNER,
        sync_id: "message-a",
        change_seq: "6",
      },
      {
        table_name: "sync_tool_data",
        user_id: OWNER,
        sync_id: "tool-a",
        change_seq: "7",
      },
      {
        table_name: "sync_messages",
        user_id: OTHER,
        sync_id: "other-message",
        change_seq: "1",
      },
    ]);

    const validity = await db.query<{
      row_count: number;
      positive_count: number;
    }>(
      `SELECT
         COUNT(*)::INTEGER AS row_count,
         COUNT(*) FILTER (
           WHERE change_seq IS NOT NULL AND change_seq::BIGINT > 0
         )::INTEGER AS positive_count
       FROM (${union}) AS changes`,
    );
    assertEquals(validity.rows[0], {
      row_count: 8,
      positive_count: 8,
    });

    const heads = await db.query<{
      user_id: string;
      committed_head: string;
      backfill_head: string;
    }>(
      `SELECT
         user_id::TEXT,
         committed_head::TEXT,
         backfill_head::TEXT
       FROM public.user_sync_change_heads
       ORDER BY user_id`,
    );
    assertEquals(heads.rows, [
      {
        user_id: OWNER,
        committed_head: "7",
        backfill_head: "7",
      },
      {
        user_id: OTHER,
        committed_head: "1",
        backfill_head: "1",
      },
    ]);
  } finally {
    await db.close();
  }
});

Deno.test("change-seq trigger allocates increasing values for sequential writes", async () => {
  const db = await migratedDatabase();
  try {
    await authenticate(db);
    const first = await db.query<{ change_seq: string }>(
      `INSERT INTO public.sync_folders (user_id, sync_id)
       VALUES ($1, 'sequential-a')
       RETURNING change_seq::TEXT`,
      [OWNER],
    );
    const second = await db.query<{ change_seq: string }>(
      `INSERT INTO public.sync_messages (user_id, sync_id)
       VALUES ($1, 'sequential-b')
       RETURNING change_seq::TEXT`,
      [OWNER],
    );
    assertEquals(first.rows[0].change_seq, "8");
    assertEquals(second.rows[0].change_seq, "9");

    // This verifies allocation logic only. A single PGlite connection cannot
    // prove the cross-session blocking/commit-order guarantee.
    const head = await db.query<{ committed_head: string }>(
      `SELECT committed_head::TEXT
       FROM public.get_sync_change_horizon()`,
    );
    assertEquals(head.rows[0].committed_head, "9");
  } finally {
    await db.close();
  }
});

Deno.test("change-seq allocation rolls back without a permanent gap", async () => {
  const db = await migratedDatabase();
  try {
    await authenticate(db);
    await db.exec("BEGIN");
    const tentative = await db.query<{ change_seq: string }>(
      `INSERT INTO public.sync_folders (user_id, sync_id)
       VALUES ($1, 'rolled-back')
       RETURNING change_seq::TEXT`,
      [OWNER],
    );
    assertEquals(tentative.rows[0].change_seq, "8");
    await db.exec("ROLLBACK");

    const committed = await db.query<{ change_seq: string }>(
      `INSERT INTO public.sync_folders (user_id, sync_id)
       VALUES ($1, 'after-rollback')
       RETURNING change_seq::TEXT`,
      [OWNER],
    );
    assertEquals(committed.rows[0].change_seq, "8");

    const rolledBack = await db.query<{ count: number }>(
      `SELECT COUNT(*)::INTEGER AS count
       FROM public.sync_folders
       WHERE sync_id = 'rolled-back'`,
    );
    assertEquals(rolledBack.rows[0].count, 0);

    const head = await db.query<{ committed_head: string }>(
      `SELECT committed_head::TEXT
       FROM public.get_sync_change_horizon()`,
    );
    assertEquals(head.rows[0].committed_head, "8");
  } finally {
    await db.close();
  }
});

Deno.test("same-transaction parent and child writes receive ordered values", async () => {
  const db = await migratedDatabase();
  try {
    await authenticate(db);
    await db.exec("BEGIN");
    const parent = await db.query<{ change_seq: string }>(
      `INSERT INTO public.sync_conversations (user_id, sync_id)
       VALUES ($1, 'transaction-parent')
       RETURNING change_seq::TEXT`,
      [OWNER],
    );
    const child = await db.query<{ change_seq: string }>(
      `INSERT INTO public.sync_messages (user_id, sync_id)
       VALUES ($1, 'transaction-child')
       RETURNING change_seq::TEXT`,
      [OWNER],
    );
    assertEquals(parent.rows[0].change_seq, "8");
    assertEquals(child.rows[0].change_seq, "9");
    await db.exec("COMMIT");

    const committed = await db.query<{
      sync_id: string;
      change_seq: string;
    }>(
      `SELECT sync_id, change_seq::TEXT
       FROM (
         SELECT sync_id, change_seq
         FROM public.sync_conversations
         WHERE sync_id = 'transaction-parent'
         UNION ALL
         SELECT sync_id, change_seq
         FROM public.sync_messages
         WHERE sync_id = 'transaction-child'
       ) AS writes
       ORDER BY change_seq`,
    );
    assertEquals(committed.rows, [
      { sync_id: "transaction-parent", change_seq: "8" },
      { sync_id: "transaction-child", change_seq: "9" },
    ]);
  } finally {
    await db.close();
  }
});

Deno.test("admin write with null auth uid falls through to row allocation", async () => {
  const db = await migratedDatabase();
  try {
    await clearAuthentication(db);
    const result = await db.query<{ change_seq: string }>(
      `INSERT INTO public.sync_tool_data (user_id, sync_id)
       VALUES ($1, 'admin-write')
       RETURNING change_seq::TEXT`,
      [OWNER],
    );
    assertEquals(result.rows[0].change_seq, "8");
  } finally {
    await db.close();
  }
});

Deno.test("change-seq trigger overwrites a client-supplied value", async () => {
  const db = await migratedDatabase();
  try {
    await authenticate(db);
    const result = await db.query<{ change_seq: string }>(
      `INSERT INTO public.sync_cost_events (user_id, sync_id, change_seq)
       VALUES ($1, 'client-sequence', 999999)
       RETURNING change_seq::TEXT`,
      [OWNER],
    );
    assertEquals(result.rows[0].change_seq, "8");
  } finally {
    await db.close();
  }
});

Deno.test("sync horizon RPC returns v2 heads and rejects null auth uid", async () => {
  const db = await migratedDatabase();
  try {
    await authenticate(db);
    const result = await db.query<{
      protocol_version: number;
      committed_head: string;
      backfill_head: string;
    }>(
      `SELECT
         protocol_version,
         committed_head::TEXT,
         backfill_head::TEXT
       FROM public.get_sync_change_horizon()`,
    );
    assertEquals(result.rows[0], {
      protocol_version: 2,
      committed_head: "7",
      backfill_head: "7",
    });

    await clearAuthentication(db);
    await assertRejects(
      () => db.query("SELECT * FROM public.get_sync_change_horizon()"),
      Error,
      "AUTHENTICATION_REQUIRED",
    );
  } finally {
    await db.close();
  }
});
