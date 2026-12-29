// SPDX-License-Identifier: MIT
import { cloudLog, type PlanStore } from "./cloud-plan";
import { GATEWAY_HEALTH_SCHEMA_COLUMNS } from "../operation-health-protocol";
import { retainedByteExpression } from "../retained-history";

export const CLOUD_AAD_TABLES = ["messages", "app_events", "inbound_queue", "media_actions"] as const;

/** Serving expiry may change with a plan. The expiry authenticated by existing
 * ciphertext stays immutable until that ciphertext is replaced. Nullable
 * columns add no logical byte debt to predecessor records.
 */
function invalidSchema(): never {
  cloudLog("history", "failed", { errorType: "CloudHistorySchemaError", errorCode: "cloud_history_schema_invalid" });
  throw new Error("cloud_history_schema_invalid");
}

export function migrateCloudHistorySchema(sql: SqlStorage, version: number, store: PlanStore): void {
  const privateVersion = store.get<number>("cloud-history-schema:v1");
  if (privateVersion !== undefined && privateVersion !== 1) invalidSchema();
  const installed = privateVersion === 1 && version >= 19;
  const triggers = !installed ? sql.exec<{ name: string; sql: string }>("SELECT name,sql FROM sqlite_master WHERE type='trigger' ORDER BY rowid").toArray() : [];
  let changed = false;
  for (const table of CLOUD_AAD_TABLES) {
    const columns = sql.exec<{ name: string }>(`PRAGMA table_info(${table})`).toArray();
    if (!columns.some(column => column.name === "aad_expires_at")) {
      if (installed) invalidSchema();
      sql.exec(`ALTER TABLE ${table} ADD COLUMN aad_expires_at INTEGER`);
      changed = true;
    }
  }
  if (changed && version >= 17) {
    const updated = triggers.map(trigger => {
      let body = trigger.sql;
      for (const table of CLOUD_AAD_TABLES) if (trigger.name.startsWith(`retained_${table}_`)) {
        const columns = GATEWAY_HEALTH_SCHEMA_COLUMNS[table];
        for (const prefix of ["NEW.", "OLD."]) body = body.replaceAll(
          retainedByteExpression(columns.filter(column => column !== "aad_expires_at"), prefix),
          retainedByteExpression(columns, prefix),
        );
      }
      return body;
    });
    // Channel bucket and metering triggers retain their original order.
    for (const trigger of triggers) sql.exec(`DROP TRIGGER "${trigger.name}"`);
    for (const body of updated) sql.exec(body);
  }
  for (const table of CLOUD_AAD_TABLES) {
    const name = `cloud_${table}_ciphertext_update`;
    if (installed) {
      if (!sql.exec("SELECT 1 FROM sqlite_master WHERE type='trigger' AND name=?", name).toArray().length) invalidSchema();
    } else sql.exec(`CREATE TRIGGER IF NOT EXISTS ${name} AFTER UPDATE OF nonce,ciphertext ON ${table}
      WHEN NEW.aad_expires_at IS NOT NULL AND (NEW.nonce IS NOT OLD.nonce OR NEW.ciphertext IS NOT OLD.ciphertext)
      BEGIN UPDATE ${table} SET aad_expires_at=NULL WHERE rowid=NEW.rowid; END`);
  }
  if (privateVersion !== 1) store.put("cloud-history-schema:v1", 1);
}

interface Identity { kind: string; recordId: string; channelId: string; messageId: string; createdAt: number; expiresAt: number }
/** This lookup never grants read access. Existing lifecycle and metadata
 * fences still reject a row changed during asynchronous decryption.
 */
export function cloudAuthenticatedExpiry(sql: SqlStorage, identity: Identity): number {
  let table: string, predicate: string, values: SqlStorageValue[];
  switch (identity.kind) {
    case "message": table = "messages"; predicate = "channel_id=? AND message_id=?"; values = [identity.channelId, identity.messageId]; break;
    case "event": table = "app_events"; predicate = "event_id=?"; values = [identity.recordId]; break;
    case "inbound": table = "inbound_queue"; predicate = "buffer_id=?"; values = [identity.recordId]; break;
    case "media_metadata": table = "media_actions"; predicate = "media_action_id=?"; values = [identity.recordId]; break;
    default: return identity.expiresAt;
  }
  const row = sql.exec<{ aad_expires_at: number | null; expires_at: number; created_at: number }>(
    `SELECT aad_expires_at,expires_at,created_at FROM ${table} WHERE ${predicate}`, ...values,
  ).toArray()[0];
  return row && row.created_at === identity.createdAt && row.expires_at === identity.expiresAt
    ? row.aad_expires_at ?? identity.expiresAt : identity.expiresAt;
}
