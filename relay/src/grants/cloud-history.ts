// SPDX-License-Identifier: MIT
import { CLOUD_AAD_TABLES } from "./cloud-history-schema";
import type { CloudBindingPlan, PlanStore } from "./cloud-plan";
import { CLOUD_PAID_BYTES } from "./cloud-plan";
import { MAX_RETAINED_BYTES, MAX_CHANNEL_RETAINED_BYTES } from "../retained-limits";

/** Keep metering, metadata reserves, active queues and receipt bounds. Repair
 * the predecessor binary ceiling once to match the signed decimal capacity.
 * Do not lower SQL bounds on lapse: the archive must remain downloadable.
 */
export function configureCloudHistoryCapacity(sql: SqlStorage, kv: PlanStore, plan: CloudBindingPlan): void {
  if (plan.enforcement !== "on" || !plan.limits().paid || kv.get("cloud:sql-capacity:v2")) return;
  const triggers = sql.exec<{ name: string; sql: string }>("SELECT name,sql FROM sqlite_master WHERE type='trigger' ORDER BY rowid").toArray();
  const updated = triggers.map(row => {
    let body = row.sql;
    if (row.name.startsWith("retained_")) for (const from of [MAX_RETAINED_BYTES - 65536, MAX_RETAINED_BYTES, MAX_CHANNEL_RETAINED_BYTES, 50 * 1024 ** 3]) body = body.replace(new RegExp(`(?<![0-9])${from}(?![0-9])`, "g"), String(CLOUD_PAID_BYTES));
    return body;
  });
  // Channel bucket and metering triggers depend on their original order.
  // Rebuild the catalog in that order, in the caller's transaction.
  if (updated.some((body, i) => body !== triggers[i]!.sql)) {
    for (const row of triggers) sql.exec(`DROP TRIGGER "${row.name}"`);
    for (const body of updated) sql.exec(body);
  }
  kv.put("cloud:sql-capacity:v1", true);
  kv.put("cloud:sql-capacity:v2", true);
}

const tables = ["messages", "app_events", "inbound_queue", "app_prompts", "app_prompt_answers", "app_control_actions", "media_objects", "media_actions"] as const;
/** Bounded, resumable expiry updates. Each pass shares the owning transaction.
 * Rows already past their old age are never resurrected by an upgrade.
 */
export function reconcileCloudHistory(sql: SqlStorage, kv: PlanStore, plan: CloudBindingPlan, now: number): void {
  if (plan.enforcement === "off") return;
  const key = plan.enforcement === "shadow" ? "cloud:shadow-history:v1" : "cloud:history:v1";
  const policy = plan.retentionState();
  const saved = kv.get<{ policy: string; table: number; cursor: number }>(key);
  const state = saved?.policy === policy ? saved : { policy, table: 0, cursor: 0 };
  if (state.table >= tables.length) return;
  const table = tables[state.table]!;
  const rows = sql.exec<{ cloud_rowid: number; created_at: number; expires_at: number }>(`SELECT rowid AS cloud_rowid,created_at,expires_at FROM ${table} WHERE rowid>? ORDER BY rowid LIMIT 200`, state.cursor).toArray();
  for (const row of rows) {
    const next = plan.retainedExpiry(row.created_at, row.expires_at);
    if (next !== row.expires_at && (next < row.expires_at || row.expires_at > now)) sql.exec(`UPDATE ${table} SET ${CLOUD_AAD_TABLES.includes(table as typeof CLOUD_AAD_TABLES[number]) ? "aad_expires_at=COALESCE(aad_expires_at,expires_at)," : ""}expires_at=? WHERE rowid=?`, next, row.cloud_rowid);
  }
  state.cursor = rows.at(-1)?.cloud_rowid ?? state.cursor;
  if (rows.length < 200) { state.table++; state.cursor = 0; }
  kv.put(key, state);
}
