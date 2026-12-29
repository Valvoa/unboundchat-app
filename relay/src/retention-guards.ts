// SPDX-License-Identifier: MIT
import { MAX_RETAINED_BYTES, MAX_CHANNEL_RETAINED_BYTES } from "./retained-limits";
// At most 3,200 missed-count rows can own gap detail, across all conversations. Together with
// singleton/counter/fence rows their fixed charges fit in 2 MiB. Payload never
// spends this allowance; every byte still enters the ordinary retained ledger.
export const CLEANUP_METADATA_BYTES = 2 * 1024 * 1024;
const cleanupMetadataTables = new Set(["retention_cleanup", "history_gap_counts", "retention_deleted_channels", "retention_push_backfills", "retention_push_supersessions", "retention_push_counts", "rate_windows", "push_terminal_failure_state", "gateway_meta", "devices", "push_provider_admission", "push_failure_coverage"]);
export function cleanupMetadataGuard(table: string): string | null {
  if (!cleanupMetadataTables.has(table)) return null;
  const channel = ["history_gap_counts", "retention_deleted_channels", "retention_push_supersessions"].includes(table) ? "NEW.channel_id" : "''";
  // These rows add no events or receipts. Existing slot debt must not block
  // its own cleanup, even while the ranking allowance is being reduced.
  return `/* Bounded cleanup metadata, embedded in a trigger. */ SELECT CASE WHEN (SELECT bytes FROM retained_totals WHERE singleton=1)>${MAX_RETAINED_BYTES}+${CLEANUP_METADATA_BYTES}+COALESCE((SELECT bytes FROM retention_admission WHERE channel_id=''),0) THEN RAISE(ABORT,'retained_byte_quota_exceeded')
    WHEN EXISTS(SELECT 1 FROM retained_usage WHERE channel_id=${channel} AND channel_id!='' AND bytes>${MAX_CHANNEL_RETAINED_BYTES}+${CLEANUP_METADATA_BYTES}+COALESCE((SELECT a.bytes FROM retention_admission a WHERE a.channel_id=retained_usage.channel_id),0)) THEN RAISE(ABORT,'channel_retention_quota_exceeded') END;`;
}
// Quota guards are installed just before a table's first mutation. Replacing
// every trigger at startup repeatedly reads SQLite's schema catalog. The KV
// receipt shares the DDL transaction, so rollback cannot leave a false memo.
const owners = new WeakMap<SqlStorage, SyncKvStorage>();
export function registerRetentionGuards(sql: SqlStorage, kv: SyncKvStorage): void {
  owners.set(sql,kv);
}
export function ensureRetentionGuards(sql: SqlStorage, query: string, run: Pick<SqlStorage,"exec"> = sql): void {
  const kv = owners.get(sql);
  if (kv===undefined) return;
  const table = /^\s*(?:INSERT(?: OR \w+)? INTO|UPDATE|DELETE FROM)\s+"?([a-z_]+)"?\b/i.exec(query)?.[1];
  if (table===undefined) return;
  // Payload triggers also update the gateway's byte ledger. Its old guard
  // must be upgraded in this same transaction before reserve can be used.
  if (["messages","inbound_queue","app_events","app_prompts"].includes(table)) ensureRetentionGuards(sql,"UPDATE gateway_meta",run);
  if (/^\s*DELETE FROM/i.test(query)) return;
  const key = `retention-guards:v3:${table}`;
  if (kv.get<boolean>(key)) return;
  const triggers = run.exec<{ name: string; sql: string }>(
    "SELECT name,sql FROM sqlite_master WHERE type='trigger' AND name IN (?,?)",
    `retained_${table}_insert`,`retained_${table}_update`).toArray();
  for (const trigger of triggers) {
    let body = trigger.sql.replaceAll("bytes FROM retained_totals WHERE singleton=1)>268369920",`bytes FROM retained_totals WHERE singleton=1)>${MAX_RETAINED_BYTES-65536}`)
      .replaceAll("bytes FROM retained_totals WHERE singleton=1)>268435456",`bytes FROM retained_totals WHERE singleton=1)>${MAX_RETAINED_BYTES}`).replace(
      /(\(SELECT (bytes|events|receipts) FROM retained_totals WHERE singleton=1\)>\d+)(?=\s+THEN\s+RAISE)/g,
      (_, bound: string, metric: string) => `${bound}+COALESCE((SELECT ${metric} FROM retention_admission WHERE channel_id=''),0)`,
    ).replace(/\b(bytes|events|receipts)>(\d+)(?=\s+OR\s|\)\))/g,
      (_, metric: string, bound: string) => `${metric}>${bound}+COALESCE((SELECT a.${metric} FROM retention_admission a WHERE a.channel_id=retained_usage.channel_id),0)`);
    const metadata = cleanupMetadataGuard(table);
    if (metadata !== null) body = body.replace(/SELECT CASE WHEN[\s\S]*?END;/,metadata);
    if (body===trigger.sql) {
      if (body.includes("_quota_exceeded") && !body.includes("FROM retention_admission")) throw new Error("unsupported_retention_guard");
      continue;
    }
    run.exec(`DROP TRIGGER "${trigger.name}"`);
    run.exec(body);
  }
  kv.put(key,true);
}

export function markRetentionGuards(sql: SqlStorage, table: string): void {
  owners.get(sql)?.put(`retention-guards:v3:${table}`,true);
}
