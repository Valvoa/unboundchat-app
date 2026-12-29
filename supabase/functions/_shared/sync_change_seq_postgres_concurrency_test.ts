// SPDX-License-Identifier: MIT
/**
 * Real-PostgreSQL, multi-connection coverage for the change_seq v2 cursor.
 *
 * Runbook:
 *   bash scripts/pg_chain_check.sh --keep
 *   export PG_CHAIN_URL=postgres://postgres@127.0.0.1:55432/chain
 *   deno test --allow-all --config supabase/functions/deno.json \
 *     supabase/functions/_shared/sync_change_seq_postgres_concurrency_test.ts
 *
 * The full migration chain must already be applied by pg_chain_check.sh. These
 * tests intentionally do not start PostgreSQL themselves, so the normal
 * `deno task test` gate remains hermetic.
 */

import { Client, PostgresError } from "@db/postgres";
import { assert, assertEquals } from "@std/assert";

const connectionString = Deno.env.get("PG_CHAIN_URL")?.trim() || undefined;
const testPath = "supabase/functions/_shared/" +
  "sync_change_seq_postgres_concurrency_test.ts";
const skipReason = "requires disposable PostgreSQL; run: " +
  "bash scripts/pg_chain_check.sh --keep; " +
  "export PG_CHAIN_URL=postgres://postgres@127.0.0.1:55432/chain; " +
  "deno test --allow-all --config supabase/functions/deno.json " +
  testPath;

type ChangeRow = {
  sync_id: string;
  change_seq: string;
};

type InsertedChange = {
  change_seq: string;
  updated_at: string;
};

type Horizon = {
  protocol_version: number;
  committed_head: string;
  backfill_head: string;
};

function postgresTest(
  name: string,
  fn: () => Promise<void>,
): void {
  Deno.test({
    name: connectionString === undefined
      ? `${name} [SKIPPED: ${skipReason}]`
      : name,
    ignore: connectionString === undefined,
    fn,
  });
}

async function openClient(): Promise<Client> {
  if (connectionString === undefined) {
    throw new Error(skipReason);
  }
  const client = new Client(connectionString);
  await client.connect();
  return client;
}

async function closeClients(clients: Client[]): Promise<void> {
  const results = await Promise.allSettled(
    clients.map((client) => client.end()),
  );
  const failures = results
    .filter((result): result is PromiseRejectedResult =>
      result.status === "rejected"
    )
    .map((result) => result.reason);
  if (failures.length > 0) {
    throw new AggregateError(failures, "failed to close PostgreSQL clients");
  }
}

async function prepareUsers(client: Client, userIds: string[]): Promise<void> {
  for (const userId of userIds) {
    await client.queryArray(
      `INSERT INTO auth.users (id)
       VALUES ($1)
       ON CONFLICT (id) DO NOTHING`,
      [userId],
    );
  }
}

async function setAuthUid(client: Client, userId: string): Promise<void> {
  await client.queryArray(
    "SELECT set_config('request.jwt.claim.sub', $1, FALSE)",
    [userId],
  );
}

async function getHorizon(client: Client): Promise<Horizon> {
  const result = await client.queryObject<Horizon>(
    `SELECT
       protocol_version,
       committed_head::TEXT,
       backfill_head::TEXT
     FROM public.get_sync_change_horizon()`,
  );
  assertEquals(result.rows.length, 1);
  return result.rows[0];
}

async function insertCostEvent(
  client: Client,
  userId: string,
  syncId: string,
): Promise<InsertedChange> {
  const result = await client.queryObject<InsertedChange>(
    `INSERT INTO public.sync_cost_events (
       user_id,
       sync_id,
       api_key_hash,
       model_id,
       cost,
       event_created_at
     )
     VALUES (
       $1,
       $2,
       'test-api-key-hash',
       'test-model',
       0,
       pg_catalog.clock_timestamp()
     )
     RETURNING change_seq::TEXT, updated_at::TEXT`,
    [userId, syncId],
  );
  assertEquals(result.rows.length, 1);
  return result.rows[0];
}

async function changeRows(
  client: Client,
  userId: string,
): Promise<ChangeRow[]> {
  const result = await client.queryObject<ChangeRow>(
    `SELECT sync_id, change_seq::TEXT
     FROM public.sync_cost_events
     WHERE user_id = $1
     ORDER BY change_seq, sync_id`,
    [userId],
  );
  return result.rows;
}

async function backendPid(client: Client): Promise<number> {
  const result = await client.queryObject<{ pid: number }>(
    "SELECT pg_backend_pid()::INTEGER AS pid",
  );
  return result.rows[0].pid;
}

async function delay(milliseconds: number): Promise<void> {
  await new Promise((resolve) => setTimeout(resolve, milliseconds));
}

async function waitUntilBlocked(
  observer: Client,
  blockedPid: number,
): Promise<void> {
  for (let attempt = 0; attempt < 200; attempt++) {
    const result = await observer.queryObject<{ blocker_count: number }>(
      `SELECT cardinality(pg_blocking_pids($1))::INTEGER AS blocker_count`,
      [blockedPid],
    );
    if (result.rows[0].blocker_count > 0) return;
    await delay(10);
  }
  throw new Error(`backend ${blockedPid} did not block within 2 seconds`);
}

async function within<T>(
  promise: Promise<T>,
  label: string,
): Promise<T> {
  let timeoutId: ReturnType<typeof setTimeout> | undefined;
  const timeout = new Promise<never>((_, reject) => {
    timeoutId = setTimeout(
      () => reject(new Error(`${label} did not finish within 5 seconds`)),
      5_000,
    );
  });
  try {
    return await Promise.race([promise, timeout]);
  } finally {
    if (timeoutId !== undefined) clearTimeout(timeoutId);
  }
}

postgresTest(
  "late early-started transaction is pulled after a later transaction commits first",
  async () => {
    const t1 = await openClient();
    const t2 = await openClient();
    const reader = await openClient();
    try {
      const userId = crypto.randomUUID();
      await prepareUsers(reader, [userId]);
      await Promise.all([
        setAuthUid(t1, userId),
        setAuthUid(t2, userId),
        setAuthUid(reader, userId),
      ]);

      const before = await getHorizon(reader);
      assertEquals(before, {
        protocol_version: 2,
        committed_head: "0",
        backfill_head: "0",
      });

      await t1.queryArray("BEGIN");
      await t1.queryArray("SELECT pg_catalog.now()");
      await delay(5_200);

      await t2.queryArray("BEGIN");
      const committedFirst = await insertCostEvent(t2, userId, "t2-first");
      await t2.queryArray("COMMIT");

      const committedLate = await insertCostEvent(t1, userId, "t1-late");
      await t1.queryArray("COMMIT");
      assert(
        BigInt(committedLate.change_seq) > BigInt(committedFirst.change_seq),
        "the late transaction must receive the higher change_seq",
      );

      const after = await getHorizon(reader);
      const changeSeqPull = await reader.queryObject<ChangeRow>(
        `SELECT sync_id, change_seq::TEXT
         FROM public.sync_cost_events
         WHERE user_id = $1
           AND change_seq > $2::BIGINT
           AND change_seq <= $3::BIGINT
         ORDER BY change_seq`,
        [userId, before.committed_head, after.committed_head],
      );
      assertEquals(changeSeqPull.rows, [
        { sync_id: "t2-first", change_seq: "1" },
        { sync_id: "t1-late", change_seq: "2" },
      ]);

      const timestampPull = await reader.queryObject<{ sync_id: string }>(
        `SELECT sync_id
         FROM public.sync_cost_events
         WHERE user_id = $1
           AND updated_at > $2::TIMESTAMPTZ - INTERVAL '5 seconds'
         ORDER BY sync_id`,
        [userId, committedFirst.updated_at],
      );
      assertEquals(timestampPull.rows, [{ sync_id: "t2-first" }]);

      console.log(
        "scenario 1 bite-proof timestamp cursor rows:",
        JSON.stringify(timestampPull.rows),
      );
      console.log(
        "scenario 1 bite-proof change_seq cursor rows:",
        JSON.stringify(changeSeqPull.rows),
      );
    } finally {
      await closeClients([t1, t2, reader]);
    }
  },
);

postgresTest(
  "second writer blocks on the head while an observer sees the committed horizon",
  async () => {
    const t1 = await openClient();
    const t2 = await openClient();
    const observer = await openClient();
    try {
      const userId = crypto.randomUUID();
      await prepareUsers(observer, [userId]);
      await Promise.all([
        setAuthUid(t1, userId),
        setAuthUid(t2, userId),
        setAuthUid(observer, userId),
      ]);

      await t1.queryArray("BEGIN");
      const first = await insertCostEvent(t1, userId, "lock-holder");
      assertEquals(first.change_seq, "1");

      await t2.queryArray("BEGIN");
      const t2Pid = await backendPid(t2);
      let secondSettled = false;
      const secondPromise = insertCostEvent(t2, userId, "blocked-writer")
        .finally(() => {
          secondSettled = true;
        });
      await waitUntilBlocked(observer, t2Pid);
      assertEquals(secondSettled, false);
      assertEquals(await getHorizon(observer), {
        protocol_version: 2,
        committed_head: "0",
        backfill_head: "0",
      });

      await t1.queryArray("COMMIT");
      const second = await within(secondPromise, "blocked writer");
      assertEquals(second.change_seq, "2");
      await t2.queryArray("COMMIT");

      assertEquals(await getHorizon(observer), {
        protocol_version: 2,
        committed_head: "2",
        backfill_head: "0",
      });
      assertEquals(await changeRows(observer, userId), [
        { sync_id: "lock-holder", change_seq: "1" },
        { sync_id: "blocked-writer", change_seq: "2" },
      ]);
    } finally {
      await closeClients([t1, t2, observer]);
    }
  },
);

postgresTest(
  "uncommitted allocation and row stay behind the prior visible horizon",
  async () => {
    const writer = await openClient();
    const observer = await openClient();
    try {
      const userId = crypto.randomUUID();
      await prepareUsers(observer, [userId]);
      await Promise.all([
        setAuthUid(writer, userId),
        setAuthUid(observer, userId),
      ]);

      await writer.queryArray("BEGIN");
      const tentative = await insertCostEvent(
        writer,
        userId,
        "still-uncommitted",
      );
      assertEquals(tentative.change_seq, "1");

      assertEquals(await getHorizon(observer), {
        protocol_version: 2,
        committed_head: "0",
        backfill_head: "0",
      });
      assertEquals(await changeRows(observer, userId), []);

      await writer.queryArray("COMMIT");
      assertEquals(await getHorizon(observer), {
        protocol_version: 2,
        committed_head: "1",
        backfill_head: "0",
      });
      assertEquals(await changeRows(observer, userId), [
        { sync_id: "still-uncommitted", change_seq: "1" },
      ]);
    } finally {
      await closeClients([writer, observer]);
    }
  },
);

type LockOutcome =
  | { status: "acquired" }
  | { status: "error"; code: string };

async function finishLockAttempt(
  client: Client,
  lockPromise: Promise<unknown>,
): Promise<LockOutcome> {
  try {
    await lockPromise;
    return { status: "acquired" };
  } catch (error) {
    await client.queryArray("ROLLBACK");
    if (!(error instanceof PostgresError)) throw error;
    return { status: "error", code: error.fields.code };
  }
}

async function lockHead(client: Client, userId: string): Promise<void> {
  await client.queryArray(
    `SELECT 1
     FROM public.user_sync_change_heads
     WHERE user_id = $1
     FOR UPDATE`,
    [userId],
  );
}

async function lockHeadsSorted(
  client: Client,
  firstUserId: string,
  secondUserId: string,
): Promise<void> {
  await client.queryArray(
    `SELECT user_id
     FROM public.user_sync_change_heads
     WHERE user_id IN ($1, $2)
     ORDER BY user_id
     FOR UPDATE`,
    [firstUserId, secondUserId],
  );
}

postgresTest(
  "administrative batches recover from 40P01 and serialize on sorted heads",
  async () => {
    const first = await openClient();
    const second = await openClient();
    const observer = await openClient();
    try {
      const [firstUserId, secondUserId] = [
        crypto.randomUUID(),
        crypto.randomUUID(),
      ].sort();
      await prepareUsers(observer, [firstUserId, secondUserId]);
      for (const userId of [firstUserId, secondUserId]) {
        await observer.queryArray(
          `INSERT INTO public.user_sync_change_heads (user_id)
           VALUES ($1)`,
          [userId],
        );
      }
      await Promise.all([
        first.queryArray("SET deadlock_timeout = '100ms'"),
        second.queryArray("SET deadlock_timeout = '100ms'"),
      ]);
      const firstPid = await backendPid(first);
      const secondPid = await backendPid(second);

      await first.queryArray("BEGIN");
      await second.queryArray("BEGIN");
      await lockHead(first, firstUserId);
      await lockHead(second, secondUserId);

      const firstOutcomePromise = finishLockAttempt(
        first,
        lockHead(first, secondUserId),
      );
      await waitUntilBlocked(observer, firstPid);
      const secondOutcomePromise = finishLockAttempt(
        second,
        lockHead(second, firstUserId),
      );
      const outcomes = await within(
        Promise.all([firstOutcomePromise, secondOutcomePromise]),
        "deadlock detection",
      );
      assertEquals(
        outcomes.filter((outcome) => outcome.status === "error"),
        [{ status: "error", code: "40P01" }],
      );

      const winnerIndex = outcomes.findIndex((outcome) =>
        outcome.status === "acquired"
      );
      assert(winnerIndex !== -1);
      const clients = [first, second];
      await clients[winnerIndex].queryArray("COMMIT");

      const retryIndex = outcomes.findIndex((outcome) =>
        outcome.status === "error"
      );
      assert(retryIndex !== -1);
      const retry = clients[retryIndex];
      const contender = clients[winnerIndex];

      await retry.queryArray("BEGIN");
      await lockHeadsSorted(retry, firstUserId, secondUserId);

      await contender.queryArray("BEGIN");
      const contenderPid = retryIndex === 0 ? secondPid : firstPid;
      const contenderLock = lockHeadsSorted(
        contender,
        firstUserId,
        secondUserId,
      );
      await waitUntilBlocked(observer, contenderPid);

      await insertCostEvent(retry, firstUserId, "retry-batch-a");
      await insertCostEvent(retry, secondUserId, "retry-batch-b");
      await retry.queryArray("COMMIT");

      await within(contenderLock, "sorted-head contender");
      await insertCostEvent(contender, firstUserId, "contender-batch-a");
      await insertCostEvent(contender, secondUserId, "contender-batch-b");
      await contender.queryArray("COMMIT");

      assertEquals(await changeRows(observer, firstUserId), [
        { sync_id: "retry-batch-a", change_seq: "1" },
        { sync_id: "contender-batch-a", change_seq: "2" },
      ]);
      assertEquals(await changeRows(observer, secondUserId), [
        { sync_id: "retry-batch-b", change_seq: "1" },
        { sync_id: "contender-batch-b", change_seq: "2" },
      ]);
      console.log(
        "scenario 4 observed retry SQLSTATE:",
        outcomes[retryIndex].status === "error"
          ? outcomes[retryIndex].code
          : "unreachable",
      );
    } finally {
      await closeClients([first, second, observer]);
    }
  },
);
