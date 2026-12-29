// SPDX-License-Identifier: MIT
import { PGlite } from "@electric-sql/pglite";
import { assertEquals, assertRejects } from "@std/assert";

const TARGET = "11111111-1111-4111-8111-111111111111";
const SECOND = "22222222-2222-4222-8222-222222222222";
const CAPABILITY = "a".repeat(64);
const LEGACY_COMPLETED = "33333333-3333-4333-8333-333333333333";
const LEGACY_CAPABILITY = "b".repeat(64);
const MIGRATED_AUTH = "66666666-6666-4666-8666-666666666666";
const MIGRATED_VERIFYING = "77777777-7777-4777-8777-777777777777";
const HISTORICAL_COMPLETED = "88888888-8888-4888-8888-888888888888";
const NEW_OPERATION = "44444444-4444-4444-8444-444444444444";

async function migratedDatabase(
  options: { liveLeaseBeforeHermes?: boolean } = {},
): Promise<PGlite> {
  const db = new PGlite();
  await db.waitReady;
  await db.exec(`
    CREATE ROLE anon;
    CREATE ROLE authenticated;
    CREATE ROLE service_role;
    CREATE SCHEMA auth;
    CREATE SCHEMA extensions;
    CREATE FUNCTION extensions.gen_random_uuid() RETURNS UUID
      LANGUAGE sql AS $$ SELECT pg_catalog.gen_random_uuid() $$;
    CREATE TABLE auth.users (id UUID PRIMARY KEY);
    CREATE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
      SELECT NULLIF(current_setting('request.jwt.claim.sub', TRUE), '')::UUID
    $$;
    CREATE FUNCTION auth.role() RETURNS TEXT LANGUAGE sql STABLE AS $$
      SELECT NULLIF(current_setting('request.jwt.claim.role', TRUE), '')
    $$;
    CREATE TABLE public.account_deletion_receipts (
      user_id UUID PRIMARY KEY,
      capability_hash TEXT NOT NULL CHECK (capability_hash ~ '^[0-9a-f]{64}$'),
      status TEXT NOT NULL DEFAULT 'prepared'
        CHECK (status IN ('prepared', 'completed')),
      created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      completed_at TIMESTAMPTZ,
      expires_at TIMESTAMPTZ NOT NULL DEFAULT now() + INTERVAL '30 days'
    );
    CREATE INDEX account_deletion_receipts_expires_at_idx
      ON public.account_deletion_receipts(expires_at);
    CREATE TABLE public.admin_operation_events (
      event_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
      operation_id UUID NOT NULL,
      actor_user_id UUID NOT NULL,
      action TEXT NOT NULL,
      stage TEXT NOT NULL,
      target_user_id UUID,
      target_ref TEXT,
      error_code TEXT,
      metadata JSONB NOT NULL DEFAULT '{}'::JSONB,
      created_at TIMESTAMPTZ NOT NULL DEFAULT now()
    );
    CREATE TABLE public.profiles (id UUID PRIMARY KEY REFERENCES auth.users(id));
    CREATE TABLE public.user_sync_profiles (
      id UUID PRIMARY KEY REFERENCES auth.users(id),
      is_deleted BOOLEAN DEFAULT FALSE,
      encryption_salt TEXT
    );
    CREATE TABLE public.sync_folders (user_id UUID REFERENCES auth.users(id));
    CREATE TABLE public.sync_conversations (user_id UUID REFERENCES auth.users(id));
    CREATE TABLE public.sync_messages (user_id UUID REFERENCES auth.users(id));
    CREATE TABLE public.sync_attachments (user_id UUID REFERENCES auth.users(id));
    CREATE TABLE public.sync_tool_data (user_id UUID REFERENCES auth.users(id));
    CREATE TABLE public.sync_agent_memories (user_id UUID REFERENCES auth.users(id));
    CREATE TABLE public.sync_cost_events (user_id UUID REFERENCES auth.users(id));
    CREATE TABLE public.user_subscriptions (user_id UUID REFERENCES auth.users(id));
    CREATE TABLE public.user_devices (user_id UUID REFERENCES auth.users(id));
    CREATE TABLE public.sync_encryption_reset_guards
      (user_id UUID REFERENCES auth.users(id));
    CREATE TABLE public.sync_session_reset_generations
      (user_id UUID REFERENCES auth.users(id));
    CREATE TABLE public.sync_session_ciphertext_capabilities
      (user_id UUID REFERENCES auth.users(id));
    CREATE TABLE public.sync_account_ciphertext_epochs
      (user_id UUID REFERENCES auth.users(id));
    CREATE TABLE public.revenuecat_webhook_events
      (user_id UUID REFERENCES auth.users(id));
    CREATE TABLE public.ai_content_reports (user_id UUID);
    CREATE TABLE public.developer_contacts (user_id UUID);
    CREATE TABLE public.app_logs (
      id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
      user_id TEXT
    );
    CREATE FUNCTION public.is_current_sync_session_generation(UUID)
      RETURNS BOOLEAN LANGUAGE sql AS $$ SELECT TRUE $$;
    INSERT INTO auth.users(id) VALUES ('${TARGET}'), ('${SECOND}');
    INSERT INTO public.user_sync_profiles(id, encryption_salt)
      VALUES ('${TARGET}', 'active');
    INSERT INTO public.account_deletion_receipts(user_id, capability_hash)
      VALUES ('${TARGET}', '${CAPABILITY}');
    INSERT INTO public.account_deletion_receipts(
      user_id,
      capability_hash,
      status,
      completed_at
    ) VALUES (
      '${LEGACY_COMPLETED}',
      '${LEGACY_CAPABILITY}',
      'completed',
      now()
    );
    INSERT INTO public.sync_messages(user_id)
      SELECT '${TARGET}' FROM generate_series(1, 501);
    INSERT INTO public.app_logs(user_id) VALUES ('${TARGET}');
  `);
  const migrationUrl = new URL(
    "../../migrations/20260722010000_delete_user_saga.sql",
    import.meta.url,
  );
  const migration = (await Deno.readTextFile(migrationUrl)).replace(
    "CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;",
    "-- pgcrypto shimmed by migration test",
  );
  await db.exec(migration);
  await db.exec(`
    INSERT INTO auth.users(id) VALUES
      ('${MIGRATED_AUTH}'), ('${MIGRATED_VERIFYING}');
    INSERT INTO public.account_deletion_receipts(
      user_id, capability_hash, caller_kind, actor_user_id, status,
      quiesce_until, completed_at, expires_at
    ) VALUES
      ('${MIGRATED_AUTH}', '${"c".repeat(64)}', 'self', '${MIGRATED_AUTH}',
       'auth', now(), NULL, NULL),
      ('${MIGRATED_VERIFYING}', '${"d".repeat(64)}', 'self',
       '${MIGRATED_VERIFYING}', 'verifying', now(), NULL, NULL),
      ('${HISTORICAL_COMPLETED}', '${"e".repeat(64)}', 'self',
       '${HISTORICAL_COMPLETED}', 'completed', now(), now(),
       now() + INTERVAL '30 days');
    INSERT INTO public.account_deletion_tombstones(
      user_id, operation_id, capability_hash, caller_kind, actor_user_id,
      deleted_at
    )
    SELECT user_id, operation_id, capability_hash, caller_kind, actor_user_id,
      completed_at
    FROM public.account_deletion_receipts
    WHERE user_id = '${HISTORICAL_COMPLETED}';
  `);
  const hermesMigrationUrl = new URL(
    "../../migrations/20260907000716_hermes_account_deletion_stage.sql",
    import.meta.url,
  );
  if (options.liveLeaseBeforeHermes) {
    await db.query(
      `UPDATE public.account_deletion_receipts
       SET lease_token = $2, lease_expires_at = now() + INTERVAL '2 minutes'
       WHERE user_id = $1`,
      [TARGET, "55555555-5555-4555-8555-555555555555"],
    );
  }
  try {
    await db.exec(await Deno.readTextFile(hermesMigrationUrl));
  } catch (error) {
    await db.close();
    throw error;
  }
  const mediaProofMigrationUrl = new URL(
    "../../migrations/20260910051751_hermes_media_terminal_proof.sql",
    import.meta.url,
  );
  await db.exec(await Deno.readTextFile(mediaProofMigrationUrl));
  const allowlistRepairUrl = new URL(
    "../../migrations/20260924100000_account_deletion_allowlist_repair.sql",
    import.meta.url,
  );
  await db.exec(await Deno.readTextFile(allowlistRepairUrl));
  await db.exec(
    "SELECT set_config('request.jwt.claim.role', 'service_role', FALSE)",
  );
  return db;
}

Deno.test("migration executes and preserves an in-flight capability row", async () => {
  const db = await migratedDatabase();
  try {
    const result = await db.query<{
      capability_hash: string;
      status: string;
      expires_at: string | null;
      quiesce_ok: boolean;
    }>(
      `
      SELECT capability_hash, status, expires_at,
        quiesce_until >= created_at + INTERVAL '18 minutes' AS quiesce_ok
      FROM public.account_deletion_receipts WHERE user_id = $1
    `,
      [TARGET],
    );
    assertEquals(result.rows[0].capability_hash, CAPABILITY);
    assertEquals(result.rows[0].status, "quiescing");
    assertEquals(result.rows[0].expires_at, null);
    assertEquals(result.rows[0].quiesce_ok, true);
  } finally {
    await db.close();
  }
});

Deno.test("Hermes migration refuses to run while a deletion lease is live", async () => {
  await assertRejects(
    () => migratedDatabase({ liveLeaseBeforeHermes: true }),
    Error,
    "account_deletion_live_lease",
  );
});

Deno.test("new operations require the seven-argument required binding", async () => {
  const db = await migratedDatabase();
  try {
    const capability = "f".repeat(64);
    await assertRejects(
      () =>
        db.query(
          "SELECT * FROM public.begin_account_deletion($1, $2, 'self', $1)",
          [NEW_OPERATION, capability],
        ),
      Error,
      "hermes_configuration_required",
    );
    const created = await db.query<{
      user_id: string;
      hermes_policy: string;
      hermes_target_origin: string;
      hermes_inventory_baseline_id: string;
    }>(
      `SELECT user_id::TEXT, hermes_policy, hermes_target_origin,
        hermes_inventory_baseline_id
       FROM public.begin_account_deletion(
         $1, $2, 'self', $1, 'required',
         'https://relay.example.test', 'baseline-v1'
       )`,
      [NEW_OPERATION, capability],
    );
    assertEquals(created.rows, [{
      user_id: NEW_OPERATION,
      hermes_policy: "required",
      hermes_target_origin: "https://relay.example.test",
      hermes_inventory_baseline_id: "baseline-v1",
    }]);
    await assertRejects(() =>
      db.query(
        `SELECT * FROM public.begin_account_deletion(
          $1, $2, 'self', $1, 'required',
          'https://relay.example.test:443', 'baseline-v1'
        )`,
        ["99999999-9999-4999-8999-999999999999", "9".repeat(64)],
      )
    );
  } finally {
    await db.close();
  }
});

Deno.test("legacy completed receipt resumes exhaustive cleanup", async () => {
  const db = await migratedDatabase();
  try {
    const result = await db.query<{
      capability_hash: string;
      status: string;
      completed_at: string | null;
      expires_at: string | null;
    }>(
      `
      SELECT capability_hash, status, completed_at, expires_at
      FROM public.account_deletion_receipts
      WHERE user_id = $1
    `,
      [LEGACY_COMPLETED],
    );
    assertEquals(result.rows, [{
      capability_hash: LEGACY_CAPABILITY,
      status: "external_storage",
      completed_at: null,
      expires_at: null,
    }]);
  } finally {
    await db.close();
  }
});

Deno.test("migration enforces operation binding and write blocking", async () => {
  const db = await migratedDatabase();
  try {
    await assertRejects(() =>
      db.query(`SELECT * FROM public.begin_account_deletion($1, $2, $3, $4)`, [
        SECOND,
        CAPABILITY,
        "self",
        SECOND,
      ])
    );
    await assertRejects(() =>
      db.query("INSERT INTO public.sync_messages(user_id) VALUES ($1)", [
        TARGET,
      ])
    );
    await assertRejects(() =>
      db.query(
        "UPDATE public.sync_messages SET user_id = $1 WHERE user_id = $2",
        [SECOND, TARGET],
      )
    );
    await db.query(
      `UPDATE public.account_deletion_receipts
       SET status = 'completed', completed_at = now(),
           expires_at = now() + INTERVAL '30 days'
       WHERE user_id = $1`,
      [TARGET],
    );
    await assertRejects(() =>
      db.query("INSERT INTO public.sync_messages(user_id) VALUES ($1)", [
        TARGET,
      ])
    );
    await db.query(
      "SELECT set_config('request.jwt.claim.sub', $1, FALSE)",
      [TARGET],
    );
    const active = await db.query<{ active: boolean }>(
      "SELECT public.is_sync_profile_active($1) AS active",
      [TARGET],
    );
    assertEquals(active.rows[0].active, false);
    await db.query("INSERT INTO public.sync_messages(user_id) VALUES ($1)", [
      SECOND,
    ]);
  } finally {
    await db.close();
  }
});

Deno.test("relational cleanup deletes bounded pages and proves exhaustion", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    await db.query(
      `UPDATE public.account_deletion_receipts
       SET status = 'relational', lease_token = $2,
           lease_expires_at = now() + INTERVAL '2 minutes'
       WHERE user_id = $1`,
      [TARGET, lease],
    );
    const operation = await db.query<{ operation_id: string }>(
      "SELECT operation_id FROM public.account_deletion_receipts WHERE user_id = $1",
      [TARGET],
    );
    const first = await db.query<{
      result: {
        complete: boolean;
        deleted: Record<string, number>;
        residuals: Record<string, number>;
      };
    }>(
      "SELECT public.delete_account_relational_data($1, $2) AS result",
      [operation.rows[0].operation_id, lease],
    );
    assertEquals(first.rows[0].result.complete, false);
    assertEquals(first.rows[0].result.deleted.sync_messages, 500);
    assertEquals(first.rows[0].result.residuals.sync_messages, 1);
    assertEquals(first.rows[0].result.deleted.app_logs, 1);
    assertEquals(first.rows[0].result.residuals.app_logs, 0);
    assertEquals(first.rows[0].result.deleted.sync_agent_runs, 0);
    assertEquals(first.rows[0].result.residuals.sync_agent_runs, 0);
    assertEquals(first.rows[0].result.deleted.user_sync_change_heads, 0);
    assertEquals(first.rows[0].result.residuals.user_sync_change_heads, 0);

    const second = await db.query<{
      result: {
        complete: boolean;
        deleted: Record<string, number>;
        residuals: Record<string, number>;
      };
    }>(
      "SELECT public.delete_account_relational_data($1, $2) AS result",
      [operation.rows[0].operation_id, lease],
    );
    assertEquals(second.rows[0].result.complete, true);
    assertEquals(second.rows[0].result.deleted.sync_messages, 1);
    assertEquals(second.rows[0].result.residuals.sync_messages, 0);
  } finally {
    await db.close();
  }
});

Deno.test("latest relational sweep keeps verifying and new table behavior", async () => {
  const db = await migratedDatabase();
  try {
    await db.exec(`
      CREATE TABLE public.sync_agent_runs (
        user_id UUID REFERENCES auth.users(id)
      );
      CREATE TABLE public.user_sync_change_heads (
        user_id UUID PRIMARY KEY REFERENCES auth.users(id)
      );
    `);
    await installCurrentCatalogAllowlist(db);
    const lease = "55555555-5555-4555-8555-555555555555";
    const operationId = await prepareHermesLease(db, TARGET, lease);
    await bindAndCheckpointHermes(db, operationId, TARGET, lease);
    await db.query(
      `SELECT * FROM public.checkpoint_account_deletion(
        $1, $2, 'auth', 'verifying', '{}'::JSONB
      )`,
      [operationId, lease],
    );
    await db.query(
      `INSERT INTO public.sync_agent_runs(user_id)
       SELECT $1 FROM generate_series(1, 501)`,
      [TARGET],
    );
    await db.query(
      "INSERT INTO public.user_sync_change_heads(user_id) VALUES ($1)",
      [TARGET],
    );

    const first = await db.query<{
      result: {
        complete: boolean;
        deleted: Record<string, number>;
        residuals: Record<string, number>;
      };
    }>(
      "SELECT public.delete_account_relational_data($1, $2) AS result",
      [operationId, lease],
    );
    assertEquals(first.rows[0].result.complete, false);
    assertEquals(first.rows[0].result.deleted.sync_agent_runs, 500);
    assertEquals(first.rows[0].result.residuals.sync_agent_runs, 1);
    assertEquals(first.rows[0].result.deleted.user_sync_change_heads, 1);
    assertEquals(first.rows[0].result.residuals.user_sync_change_heads, 0);

    const second = await db.query<{
      result: {
        complete: boolean;
        deleted: Record<string, number>;
        residuals: Record<string, number>;
      };
    }>(
      "SELECT public.delete_account_relational_data($1, $2) AS result",
      [operationId, lease],
    );
    assertEquals(second.rows[0].result.complete, true);
    assertEquals(second.rows[0].result.deleted.sync_agent_runs, 1);
    assertEquals(second.rows[0].result.residuals.sync_agent_runs, 0);
  } finally {
    await db.close();
  }
});

Deno.test("old relational checkpoint cannot skip Hermes proof", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    await db.query(
      `UPDATE public.account_deletion_receipts
       SET status = 'relational', lease_token = $2,
           lease_expires_at = now() + INTERVAL '2 minutes'
       WHERE user_id = $1`,
      [TARGET, lease],
    );
    const operation = await db.query<{ operation_id: string }>(
      "SELECT operation_id FROM public.account_deletion_receipts WHERE user_id = $1",
      [TARGET],
    );

    await assertRejects(() =>
      db.query(
        `SELECT * FROM public.checkpoint_account_deletion(
          $1, $2, 'relational', 'auth', '{}'::JSONB
        )`,
        [operation.rows[0].operation_id, lease],
      )
    );
  } finally {
    await db.close();
  }
});

Deno.test("legacy Auth work is moved to Hermes with an audit marker", async () => {
  const db = await migratedDatabase();
  try {
    const rows = await db.query<{
      user_id: string;
      status: string;
      original_status: string;
      migrated_at: string;
    }>(
      `SELECT user_id::TEXT, status,
        progress ->> 'hermes_original_status' AS original_status,
        progress ->> 'hermes_migrated_at' AS migrated_at
       FROM public.account_deletion_receipts
       WHERE user_id IN ($1, $2)
       ORDER BY user_id`,
      [MIGRATED_AUTH, MIGRATED_VERIFYING],
    );
    assertEquals(rows.rows.map((row) => row.status), ["hermes", "hermes"]);
    assertEquals(
      rows.rows.map((row) => row.original_status),
      ["auth", "verifying"],
    );
    assertEquals(
      rows.rows.every((row) => Date.parse(row.migrated_at) > 0),
      true,
    );
  } finally {
    await db.close();
  }
});

Deno.test("legacy Hermes binding is lease-bound, one-way, and idempotent", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    const operationId = await prepareHermesLease(db, TARGET, lease);
    const call = () =>
      db.query(
        `SELECT * FROM public.bind_account_deletion_hermes_required(
          $1, $2, 'self', $2, $3,
          'https://relay.example.test', 'baseline-v1'
        )`,
        [operationId, TARGET, lease],
      );
    await call();
    await call();

    const bound = await db.query<{
      policy: string;
      origin: string;
      baseline: string;
    }>(
      `SELECT hermes_policy AS policy, hermes_target_origin AS origin,
        hermes_inventory_baseline_id AS baseline
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [operationId],
    );
    assertEquals(bound.rows, [{
      policy: "required",
      origin: "https://relay.example.test",
      baseline: "baseline-v1",
    }]);

    for (
      const parameters of [
        [
          "99999999-9999-4999-8999-999999999999",
          TARGET,
          "self",
          TARGET,
          lease,
          "https://relay.example.test",
          "baseline-v1",
        ],
        [
          operationId,
          SECOND,
          "self",
          SECOND,
          lease,
          "https://relay.example.test",
          "baseline-v1",
        ],
        [
          operationId,
          TARGET,
          "admin",
          SECOND,
          lease,
          "https://relay.example.test",
          "baseline-v1",
        ],
        [
          operationId,
          TARGET,
          "self",
          SECOND,
          lease,
          "https://relay.example.test",
          "baseline-v1",
        ],
        [
          operationId,
          TARGET,
          "self",
          TARGET,
          "99999999-9999-4999-8999-999999999999",
          "https://relay.example.test",
          "baseline-v1",
        ],
        [
          operationId,
          TARGET,
          "self",
          TARGET,
          lease,
          "https://other.example.test",
          "baseline-v1",
        ],
        [
          operationId,
          TARGET,
          "self",
          TARGET,
          lease,
          "https://relay.example.test",
          "baseline-v2",
        ],
      ]
    ) {
      await assertRejects(() =>
        db.query(
          `SELECT * FROM public.bind_account_deletion_hermes_required(
            $1, $2, $3, $4, $5, $6, $7
          )`,
          parameters,
        )
      );
    }
    await assertRejects(() =>
      db.query(
        `UPDATE public.account_deletion_receipts
         SET hermes_policy = 'historical_unknown',
             hermes_target_origin = NULL,
             hermes_inventory_baseline_id = NULL
         WHERE operation_id = $1`,
        [operationId],
      )
    );
    for (
      const mutation of [
        "hermes_target_origin = 'https://other.example.test'",
        "hermes_inventory_baseline_id = 'baseline-v2'",
        `hermes_policy = 'pre_hermes_not_applicable',
         hermes_target_origin = NULL,
         hermes_inventory_baseline_id = NULL`,
      ]
    ) {
      await assertRejects(() =>
        db.query(
          `UPDATE public.account_deletion_receipts SET ${mutation}
           WHERE operation_id = $1`,
          [operationId],
        )
      );
    }
  } finally {
    await db.close();
  }
});

Deno.test("expired Hermes leases cannot bind before network work", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    const operationId = await prepareHermesLease(db, TARGET, lease);
    await db.query(
      `UPDATE public.account_deletion_receipts
       SET lease_expires_at = now() - INTERVAL '1 second'
       WHERE operation_id = $1`,
      [operationId],
    );
    await assertRejects(
      () =>
        db.query(
          `SELECT * FROM public.bind_account_deletion_hermes_required(
            $1, $2, 'self', $2, $3,
            'https://relay.example.test', 'baseline-v1'
          )`,
          [operationId, TARGET, lease],
        ),
      Error,
      "deletion_lease_lost",
    );
  } finally {
    await db.close();
  }
});

Deno.test("Hermes binding rejects every null authority without mutation", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    const operationId = await prepareHermesLease(db, TARGET, lease);
    const valid: (string | null)[] = [
      operationId,
      TARGET,
      "self",
      TARGET,
      lease,
      "https://relay.example.test",
      "baseline-v1",
    ];
    for (const index of [0, 1, 2, 3]) {
      const parameters = [...valid];
      parameters[index] = null;
      const error = await assertRejects(
        () =>
          db.query(
            `SELECT * FROM public.bind_account_deletion_hermes_required(
              $1, $2, $3, $4, $5, $6, $7
            )`,
            parameters,
          ),
        Error,
        "invalid_operation_binding",
      );
      assertEquals((error as Error & { code?: string }).code, "22023");
    }
    for (const index of [5, 6]) {
      const parameters = [...valid];
      parameters[index] = null;
      const error = await assertRejects(
        () =>
          db.query(
            `SELECT * FROM public.bind_account_deletion_hermes_required(
              $1, $2, $3, $4, $5, $6, $7
            )`,
            parameters,
          ),
        Error,
        "invalid_hermes_target",
      );
      assertEquals((error as Error & { code?: string }).code, "22023");
    }
    const nullLease = [...valid];
    nullLease[4] = null;
    const nullLeaseError = await assertRejects(
      () =>
        db.query(
          `SELECT * FROM public.bind_account_deletion_hermes_required(
            $1, $2, $3, $4, $5, $6, $7
          )`,
          nullLease,
        ),
      Error,
      "deletion_lease_lost",
    );
    assertEquals(
      (nullLeaseError as Error & { code?: string }).code,
      "40001",
    );
    await db.query(
      `UPDATE public.account_deletion_receipts
       SET lease_token = NULL, lease_expires_at = NULL
       WHERE operation_id = $1`,
      [operationId],
    );
    const missingLeaseError = await assertRejects(
      () =>
        db.query(
          `SELECT * FROM public.bind_account_deletion_hermes_required(
            $1, $2, $3, $4, $5, $6, $7
          )`,
          valid,
        ),
      Error,
      "deletion_lease_lost",
    );
    assertEquals(
      (missingLeaseError as Error & { code?: string }).code,
      "40001",
    );
    const unchanged = await db.query<{
      policy: string;
      origin: string | null;
      baseline: string | null;
    }>(
      `SELECT hermes_policy AS policy, hermes_target_origin AS origin,
              hermes_inventory_baseline_id AS baseline
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [operationId],
    );
    assertEquals(unchanged.rows, [{
      policy: "historical_unknown",
      origin: null,
      baseline: null,
    }]);
  } finally {
    await db.close();
  }
});

Deno.test("Hermes binding checks the clock after the transaction starts", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    const operationId = await prepareHermesLease(db, TARGET, lease);
    await db.exec("BEGIN");
    try {
      await db.query("SELECT pg_catalog.now() AS transaction_started_at");
      await db.query(
        `UPDATE public.account_deletion_receipts
         SET lease_expires_at = pg_catalog.clock_timestamp()
           + INTERVAL '40 milliseconds'
         WHERE operation_id = $1`,
        [operationId],
      );
      await db.query("SELECT pg_catalog.pg_sleep(0.08)");
      await assertRejects(
        () =>
          db.query(
            `SELECT * FROM public.bind_account_deletion_hermes_required(
              $1, $2, 'self', $2, $3,
              'https://relay.example.test', 'baseline-v1'
            )`,
            [operationId, TARGET, lease],
          ),
        Error,
        "deletion_lease_lost",
      );
    } finally {
      await db.exec("ROLLBACK");
    }
  } finally {
    await db.close();
  }
});

Deno.test("a later lease cannot replace the pinned Hermes target", async () => {
  const db = await migratedDatabase();
  try {
    const firstLease = "55555555-5555-4555-8555-555555555555";
    const secondLease = "99999999-9999-4999-8999-999999999999";
    const operationId = await prepareHermesLease(db, TARGET, firstLease);
    await db.query(
      `SELECT * FROM public.bind_account_deletion_hermes_required(
        $1, $2, 'self', $2, $3,
        'https://relay.example.test', 'baseline-v1'
      )`,
      [operationId, TARGET, firstLease],
    );
    await db.query(
      `UPDATE public.account_deletion_receipts
       SET lease_token = $2, lease_expires_at = now() + INTERVAL '2 minutes'
       WHERE operation_id = $1`,
      [operationId, secondLease],
    );
    await assertRejects(() =>
      db.query(
        `SELECT * FROM public.bind_account_deletion_hermes_required(
          $1, $2, 'self', $2, $3,
          'https://other.example.test', 'baseline-v1'
        )`,
        [operationId, TARGET, secondLease],
      )
    );
  } finally {
    await db.close();
  }
});

Deno.test("lease acquisition rejects null and replaces only expired owners", async () => {
  const db = await migratedDatabase();
  try {
    const firstLease = "55555555-5555-4555-8555-555555555555";
    const secondLease = "99999999-9999-4999-8999-999999999999";
    const operationId = await prepareHermesLease(db, TARGET, firstLease);
    await db.query(
      `SELECT * FROM public.bind_account_deletion_hermes_required(
        $1, $2, 'self', $2, $3,
        'https://relay.example.test', 'baseline-v1'
      )`,
      [operationId, TARGET, firstLease],
    );

    const nullClaim = await db.query(
      "SELECT * FROM public.acquire_account_deletion_lease($1, NULL::UUID)",
      [operationId],
    );
    assertEquals(nullClaim.rows, []);
    let owner = await db.query<{
      token: string;
      attempts: number;
    }>(
      `SELECT lease_token::TEXT AS token, attempt_count AS attempts
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [operationId],
    );
    assertEquals(owner.rows, [{ token: firstLease, attempts: 0 }]);

    await db.query(
      `UPDATE public.account_deletion_receipts
       SET lease_expires_at = NULL WHERE operation_id = $1`,
      [operationId],
    );
    const unknownExpiry = await db.query(
      "SELECT * FROM public.acquire_account_deletion_lease($1, $2)",
      [operationId, secondLease],
    );
    assertEquals(unknownExpiry.rows, []);
    owner = await db.query<{
      token: string;
      attempts: number;
    }>(
      `SELECT lease_token::TEXT AS token, attempt_count AS attempts
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [operationId],
    );
    assertEquals(owner.rows, [{ token: firstLease, attempts: 0 }]);

    await db.query(
      `UPDATE public.account_deletion_receipts
       SET lease_expires_at = pg_catalog.clock_timestamp()
         - INTERVAL '1 second'
       WHERE operation_id = $1`,
      [operationId],
    );
    await db.exec("BEGIN");
    try {
      await db.query("SELECT pg_catalog.now() AS transaction_started_at");
      await db.query("SELECT pg_catalog.pg_sleep(0.2)");
      const claimed = await db.query<{
        lease_token: string;
        fresh_expiry: boolean;
      }>(
        `SELECT lease_token::TEXT,
                lease_expires_at > pg_catalog.clock_timestamp()
                  + INTERVAL '119.9 seconds' AS fresh_expiry
         FROM public.acquire_account_deletion_lease($1, $2)`,
        [operationId, secondLease],
      );
      assertEquals(claimed.rows, [{
        lease_token: secondLease,
        fresh_expiry: true,
      }]);
      const replay = await db.query<{ hermes_target_origin: string }>(
        `SELECT hermes_target_origin
         FROM public.bind_account_deletion_hermes_required(
           $1, $2, 'self', $2, $3,
           'https://relay.example.test', 'baseline-v1'
         )`,
        [operationId, TARGET, secondLease],
      );
      assertEquals(
        replay.rows[0].hermes_target_origin,
        "https://relay.example.test",
      );
      await db.exec("COMMIT");
    } catch (error) {
      await db.exec("ROLLBACK");
      throw error;
    }
    owner = await db.query<{
      token: string;
      attempts: number;
    }>(
      `SELECT lease_token::TEXT AS token, attempt_count AS attempts
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [operationId],
    );
    assertEquals(owner.rows, [{ token: secondLease, attempts: 1 }]);
  } finally {
    await db.close();
  }
});

Deno.test("a different binding stays a target mismatch without a lease", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    const operationId = await prepareHermesLease(db, TARGET, lease);
    await db.query(
      `SELECT * FROM public.bind_account_deletion_hermes_required(
        $1, $2, 'self', $2, $3,
        'https://relay.example.test', 'baseline-v1'
      )`,
      [operationId, TARGET, lease],
    );
    await db.query(
      `UPDATE public.account_deletion_receipts
       SET lease_token = NULL, lease_expires_at = NULL
       WHERE operation_id = $1`,
      [operationId],
    );
    await assertRejects(
      () =>
        db.query(
          `SELECT * FROM public.bind_account_deletion_hermes_required(
            $1, $2, 'self', $2, $3,
            'https://other.example.test', 'baseline-v1'
          )`,
          [operationId, TARGET, lease],
        ),
      Error,
      "HERMES_TARGET_MISMATCH",
    );
  } finally {
    await db.close();
  }
});

Deno.test("Auth readiness needs exact proof and a current lease", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    const operationId = await prepareHermesLease(db, TARGET, lease);
    await assertRejects(() =>
      db.query(
        "SELECT public.assert_account_deletion_auth_ready($1, $2)",
        [operationId, lease],
      )
    );
    await bindAndCheckpointHermes(db, operationId, TARGET, lease);
    await db.query(
      "SELECT public.assert_account_deletion_auth_ready($1, $2)",
      [operationId, lease],
    );
    await db.query(
      `UPDATE public.account_deletion_receipts
       SET lease_expires_at = now() - INTERVAL '1 second'
       WHERE operation_id = $1`,
      [operationId],
    );
    await assertRejects(() =>
      db.query(
        "SELECT public.assert_account_deletion_auth_ready($1, $2)",
        [operationId, lease],
      )
    );
  } finally {
    await db.close();
  }
});

Deno.test("historical v1 proof needs explicit frozen authority", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    const operationId = await prepareHermesLease(db, TARGET, lease);
    await db.query(
      `SELECT * FROM public.bind_account_deletion_hermes_required(
        $1, $2, 'self', $2, $3,
        'https://relay.example.test', 'baseline-v1'
      )`,
      [operationId, TARGET, lease],
    );
    await db.query(
      `UPDATE public.account_deletion_receipts
       SET status='auth',hermes_verified=TRUE,hermes_inventory_version=1,
           hermes_expected_token_count=0,hermes_expected_gateway_count=0,
           hermes_started_at_ms=1000,hermes_verified_at_ms=2000
       WHERE operation_id=$1`,
      [operationId],
    );
    await assertRejects(
      () =>
        db.query(
          "SELECT public.assert_account_deletion_auth_ready($1,$2)",
          [operationId, lease],
        ),
      Error,
      "hermes_auth_not_ready",
    );
    await assertRejects(
      () =>
        db.query(
          `SELECT * FROM public.checkpoint_account_deletion(
          $1,$2,'auth','verifying','{}'::JSONB
        )`,
          [operationId, lease],
        ),
      Error,
      "deletion_lease_or_checkpoint_lost",
    );
    const frozenEpoch = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
    const before = await db.query(
      "SELECT to_jsonb(r) AS row FROM public.account_deletion_receipts r WHERE operation_id=$1",
      [operationId],
    );
    await freezeHistorical(db, operationId, TARGET, true);
    assertEquals(
      (await db.query(
        "SELECT to_jsonb(r) AS row FROM public.account_deletion_receipts r WHERE operation_id=$1",
        [operationId],
      )).rows,
      before.rows,
    );
    await db.query(
      "SELECT public.assert_account_deletion_auth_ready($1,$2)",
      [operationId, lease],
    );
    await db.query(
      `SELECT * FROM public.checkpoint_account_deletion(
        $1,$2,'auth','verifying','{}'::JSONB
      )`,
      [operationId, lease],
    );
    const state = await db.query<{ status: string; frozen_epoch: string }>(
      `SELECT r.status,a.frozen_epoch_id::TEXT AS frozen_epoch
       FROM public.account_deletion_receipts r JOIN public.account_deletion_hermes_frozen_authority a
       USING(operation_id) WHERE operation_id=$1`,
      [operationId],
    );
    assertEquals(state.rows, [{
      status: "verifying",
      frozen_epoch: frozenEpoch,
    }]);
  } finally {
    await db.close();
  }
});

Deno.test("completed v1 history stores exact supplemental v2 revalidation", async () => {
  const db = await migratedDatabase();
  try {
    const historicalUser = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
    const operationId = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
    await db.query(
      `INSERT INTO public.account_deletion_tombstones(
         user_id,operation_id,capability_hash,caller_kind,actor_user_id,
         deleted_at,hermes_policy,hermes_target_origin,
         hermes_inventory_baseline_id,hermes_verified,
         hermes_inventory_version,hermes_expected_token_count,
         hermes_expected_gateway_count,hermes_started_at_ms,
         hermes_verified_at_ms
       ) VALUES ($1,$2,$3,'self',$1,now(),'required',
         'https://relay.example.test','baseline-v1',TRUE,1,0,0,1000,2000
       )`,
      [historicalUser, operationId, "7".repeat(64)],
    );
    const generation = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
    const before = await db.query(
      "SELECT to_jsonb(t) AS row FROM public.account_deletion_tombstones t WHERE user_id=$1",
      [historicalUser],
    );
    await assertRejects(() =>
      revalidateHistorical(db, operationId, historicalUser, generation)
    );
    await freezeHistorical(db, operationId, historicalUser, false);
    await assertRejects(() =>
      revalidateHistorical(
        db,
        operationId,
        historicalUser,
        "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
      )
    );
    await revalidateHistorical(db, operationId, historicalUser, generation);
    await revalidateHistorical(db, operationId, historicalUser, generation);
    assertEquals(
      (await db.query(
        "SELECT to_jsonb(t) AS row FROM public.account_deletion_tombstones t WHERE user_id=$1",
        [historicalUser],
      )).rows,
      before.rows,
    );
    const stored = await db.query<
      { generation: string; inventory_version: number; verified_at: string }
    >(
      "SELECT account_generation::TEXT AS generation,inventory_version,verified_at_ms::TEXT AS verified_at FROM public.account_deletion_hermes_v2_proofs WHERE operation_id=$1",
      [operationId],
    );
    assertEquals(stored.rows, [{
      generation,
      inventory_version: 2,
      verified_at: "3000",
    }]);
    await assertRejects(() =>
      db.query(
        "UPDATE public.account_deletion_hermes_v2_proofs SET account_generation=$2 WHERE operation_id=$1",
        [operationId, "cccccccc-cccc-4ccc-8ccc-cccccccccccc"],
      )
    );
  } finally {
    await db.close();
  }
});

Deno.test("Hermes proof checkpoint independently rejects malformed proof", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    const operationId = await prepareHermesLease(db, TARGET, lease);
    await db.query(
      `SELECT * FROM public.bind_account_deletion_hermes_required(
        $1, $2, 'self', $2, $3,
        'https://relay.example.test', 'baseline-v1'
      )`,
      [operationId, TARGET, lease],
    );
    const valid: (string | boolean | number | null)[] = [
      operationId,
      lease,
      TARGET,
      operationId,
      "COMPLETED",
      true,
      2,
      2,
      1,
      1000,
      2000,
      "baseline-v1",
      "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
    ];
    for (
      const [index, replacement] of [
        [0, null],
        [1, null],
        [2, null],
        [3, null],
        [2, SECOND],
        [3, "99999999-9999-4999-8999-999999999999"],
        [4, null],
        [4, "PURGING"],
        [5, null],
        [5, false],
        [6, null],
        [6, 1],
        [7, null],
        [7, -1],
        [8, null],
        [9, null],
        [10, null],
        [10, 999],
        [11, null],
        [11, "baseline-v2"],
        [12, null],
      ] as const
    ) {
      const parameters = [...valid];
      parameters[index] = replacement;
      await assertRejects(() =>
        db.query(
          `SELECT * FROM public.checkpoint_account_deletion_hermes(
            $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13
          )`,
          parameters,
        )
      );
    }
    const unchanged = await db.query<{ status: string; verified: boolean }>(
      `SELECT status, hermes_verified AS verified
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [operationId],
    );
    assertEquals(unchanged.rows, [{ status: "hermes", verified: false }]);
  } finally {
    await db.close();
  }
});

Deno.test("all final guards use the clock after transaction start", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    const operationId = await prepareHermesLease(db, TARGET, lease);
    await db.query(
      `SELECT * FROM public.bind_account_deletion_hermes_required(
        $1, $2, 'self', $2, $3,
        'https://relay.example.test', 'baseline-v1'
      )`,
      [operationId, TARGET, lease],
    );

    await startExpiringLeaseTransaction(db, operationId);
    try {
      await assertRejects(
        () =>
          db.query(
            `SELECT * FROM public.checkpoint_account_deletion_hermes(
              $1, $2, $3, $1, 'COMPLETED', TRUE, 2, 2, 1, 1000, 2000,
              'baseline-v1', 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
            )`,
            [operationId, lease, TARGET],
          ),
        Error,
        "invalid_hermes_purge_proof",
      );
    } finally {
      await db.exec("ROLLBACK");
    }
    let state = await db.query<{
      status: string;
      verified: boolean;
    }>(
      `SELECT status, hermes_verified AS verified
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [operationId],
    );
    assertEquals(state.rows, [{ status: "hermes", verified: false }]);

    await db.query(
      `UPDATE public.account_deletion_receipts
       SET status = 'relational',
           lease_expires_at = pg_catalog.clock_timestamp()
             + INTERVAL '2 minutes'
       WHERE operation_id = $1`,
      [operationId],
    );
    await startExpiringLeaseTransaction(db, operationId);
    try {
      await assertRejects(
        () =>
          db.query(
            `SELECT * FROM public.checkpoint_account_deletion(
              $1, $2, 'relational', 'hermes',
              '{"expired_checkpoint":true}'::JSONB
            )`,
            [operationId, lease],
          ),
        Error,
        "deletion_lease_or_checkpoint_lost",
      );
    } finally {
      await db.exec("ROLLBACK");
    }
    const ordinary = await db.query<{
      status: string;
      mutated: boolean;
    }>(
      `SELECT status, progress ? 'expired_checkpoint' AS mutated
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [operationId],
    );
    assertEquals(ordinary.rows, [{ status: "relational", mutated: false }]);

    await db.query(
      `UPDATE public.account_deletion_receipts
       SET status = 'hermes',
           lease_expires_at = pg_catalog.clock_timestamp()
             + INTERVAL '2 minutes'
       WHERE operation_id = $1`,
      [operationId],
    );
    await bindAndCheckpointHermes(db, operationId, TARGET, lease);
    await startExpiringLeaseTransaction(db, operationId);
    try {
      await assertRejects(
        () =>
          db.query(
            "SELECT public.assert_account_deletion_auth_ready($1, $2)",
            [operationId, lease],
          ),
        Error,
        "hermes_auth_not_ready",
      );
    } finally {
      await db.exec("ROLLBACK");
    }
    state = await db.query<{
      status: string;
      verified: boolean;
    }>(
      `SELECT status, hermes_verified AS verified
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [operationId],
    );
    assertEquals(state.rows, [{ status: "auth", verified: true }]);

    const historical = await db.query<{ operation_id: string }>(
      `UPDATE public.account_deletion_receipts
       SET lease_token = $2,
           lease_expires_at = pg_catalog.clock_timestamp()
             + INTERVAL '2 minutes'
       WHERE user_id = $1
       RETURNING operation_id::TEXT`,
      [MIGRATED_AUTH, lease],
    );
    await startExpiringLeaseTransaction(db, historical.rows[0].operation_id);
    try {
      await assertRejects(
        () =>
          db.query(
            `UPDATE public.account_deletion_receipts
             SET hermes_policy = 'required',
                 hermes_target_origin = 'https://relay.example.test',
                 hermes_inventory_baseline_id = 'baseline-v1'
             WHERE operation_id = $1`,
            [historical.rows[0].operation_id],
          ),
        Error,
        "account_deletion_hermes_binding_immutable",
      );
    } finally {
      await db.exec("ROLLBACK");
    }
    const binding = await db.query<{
      policy: string;
      origin: string | null;
    }>(
      `SELECT hermes_policy AS policy, hermes_target_origin AS origin
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [historical.rows[0].operation_id],
    );
    assertEquals(binding.rows, [{
      policy: "historical_unknown",
      origin: null,
    }]);
  } finally {
    await db.close();
  }
});

Deno.test("older saga helpers cannot revive authority after expiry", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    const operationId = await prepareHermesLease(db, TARGET, lease);

    await startExpiringLeaseTransaction(db, operationId);
    try {
      const renewed = await db.query<{ renewed: boolean }>(
        `SELECT public.renew_account_deletion_lease($1, $2) AS renewed`,
        [operationId, lease],
      );
      assertEquals(renewed.rows, [{ renewed: false }]);
    } finally {
      await db.exec("ROLLBACK");
    }

    await startExpiringLeaseTransaction(db, operationId);
    try {
      await assertRejects(
        () =>
          db.query(
            `SELECT * FROM public.persist_account_deletion_progress(
              $1, $2, '{"revived":true}'::JSONB
            )`,
            [operationId, lease],
          ),
        Error,
        "deletion_lease_lost",
      );
    } finally {
      await db.exec("ROLLBACK");
    }
    let unchanged = await db.query<{
      revived: boolean;
      token: string;
    }>(
      `SELECT progress ? 'revived' AS revived, lease_token::TEXT AS token
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [operationId],
    );
    assertEquals(unchanged.rows, [{ revived: false, token: lease }]);

    await db.query(
      `UPDATE public.account_deletion_receipts
       SET status = 'revenuecat', revenuecat_customer_ids = NULL,
           lease_expires_at = pg_catalog.clock_timestamp()
             + INTERVAL '2 minutes'
       WHERE operation_id = $1`,
      [operationId],
    );
    await startExpiringLeaseTransaction(db, operationId);
    try {
      await assertRejects(
        () =>
          db.query(
            `SELECT * FROM public.snapshot_account_deletion_revenuecat_ids(
              $1, $2, ARRAY['customer']::TEXT[]
            )`,
            [operationId, lease],
          ),
        Error,
        "deletion_lease_lost",
      );
    } finally {
      await db.exec("ROLLBACK");
    }
    const snapshot = await db.query<{ customer_ids: unknown }>(
      `SELECT revenuecat_customer_ids AS customer_ids
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [operationId],
    );
    assertEquals(snapshot.rows, [{ customer_ids: null }]);

    await db.query(
      `UPDATE public.account_deletion_receipts
       SET status = 'relational',
           lease_expires_at = pg_catalog.clock_timestamp()
             + INTERVAL '2 minutes'
       WHERE operation_id = $1`,
      [operationId],
    );
    await startExpiringLeaseTransaction(db, operationId);
    try {
      await db.query(
        "SELECT public.record_account_deletion_failure($1, $2, 'FAILED')",
        [operationId, lease],
      );
      const failure = await db.query<{
        error_code: string | null;
        token: string;
      }>(
        `SELECT last_error_code AS error_code, lease_token::TEXT AS token
         FROM public.account_deletion_receipts WHERE operation_id = $1`,
        [operationId],
      );
      assertEquals(failure.rows, [{ error_code: null, token: lease }]);
    } finally {
      await db.exec("ROLLBACK");
    }

    await startExpiringLeaseTransaction(db, operationId);
    try {
      await assertRejects(
        () =>
          db.query(
            "SELECT public.delete_account_relational_data($1, $2)",
            [operationId, lease],
          ),
        Error,
        "deletion_lease_lost",
      );
    } finally {
      await db.exec("ROLLBACK");
    }
    const messages = await db.query<{ count: number }>(
      `SELECT count(*)::INTEGER AS count
       FROM public.sync_messages WHERE user_id = $1`,
      [TARGET],
    );
    assertEquals(messages.rows, [{ count: 501 }]);

    await db.query(
      `UPDATE public.account_deletion_receipts
       SET lease_expires_at = pg_catalog.clock_timestamp()
         + INTERVAL '2 minutes'
       WHERE operation_id = $1`,
      [operationId],
    );
    await assertRejects(
      () =>
        db.query(
          `SELECT * FROM public.persist_account_deletion_progress(
            $1, NULL::UUID, '{"revived":true}'::JSONB
          )`,
          [operationId],
        ),
      Error,
      "deletion_lease_lost",
    );
    unchanged = await db.query<{
      revived: boolean;
      token: string;
    }>(
      `SELECT progress ? 'revived' AS revived, lease_token::TEXT AS token
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [operationId],
    );
    assertEquals(unchanged.rows, [{ revived: false, token: lease }]);
  } finally {
    await db.close();
  }
});

Deno.test("replaced helpers keep success, idempotence, and admin audit behavior", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    const operationId = await prepareHermesLease(db, TARGET, lease);
    const renewed = await db.query<{ renewed: boolean }>(
      "SELECT public.renew_account_deletion_lease($1, $2) AS renewed",
      [operationId, lease],
    );
    assertEquals(renewed.rows, [{ renewed: true }]);
    const progress = await db.query<{ persisted: boolean }>(
      `SELECT progress ? 'persisted' AS persisted
       FROM public.persist_account_deletion_progress(
         $1, $2, '{"persisted":true}'::JSONB
       )`,
      [operationId, lease],
    );
    assertEquals(progress.rows, [{ persisted: true }]);

    await db.query(
      `UPDATE public.account_deletion_receipts
       SET status = 'revenuecat' WHERE operation_id = $1`,
      [operationId],
    );
    await db.query(
      `SELECT * FROM public.snapshot_account_deletion_revenuecat_ids(
        $1, $2, ARRAY['first']::TEXT[]
      )`,
      [operationId, lease],
    );
    await db.query(
      `SELECT * FROM public.snapshot_account_deletion_revenuecat_ids(
        $1, $2, ARRAY['replacement']::TEXT[]
      )`,
      [operationId, lease],
    );
    const snapshot = await db.query<{ customer_ids: string[] }>(
      `SELECT revenuecat_customer_ids AS customer_ids
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [operationId],
    );
    assertEquals(snapshot.rows, [{ customer_ids: ["first"] }]);
    await assertRejects(
      () =>
        db.query(
          "SELECT public.record_account_deletion_failure($1, $2, NULL::TEXT)",
          [operationId, lease],
        ),
      Error,
      "invalid_error_code",
    );

    const adminCapability = "f".repeat(64);
    const admin = await db.query<{ operation_id: string }>(
      `SELECT operation_id::TEXT
       FROM public.begin_account_deletion(
         $1, $2, 'admin', $3, 'required',
         'https://relay.example.test', 'baseline-v1'
       )`,
      [NEW_OPERATION, adminCapability, SECOND],
    );
    await db.query(
      `UPDATE public.account_deletion_receipts
       SET status = 'relational', lease_token = $2,
           lease_expires_at = pg_catalog.clock_timestamp()
             + INTERVAL '2 minutes'
       WHERE operation_id = $1`,
      [admin.rows[0].operation_id, lease],
    );
    await db.query(
      "SELECT public.record_account_deletion_failure($1, $2, 'FAILED')",
      [admin.rows[0].operation_id, lease],
    );
    const failed = await db.query<{
      error_code: string;
      token: string | null;
    }>(
      `SELECT last_error_code AS error_code, lease_token::TEXT AS token
       FROM public.account_deletion_receipts WHERE operation_id = $1`,
      [admin.rows[0].operation_id],
    );
    assertEquals(failed.rows, [{ error_code: "FAILED", token: null }]);
    const events = await db.query<{ stages: string[] }>(
      `SELECT array_agg(stage ORDER BY created_at)::TEXT[] AS stages
       FROM public.admin_operation_events WHERE operation_id = $1`,
      [admin.rows[0].operation_id],
    );
    assertEquals(events.rows, [{ stages: ["attempted", "failed"] }]);
  } finally {
    await db.close();
  }
});

Deno.test("historical completion stays unknown and immutable", async () => {
  const db = await migratedDatabase();
  try {
    for (
      const table of [
        "account_deletion_receipts",
        "account_deletion_tombstones",
      ]
    ) {
      const state = await db.query<{ policy: string; verified: boolean }>(
        `SELECT hermes_policy AS policy, hermes_verified AS verified
         FROM public.${table} WHERE user_id = $1`,
        [HISTORICAL_COMPLETED],
      );
      assertEquals(state.rows, [{
        policy: "historical_unknown",
        verified: false,
      }]);
      await assertRejects(() =>
        db.query(
          `UPDATE public.${table}
           SET hermes_policy = 'required',
               hermes_target_origin = 'https://relay.example.test',
               hermes_inventory_baseline_id = 'baseline-v1'
           WHERE user_id = $1`,
          [HISTORICAL_COMPLETED],
        )
      );
    }
  } finally {
    await db.close();
  }
});

Deno.test("receipt purge retains a permanent writer tombstone", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    await db.query(
      `UPDATE public.account_deletion_receipts
       SET status = 'hermes', lease_token = $2,
           lease_expires_at = now() + INTERVAL '2 minutes'
       WHERE user_id = $1`,
      [TARGET, lease],
    );
    const operation = await db.query<{ operation_id: string }>(
      "SELECT operation_id FROM public.account_deletion_receipts WHERE user_id = $1",
      [TARGET],
    );
    await db.query(
      `SELECT * FROM public.bind_account_deletion_hermes_required(
        $1, $2, 'self', $2, $3, 'https://relay.example.test', 'baseline-v1'
      )`,
      [operation.rows[0].operation_id, TARGET, lease],
    );
    await db.query(
      `SELECT * FROM public.checkpoint_account_deletion_hermes(
        $1, $2, $3, $1, 'COMPLETED', TRUE, 2, 2, 1, 1000, 2000,
        'baseline-v1', 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
      )`,
      [operation.rows[0].operation_id, lease, TARGET],
    );
    await db.query(
      `SELECT * FROM public.checkpoint_account_deletion(
        $1, $2, 'auth', 'verifying', '{}'::JSONB
      )`,
      [operation.rows[0].operation_id, lease],
    );
    await db.query(
      `SELECT * FROM public.checkpoint_account_deletion(
        $1, $2, 'verifying', 'completed', '{}'::JSONB
      )`,
      [operation.rows[0].operation_id, lease],
    );
    const tombstone = await db.query<{
      count: number;
      capability_hash: string;
      operation_id: string;
      hermes_verified: boolean;
      expected_tokens: number;
      expected_gateways: number;
    }>(
      `SELECT count(*)::INTEGER AS count,
              min(capability_hash) AS capability_hash,
              min(operation_id::TEXT) AS operation_id,
              bool_and(hermes_verified) AS hermes_verified,
              min(hermes_expected_token_count)::INTEGER AS expected_tokens,
              min(hermes_expected_gateway_count)::INTEGER AS expected_gateways
       FROM public.account_deletion_tombstones WHERE user_id = $1`,
      [TARGET],
    );
    assertEquals(tombstone.rows[0].count, 1);
    assertEquals(tombstone.rows[0].capability_hash, CAPABILITY);
    assertEquals(
      tombstone.rows[0].operation_id,
      operation.rows[0].operation_id,
    );
    assertEquals(tombstone.rows[0].hermes_verified, true);
    assertEquals(tombstone.rows[0].expected_tokens, 2);
    assertEquals(tombstone.rows[0].expected_gateways, 1);

    await db.query(
      "UPDATE public.account_deletion_receipts SET expires_at = now() - INTERVAL '1 second' WHERE user_id = $1",
      [TARGET],
    );
    const purged = await db.query<{ count: number }>(
      "SELECT public.purge_expired_account_deletion_receipts()::INTEGER AS count",
    );
    assertEquals(purged.rows[0].count, 1);
    const retainedBinding = await db.query<{
      capability_hash: string;
      operation_id: string;
    }>(
      `SELECT capability_hash, operation_id::TEXT AS operation_id
       FROM public.account_deletion_tombstones WHERE user_id = $1`,
      [TARGET],
    );
    assertEquals(retainedBinding.rows[0].capability_hash, CAPABILITY);
    assertEquals(
      retainedBinding.rows[0].operation_id,
      operation.rows[0].operation_id,
    );
    await assertRejects(() =>
      db.query("INSERT INTO public.sync_messages(user_id) VALUES ($1)", [
        TARGET,
      ])
    );
    await assertRejects(() =>
      db.query(
        "SELECT * FROM public.begin_account_deletion($1, $2, 'self', $1)",
        [TARGET, CAPABILITY],
      )
    );
  } finally {
    await db.close();
  }
});

async function startExpiringLeaseTransaction(
  db: PGlite,
  operationId: string,
): Promise<void> {
  await db.exec("BEGIN");
  await db.query("SELECT pg_catalog.now() AS transaction_started_at");
  await db.query(
    `UPDATE public.account_deletion_receipts
     SET lease_expires_at = pg_catalog.clock_timestamp()
       + INTERVAL '40 milliseconds'
     WHERE operation_id = $1`,
    [operationId],
  );
  await db.query("SELECT pg_catalog.pg_sleep(0.08)");
}

async function installCurrentCatalogAllowlist(db: PGlite): Promise<void> {
  const sql = await Deno.readTextFile(
    new URL(
      "../../migrations/20260924100000_account_deletion_allowlist_repair.sql",
      import.meta.url,
    ),
  );
  const start = sql.indexOf(
    "CREATE OR REPLACE FUNCTION public.assert_account_deletion_catalog_allowlist()",
  );
  const end = sql.indexOf("$$;", start);
  if (start < 0 || end < 0) {
    throw new Error("missing_current_catalog_allowlist");
  }
  await db.exec(sql.slice(start, end + 3));
}

async function prepareHermesLease(
  db: PGlite,
  userId: string,
  lease: string,
): Promise<string> {
  await db.query(
    `UPDATE public.account_deletion_receipts
     SET status = 'hermes', lease_token = $2,
         lease_expires_at = now() + INTERVAL '2 minutes'
     WHERE user_id = $1`,
    [userId, lease],
  );
  const operation = await db.query<{ operation_id: string }>(
    "SELECT operation_id FROM public.account_deletion_receipts WHERE user_id = $1",
    [userId],
  );
  return operation.rows[0].operation_id;
}

async function bindAndCheckpointHermes(
  db: PGlite,
  operationId: string,
  userId: string,
  lease: string,
): Promise<void> {
  await db.query(
    `SELECT * FROM public.bind_account_deletion_hermes_required(
      $1, $2, 'self', $2, $3,
      'https://relay.example.test', 'baseline-v1'
    )`,
    [operationId, userId, lease],
  );
  await db.query(
    `SELECT * FROM public.checkpoint_account_deletion_hermes(
      $1, $2, $3, $1, 'COMPLETED', TRUE, 2, 2, 1, 1000, 2000,
      'baseline-v1', 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
    )`,
    [operationId, lease, userId],
  );
}

Deno.test("migration catalog assertion fails closed for a future user table", async () => {
  const db = await migratedDatabase();
  try {
    await db.exec("CREATE TABLE public.escaped_rows(user_id UUID)");
    await assertRejects(() =>
      db.query("SELECT public.assert_account_deletion_catalog_allowlist()")
    );
    await assertRejects(() =>
      db.query(
        "SELECT * FROM public.begin_account_deletion($1, $2, 'self', $1)",
        [SECOND, "c".repeat(64)],
      )
    );
  } finally {
    await db.close();
  }
});

async function freezeHistorical(
  db: PGlite,
  operationId: string,
  userId: string,
  preMedia: boolean,
) {
  await db.query(
    `SELECT public.record_account_deletion_hermes_frozen_authority(
    $1,$2,'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','https://relay.example.test','baseline-v1',
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','synthetic-frozen-authority-v1',$3,0,0,1000,2000)`,
    [operationId, userId, preMedia],
  );
}

async function revalidateHistorical(
  db: PGlite,
  operationId: string,
  userId: string,
  generation: string,
) {
  await db.query(
    `SELECT public.record_account_deletion_hermes_v2_revalidation(
    $1,$2,$3,'cccccccc-cccc-4ccc-8ccc-cccccccccccc','https://relay.example.test','baseline-v1',
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','synthetic-frozen-authority-v1',
    'COMPLETED',TRUE,2,0,0,2000,3000)`,
    [operationId, userId, generation],
  );
}

Deno.test("active v1 needs complete supplemental authority and rejects malformed replays", async () => {
  const db = await migratedDatabase();
  try {
    const lease = "55555555-5555-4555-8555-555555555555";
    const operationId = await prepareHermesLease(db, TARGET, lease);
    await db.query(
      `SELECT * FROM public.bind_account_deletion_hermes_required(
      $1,$2,'self',$2,$3,'https://relay.example.test','baseline-v1')`,
      [operationId, TARGET, lease],
    );
    await db.query(
      `UPDATE public.account_deletion_receipts SET status='auth',hermes_verified=TRUE,
      hermes_inventory_version=1,hermes_expected_token_count=0,hermes_expected_gateway_count=0,
      hermes_started_at_ms=1000,hermes_verified_at_ms=2000 WHERE operation_id=$1`,
      [operationId],
    );
    const before = (await db.query(
      "SELECT to_jsonb(r) AS row FROM public.account_deletion_receipts r WHERE operation_id=$1",
      [operationId],
    )).rows;
    const frozen: (string | number | boolean | null)[] = [
      operationId,
      TARGET,
      "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
      "https://relay.example.test",
      "baseline-v1",
      "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      "synthetic-frozen-authority-v1",
      false,
      0,
      0,
      1000,
      2000,
    ];
    const freezeSql =
      "SELECT public.record_account_deletion_hermes_frozen_authority($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12)";
    for (let index = 0; index < frozen.length; index++) {
      const malformed = [...frozen];
      malformed[index] = null;
      await assertRejects(() => db.query(freezeSql, malformed));
    }
    for (
      const [index, value] of [[1, SECOND], [4, "wrong-baseline"], [8, 1], [
        10,
        1001,
      ], [11, 2001]] as const
    ) {
      const malformed = [...frozen];
      malformed[index] = value;
      await assertRejects(() => db.query(freezeSql, malformed));
    }
    assertEquals(
      (await db.query(
        "SELECT count(*)::INTEGER AS count FROM public.account_deletion_hermes_frozen_authority",
      )).rows,
      [{ count: 0 }],
    );
    await db.query(freezeSql, frozen);
    await db.query(freezeSql, frozen);
    await assertRejects(() =>
      db.query("SELECT public.assert_account_deletion_auth_ready($1,$2)", [
        operationId,
        lease,
      ])
    );
    const proof: (string | number | boolean | null)[] = [
      operationId,
      TARGET,
      frozen[2],
      "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
      frozen[3],
      frozen[4],
      frozen[5],
      frozen[6],
      "COMPLETED",
      true,
      2,
      0,
      0,
      2000,
      3000,
    ];
    const proofSql =
      "SELECT public.record_account_deletion_hermes_v2_revalidation($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15)";
    for (let index = 0; index < proof.length; index++) {
      const malformed = [...proof];
      malformed[index] = null;
      await assertRejects(() => db.query(proofSql, malformed));
    }
    for (
      const [index, value] of [
        [1, SECOND],
        [2, SECOND],
        [5, "wrong-baseline"],
        [7, "wrong-qualification"],
        [8, "PURGING"],
        [9, false],
        [10, 1],
        [10, 3],
        [11, 1],
        [12, 1],
        [13, -1],
        [14, 1999],
      ] as const
    ) {
      const malformed = [...proof];
      malformed[index] = value;
      await assertRejects(() => db.query(proofSql, malformed));
    }
    assertEquals(
      (await db.query(
        "SELECT count(*)::INTEGER AS count FROM public.account_deletion_hermes_v2_proofs",
      )).rows,
      [{ count: 0 }],
    );
    await db.query(proofSql, proof);
    await db.query(proofSql, proof);
    const conflict = [...proof];
    conflict[3] = SECOND;
    await assertRejects(() => db.query(proofSql, conflict));
    await db.query("SELECT public.assert_account_deletion_auth_ready($1,$2)", [
      operationId,
      lease,
    ]);
    assertEquals(
      (await db.query(
        "SELECT to_jsonb(r) AS row FROM public.account_deletion_receipts r WHERE operation_id=$1",
        [operationId],
      )).rows,
      before,
    );
    await db.exec("SET ROLE authenticated");
    await assertRejects(() => db.query(proofSql, proof));
    await assertRejects(() => db.query(freezeSql, frozen));
    await db.exec("RESET ROLE");
  } finally {
    await db.close();
  }
});
