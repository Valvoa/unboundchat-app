// SPDX-License-Identifier: MIT
import { assert } from "@std/assert";

const migrationUrl = new URL(
  "../../migrations/20260722010000_delete_user_saga.sql",
  import.meta.url,
);
const sql = await Deno.readTextFile(migrationUrl);
const hermesMigrationUrl = new URL(
  "../../migrations/20260907000716_hermes_account_deletion_stage.sql",
  import.meta.url,
);
const hermesSql = await Deno.readTextFile(hermesMigrationUrl);
const mediaProofMigrationUrl = new URL(
  "../../migrations/20260910051751_hermes_media_terminal_proof.sql",
  import.meta.url,
);
const mediaProofSql = await Deno.readTextFile(mediaProofMigrationUrl);

async function exists(path: string): Promise<boolean> {
  try {
    await Deno.stat(new URL(`../../../${path}`, import.meta.url));
    return true;
  } catch (error) {
    if (error instanceof Deno.errors.NotFound) return false;
    throw error;
  }
}

/** The same two signs as `isPublicCopyAt` in `test/helpers/public_copy.dart`. */
const isPublicCopy = await exists("EXPORT_MANIFEST.json") &&
  !await exists("config/staging.json");

/** The public source copy puts a licence line above each migration. */
function withoutLicenceLine(sql: string): string {
  const text = sql.trimStart();
  return isPublicCopy
    ? text.replace(/^-- SPDX-License-Identifier: \S+\n/, "")
    : text;
}

function functionDefinition(source: string, name: string): string {
  const marker = `CREATE OR REPLACE FUNCTION public.${name}`;
  const start = source.indexOf(marker);
  assert(start >= 0, name);
  const next = source.indexOf("CREATE OR REPLACE FUNCTION public.", start + 1);
  return source.slice(start, next < 0 ? source.length : next);
}

Deno.test("migration evolves receipts forward without dropping capability rows", () => {
  assert(sql.includes("ALTER TABLE public.account_deletion_receipts"));
  assert(
    !/DROP\s+TABLE\s+(IF\s+EXISTS\s+)?public\.account_deletion_receipts/i.test(
      sql,
    ),
  );
  assert(sql.includes("account_deletion_receipts_capability_hash_idx"));
  assert(sql.includes("WHEN 'prepared' THEN 'quiescing'"));
  assert(sql.includes("WHEN 'completed' THEN 'external_storage'"));
  assert(sql.includes("completed_at = NULL"));
  assert(sql.includes("expires_at = NULL"));
});

Deno.test("migration has every durable state, lease, and checkpoint", () => {
  for (
    const state of [
      "quiescing",
      "external_storage",
      "revenuecat",
      "relational",
      "auth",
      "verifying",
      "completed",
    ]
  ) {
    assert(sql.includes(`'${state}'`), state);
  }
  for (
    const field of [
      "attempt_count",
      "last_error_code",
      "lease_token",
      "lease_expires_at",
      "quiesce_until",
      "revenuecat_customer_ids",
    ]
  ) {
    assert(sql.includes(field), field);
  }
  assert(sql.includes("INTERVAL '18 minutes'"));
  assert(sql.includes("INTERVAL '30 days'"));
  assert(sql.includes("account_deletion_tombstones"));
  assert(sql.includes("persist_account_deletion_progress"));
  assert(sql.includes("purge_expired_account_deletion_receipts"));
  assert(sql.includes("WITH expired_batch AS"));
  assert(sql.includes("ORDER BY receipt.expires_at\n    LIMIT 500"));
});

Deno.test("all sync writers and signed upload admission share the deletion block", () => {
  assert(sql.includes("reject_sync_write_during_account_deletion"));
  for (
    const table of [
      "user_sync_profiles",
      "sync_folders",
      "sync_conversations",
      "sync_messages",
      "sync_attachments",
      "sync_tool_data",
      "sync_agent_memories",
      "sync_cost_events",
    ]
  ) {
    assert(sql.includes(`'${table}'`), table);
  }
  const activePredicate = sql.slice(
    sql.indexOf("CREATE OR REPLACE FUNCTION public.is_sync_profile_active"),
  );
  assert(activePredicate.includes("account_deletion_receipts"));
  assert(!activePredicate.includes("deletion.status <> 'completed'"));
  assert(activePredicate.includes("pg_catalog.to_jsonb(OLD)"));
});

Deno.test("relational inventory is explicit and future UUID user tables fail closed", () => {
  for (
    const table of [
      "profiles",
      "user_sync_profiles",
      "sync_folders",
      "sync_conversations",
      "sync_messages",
      "sync_attachments",
      "sync_tool_data",
      "sync_agent_memories",
      "sync_cost_events",
      "user_subscriptions",
      "user_devices",
      "sync_encryption_reset_guards",
      "sync_session_reset_generations",
      "sync_session_ciphertext_capabilities",
      "sync_account_ciphertext_epochs",
      "revenuecat_webhook_events",
      "ai_content_reports",
      "developer_contacts",
    ]
  ) {
    assert(sql.includes(`'${table}'`), table);
  }
  assert(sql.includes("unallowlisted_user_table"));
  assert(sql.includes("unallowlisted_auth_user_table"));
  assert(sql.includes("'account_deletion_tombstones'"));
  assert(sql.includes("'admin_operation_events'"));
  assert(!sql.includes("DELETE FROM public.user_milestones"));
  assert(!sql.includes("DELETE FROM public.daily_active_users"));
});

Deno.test("relational deletion is bounded and reports residual pages", () => {
  assert(sql.includes("batch_size CONSTANT INTEGER := 500"));
  assert(sql.includes("SELECT ctid FROM public.%I"));
  assert(!sql.includes("%I::TEXT = $1::TEXT"));
  assert(sql.includes("LIMIT 1'\n        ') AS bounded_residual"));
  assert(sql.includes("ai_content_reports_user_id_deletion_idx"));
  assert(sql.includes("developer_contacts_user_id_deletion_idx"));
  assert(sql.includes("app_logs_user_id_deletion_idx"));
  assert(sql.includes("'complete', complete"));
  assert(sql.includes("'residuals', residuals"));
});

Deno.test("RLS and RPC authority remain service-role only", () => {
  assert(sql.includes("ENABLE ROW LEVEL SECURITY"));
  assert(sql.includes("FROM PUBLIC, anon, authenticated"));
  assert(sql.includes("TO service_role"));
  assert(sql.includes("require_account_deletion_service_role"));
  for (
    const rpc of [
      "begin_account_deletion",
      "acquire_account_deletion_lease",
      "checkpoint_account_deletion",
      "delete_account_relational_data",
      "account_deletion_relational_residuals",
    ]
  ) {
    assert(sql.includes(`public.${rpc}`), rpc);
  }
});

Deno.test("Hermes migration adds the proof stage without editing history", () => {
  for (
    const field of [
      "hermes_policy",
      "hermes_target_origin",
      "hermes_inventory_baseline_id",
      "hermes_verified",
      "hermes_inventory_version",
      "hermes_expected_token_count",
      "hermes_expected_gateway_count",
      "hermes_started_at_ms",
      "hermes_verified_at_ms",
    ]
  ) {
    assert(hermesSql.includes(field), field);
  }
  for (
    const constraint of [
      "account_deletion_receipts_hermes_policy_check",
      "account_deletion_receipts_hermes_binding_check",
      "account_deletion_receipts_hermes_proof_check",
      "account_deletion_receipts_hermes_stage_check",
      "account_deletion_tombstones_hermes_policy_check",
      "account_deletion_tombstones_hermes_binding_check",
      "account_deletion_tombstones_hermes_proof_check",
    ]
  ) {
    assert(hermesSql.includes(constraint), constraint);
  }
  assert(hermesSql.includes("'relational' AND p_next_status = 'hermes'"));
  assert(
    hermesSql.includes(
      "hermes_policy IS DISTINCT FROM 'pre_hermes_not_applicable'",
    ),
  );
  assert(hermesSql.includes("account_deletion_live_lease"));
  assert(hermesSql.includes("hermes_original_status"));
  assert(hermesSql.includes("hermes_migrated_at"));
});

Deno.test("Hermes RPCs are service-role-only and proof-gated", () => {
  for (
    const rpc of [
      "bind_account_deletion_hermes_required",
      "checkpoint_account_deletion_hermes",
      "assert_account_deletion_auth_ready",
    ]
  ) {
    assert(hermesSql.includes(`public.${rpc}`), rpc);
  }
  assert(hermesSql.includes("HERMES_TARGET_MISMATCH"));
  assert(hermesSql.includes("account_deletion_hermes_binding_immutable"));
  assert(hermesSql.includes("FROM PUBLIC, anon, authenticated"));
  assert(hermesSql.includes("TO service_role"));
  assert(withoutLicenceLine(hermesSql).startsWith("-- Hermes"));
  assert(hermesSql.includes("BEGIN;"));
  assert(hermesSql.trimEnd().endsWith("COMMIT;"));
});

Deno.test("media terminal proof migration keeps v1 history and requires v2", () => {
  assert(mediaProofSql.includes("p_inventory_version IS DISTINCT FROM 2"));
  assert(mediaProofSql.includes("hermes_inventory_version IN (1, 2)"));
  assert(
    mediaProofSql.includes(
      "CREATE TABLE public.account_deletion_hermes_frozen_authority",
    ),
  );
  assert(
    mediaProofSql.includes(
      "CREATE TABLE public.account_deletion_hermes_v2_proofs",
    ),
  );
  assert(mediaProofSql.includes("account_deletion_has_hermes_auth_authority"));
  assert(
    mediaProofSql.includes("record_account_deletion_hermes_v2_revalidation"),
  );
  assert(
    mediaProofSql.includes(
      "FOR UPDATE;\n  authority_time := pg_catalog.clock_timestamp()",
    ),
  );
  assert(withoutLicenceLine(mediaProofSql).startsWith("-- Media authority"));
  assert(mediaProofSql.trimEnd().endsWith("COMMIT;"));
});

Deno.test("media proof guards every lease and Auth mutation path", () => {
  for (
    const helper of [
      "checkpoint_account_deletion_hermes",
      "assert_account_deletion_auth_ready",
      "acquire_account_deletion_lease",
      "checkpoint_account_deletion",
    ]
  ) {
    const definition = functionDefinition(mediaProofSql, helper);
    assert(definition.includes("FOR UPDATE"), `${helper} row lock`);
    assert(
      definition.includes("pg_catalog.clock_timestamp()"),
      `${helper} clock`,
    );
    assert(definition.includes("SECURITY DEFINER"), `${helper} definer`);
    assert(mediaProofSql.includes(`REVOKE ALL ON FUNCTION public.${helper}`));
  }
  assert(mediaProofSql.includes("status IN ('auth', 'verifying')"));
  assert(mediaProofSql.includes("p_expected_status IN ('auth', 'verifying')"));
  assert(mediaProofSql.includes("account_deletion_media_authority_immutable"));
});

Deno.test("every lease-mutating helper uses the post-lock clock", () => {
  for (
    const helper of [
      "bind_account_deletion_hermes_required",
      "checkpoint_account_deletion_hermes",
      "assert_account_deletion_auth_ready",
      "acquire_account_deletion_lease",
      "checkpoint_account_deletion",
      "renew_account_deletion_lease",
      "persist_account_deletion_progress",
      "snapshot_account_deletion_revenuecat_ids",
      "record_account_deletion_failure",
      "delete_account_relational_data",
    ]
  ) {
    const definition = functionDefinition(hermesSql, helper);
    const lock = definition.indexOf("FOR UPDATE;");
    const clock = definition.indexOf(
      "authority_time := pg_catalog.clock_timestamp()",
    );
    assert(lock >= 0, `${helper} row lock`);
    assert(clock > lock, `${helper} post-lock clock`);
    assert(definition.includes("SECURITY DEFINER"), `${helper} definer`);
    assert(
      definition.includes("SET search_path = ''"),
      `${helper} search path`,
    );
    assert(
      hermesSql.includes(`REVOKE ALL ON FUNCTION public.${helper}`),
      `${helper} revoke`,
    );
    assert(
      hermesSql.includes(`GRANT EXECUTE ON FUNCTION public.${helper}`),
      `${helper} grant`,
    );
  }
  const immutability = functionDefinition(
    hermesSql,
    "enforce_account_deletion_hermes_immutability",
  );
  assert(immutability.includes("pg_catalog.clock_timestamp()"));
  assert(hermesSql.includes("lease_expires_at IS NULL"));
  assert(hermesSql.includes("lease_token IS DISTINCT FROM p_lease_token"));
  assert(hermesSql.includes("'sync_agent_runs'"));
  assert(hermesSql.includes("'user_sync_change_heads'"));
  assert(hermesSql.includes("batch_size CONSTANT INTEGER := 500"));
});
