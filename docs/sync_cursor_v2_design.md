# Sync Cursor v2: Commit-Order-Safe Per-User Change Sequences

## Status

Implemented in source. The repository contains the transactional server
migration, typed v1/v2 cursor state, bounded sequence pager, horizon-aware pull
pipeline, one-time legacy metadata reconciliation, and both embedded and real-
PostgreSQL regression coverage. The later `sync_agent_runs` migration extends
the same mechanism from the original six tables to a seventh pull entity.

This is the durable design reference. It does not prove which migrations or
client builds are live in production; verify deployment state separately.


## Existing Model Map

### `sync_version` is a notification generation

`user_sync_profiles.sync_version` is incremented explicitly after successful
client write batches. Realtime observes profile updates and uses a larger
version as a reason to run the ordinary pull pipeline. It does not order entity
rows, transport changes, or prove pull completeness. A missed or coalesced
Realtime event may delay discovery, but correctness must come from a durable
server cursor.

### Row revisions protect conflicts, not pull completeness

Mutable sync rows use server-owned revision and timestamp triggers. They reject
stale writes, keep ownership and `sync_id` immutable, preserve sticky
tombstones, and stamp accepted writes. `sync_cost_events` has a separate
append-only guard. Conversation/message tombstone cascades update dependent
rows through the same trigger boundary.

These per-row revisions detect conflicts once a row is fetched. They cannot
make a row discoverable if a timestamp cursor has already advanced past it.

### The legacy v1 fallback is timestamp-based

The client retains a separate `last_sync_at` for each entity so it can talk to
a server that does not expose the v2 horizon RPC. That fallback queries an
overlapping `updated_at` window, orders pages by `(updated_at, sync_id)`, and
advances to the greatest successfully processed timestamp.

The seven current pull tables are:

| Entity | Server table |
|---|---|
| Folder | `sync_folders` |
| Conversation | `sync_conversations` |
| Message | `sync_messages` |
| Agent run | `sync_agent_runs` |
| Tool data | `sync_tool_data` |
| Agent memory | `sync_agent_memories` |
| Cost event | `sync_cost_events` |

`sync_attachments` uses a separate attachment inventory workflow. It is part
of the migration's table-lock set because conversation/message cascades can
touch attachments, but it does not receive `change_seq` in v2.

PostgreSQL `now()` is the transaction-start timestamp. A transaction can
therefore write with an old timestamp and commit after another transaction has
advanced a client beyond the overlap window. Changing timestamp functions can
narrow that race but cannot eliminate a stall between write and commit.

### Realtime remains an opportunistic nudge

Pushes are direct per-table PostgREST upserts. After a successful write batch,
the client increments `sync_version`; the Realtime callback invokes the same
pull pipeline and persisted cursors used by manual or scheduled sync. Cursor v2
retains that notification behavior while moving completeness to a transactional
sequence horizon.

## Selected Mechanism and Rationale

Cursor v2 uses a per-user transactional head with strict visibility ordering:

1. A statement-level trigger pre-locks the authenticated user's head before
   entity row processing.
2. A late `BEFORE ROW` trigger increments that head transactionally and
   overwrites `NEW.change_seq`.
3. The entity row and new head become visible together at commit.
4. A pull captures the last committed head and consumes a bounded sequence
   window.

A PostgreSQL sequence or `bigserial` is insufficient. Sequence reservations do
not roll back, and T1 can reserve N while T2 reserves and commits N+1. The
consumer cannot distinguish an in-flight N from a permanent sequence hole.

The transactional head row closes that ambiguity. Its lock is held until
transaction end, so a later writer for the same user cannot receive a higher
number until the earlier writer commits or rolls back. Ordinary MVCC reads see
only the last committed head. Rollback restores the counter, leaving no
permanent gap.

An XID/snapshot cursor could also be correct, but it would couple durable mobile
cursors to PostgreSQL transaction internals and allow unrelated old
transactions to hold back every user. An outbox with `bigserial` has the same
gap problem; making it safe would require this same head lock or operationally
heavier WAL/logical-decoding machinery. Because UnboundChat pulls current row
state and already has revisions/tombstones, an outbox would add storage and
retention work without a corresponding correctness benefit.

The head lives in a separate private table rather than
`user_sync_profiles`. Updating the profile for every entity mutation would
create unnecessary Realtime events and timestamp churn; `sync_version` remains
the lower-frequency batch notification.

## Server Migration Shape

The implementation is
[`supabase/migrations/20260724140000_sync_change_seq_v2.sql`](../supabase/migrations/20260724140000_sync_change_seq_v2.sql).
It:

- locks the six pull tables plus `sync_attachments` for the migration;
- creates private, RLS-enabled `user_sync_change_heads` with
  `committed_head` and `backfill_head`;
- adds `change_seq BIGINT` to all six pull tables;
- deterministically backfills one per-user ordering across the six tables by
  `(COALESCE(updated_at, created_at, epoch), table_name, sync_id)`;
- makes `change_seq` positive and non-null and adds
  `(user_id, change_seq, sync_id)` indexes;
- installs the statement-level `trigger_00_sync_change_head_prelock` and the
  row-level `trigger_zz_sync_change_seq` on all six tables; and
- exposes authenticated `get_sync_change_horizon()`, returning
  `protocol_version`, `committed_head`, and `backfill_head`.

Representative pull boundary:

```sql
WHERE user_id = current_user
  AND change_seq > old_cursor
  AND change_seq <= captured_committed_head
ORDER BY change_seq, sync_id
```

`trigger_zz_sync_change_seq` sorts after the existing `trigger_sync_*`
revision/ciphertext and append-only `BEFORE ROW` guards. A rejected guard
therefore allocates no sequence. The pre-lock trigger uses `auth.uid()` for
ordinary authenticated writes. Administrative writers with a null
`auth.uid()` fall through to row-trigger allocation; multi-user maintenance
must lock head rows in `user_id` order or retry SQLSTATE `40P01`.

The migration follows the repository's runner-managed transaction convention
instead of embedding `BEGIN`/`COMMIT`. Its top-level lock and complete file must
execute as one migration transaction. Deployment requires a brief sync-write
quiesce window and is not a routine hot-path migration.

## Implemented Client Pull and Cursor Algorithm

### Cursor representation

`CursorManager` uses the existing `sync_state.last_sync_cursor` text column:

```json
{"v":2,"seq":"123456"}
```

The sequence is a decimal string so JSON/JavaScript integer precision cannot
truncate a PostgreSQL `BIGINT`. `last_sync_at` remains available for legacy
fallback and diagnostics.

`SyncCursor` represents absent, legacy timestamp, and v2 sequence state
explicitly. `CursorManager.setChangeSeqCursor` writes the v2 sequence and any
newer diagnostic timestamp in one transaction, rejects regression, and treats
an equal sequence as idempotent redelivery. If a captured server head is below
a local v2 cursor, the current pull forms an empty sequence window and can
otherwise finish; the cursor manager logs and rejects the regressing write, so
the durable cursor does not move backward.

### Normal v2 pull

The pull pipeline captures one horizon for the complete dependency-ordered
pull:

```text
horizon = get_sync_change_horizon()
require horizon.protocol_version == 2
H = horizon.committed_head

for entity in [
  folder,
  conversation,
  message,
  agent_run,
  tool_data,
  agent_memory,
  cost_event
]:
  L = persisted entity sequence

  if L is legacy:
    reconcileLegacyMetadata(entity, H)
    persist H
    continue

  page rows where L < change_seq <= H
  order every page by (change_seq, sync_id)
  apply existing revision/decryption/conflict behavior

  only after every page and row succeeds:
    persist H
```

The upper bound makes the pull a finite committed window. A concurrent update
receives `change_seq > H` and is caught by the next pull. An entity cursor
advances to H even if its table returned no rows because the global per-user
head includes changes from other tables.

An item failure does not partially advance that entity. Its cursor remains at
L and the next run accepts idempotent redelivery.

### Pager and pipeline changes

`SyncRemotePager` supports both the legacy `(updated_at, sync_id)` keyset and
the v2 `(change_seq, sync_id)` keyset. Sequence pages accept inclusive upper
bound H, retain page size 500, parse values as `BigInt`, and validate strictly
increasing sequence/tie-breaker pairs.

`PullPipeline.apply` captures H once before counts and pulls. Every current
entity uses the same `L < change_seq <= H` window, and advances only after that
entity completes. Server timestamps remain useful for local reconciliation and
diagnostics, but no longer define v2 completeness. An unsupported or malformed
horizon response, or another non-timeout RPC failure, returns no v2 horizon. A
device that has not upgraded any entity to v2 then keeps the timestamp path; a
device with any v2 cursor returns a retryable failure rather than silently
downgrading. `BoundedRemoteTimeout` is rethrown and fails the pull without
entering the timestamp fallback.

## Gap and Late-Commit Walkthroughs

Assume the committed head is 100.

### T1 starts early; T2 writes and commits first

T1 starts at 10:00 but has not reached a sync-row statement. T2 starts later,
pre-locks the head, receives 101, and commits. A pull captures 101 and consumes
that row. T1 reaches its write later, locks the now-committed head, receives
102, and commits even though its existing `now()` timestamp is older. The next
pull consumes `101 < change_seq <= 102`. T1 cannot be lost.

### T1 writes early and then stalls

T1 pre-locks the head, receives tentative 101, and stalls. T2 blocks at its
statement-level pre-lock before target-row processing. A concurrent horizon
read sees committed 100, not T1's uncommitted counter version. After T1
commits, T2 receives 102. A low number therefore cannot commit behind a visible
higher number.

### Rollback

If T1 receives tentative 101 and rolls back, its entity mutation and head
increment both roll back. No client sees 101, and the next writer may reuse
101. This is the critical difference from `nextval()`.

### Same-transaction cascades

A parent write and its server-triggered child updates share one transaction.
Each affected v2 row receives an increasing sequence while the transaction
holds the same user's head lock. All final row states and the final head become
visible atomically at commit. Intermediate values may no longer exist if the
same row is updated repeatedly, but clients can safely advance to the captured
global head because no later transaction could have committed beyond it.

### Realtime

Existing post-push `sync_version` bumps still nudge pulls. If a notification is
missed, manual or scheduled sync reads the durable committed head. Correctness
does not depend on Realtime delivery.

## Backward Compatibility and Rollout

A timestamp cursor cannot be converted safely by comparing timestamps: the
known bug allows a historically missed row to have an arbitrarily older
timestamp. Cursor v2 therefore requires one metadata reconciliation:

1. Deploy the server migration first and backfill all current rows.
2. A v2-capable client detects an absent/non-v2 `last_sync_cursor`.
3. It captures committed head H.
4. For each table, page metadata through `change_seq <= H`:
   `sync_id`, revision, deletion state, `updated_at`, and `change_seq`.
5. Compare remote metadata with local identity, revision, deletion, and pending
   state.
6. Fetch full ciphertext only for missing, mismatched, tombstoned, or ambiguous
   rows.
7. After complete reconciliation through H, persist `{"v":2,"seq":"H"}`.

This repairs rows already skipped by v1 without clearing local data or
redownloading all ciphertext.

Keep the v1 timestamp columns, indexes, overlap logic and `last_sync_at` while
clients without cursor v2 are supported. A downgrade to timestamp-only sync is
not fully safe. If it must be supported, mark the local partition as requiring a
v2-capable client rather than silently regressing.
















## Regression Coverage

The executable single-connection migration coverage is
[`supabase/functions/_shared/sync_change_seq_migration_test.ts`](../supabase/functions/_shared/sync_change_seq_migration_test.ts).
It applies the real migration to UUID-auth, production-shaped tables and
verifies:

- deterministic mixed-table/per-user backfill and correct heads;
- positive, non-null sequences;
- sequential allocation;
- transaction rollback without a permanent gap;
- ordered parent/child writes in one transaction;
- null-`auth.uid()` administrative fallback;
- unconditional overwrite of client-supplied sequences; and
- authenticated/null-auth horizon RPC behavior.

PGlite has only one embedded connection, so it does not claim to prove:

- T1 starts early, T2 commits first, and T1 later receives the higher sequence;
- T2 blocks while T1 holds the head lock;
- a third session observes the prior committed horizon while T1 is open; or
- administrative sorted-head locking and SQLSTATE `40P01` retry under actual
  contention.

Those cases are covered by the opt-in real-PostgreSQL harness
[`supabase/functions/_shared/sync_change_seq_postgres_concurrency_test.ts`](../supabase/functions/_shared/sync_change_seq_postgres_concurrency_test.ts),
which uses independently committing connections against a disposable server.

The Dart sync suites cover cursor encoding and regression rejection, legacy
gap repair, bounded horizons, empty-entity advancement, failure
non-advancement, capability fallback and downgrade refusal, multi-page
tie-breaker boundaries, cost-event metadata shape, and the current seven-
entity pull order.

## Open Questions

1. Is per-user write serialization acceptable? Current pushes are already
   sequential and user-scoped, but server cascades and simultaneous devices
   need production-shaped benchmarking.
2. What minimum client version and forced-upgrade policy is acceptable?
   Coexistence does not make unupgraded timestamp-only clients safe.
3. Should `sync_attachments` adopt `change_seq` in a later unification, or
   remain under its separate attachment inventory workflow?
4. Can every administrative/service-role sync writer obey head-first,
   sorted-user locking? Otherwise those paths need bounded `40P01` retry or
   explicit head-first RPCs.
5. Should a Realtime event received during an active sync latch a follow-up
   pull? The durable cursor prevents loss, but a latch would reduce discovery
   latency.
