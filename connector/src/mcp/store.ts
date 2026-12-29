// SPDX-License-Identifier: MIT
import { DeliveryStore } from "../core/store";
import { hash, secret } from "../shared/security";
import { requireValue, record } from "../shared/errors";
import { stableJson } from "../shared/wire";
import { phoneTool, phoneTools } from "./catalog";
import type { PhoneAnswer, PhoneReceipt, PhoneRequestEvent } from "./transport";

export interface PhoneConfig { bindingId: string; token: string; port: number }
interface Row { request_id: string; fingerprint: string; event: string; receipt: string; sent: number }
export const terminal = (receipt: PhoneAnswer) => ["succeeded", "denied", "cancelled", "expired", "outcome_unknown"].includes(receipt.state);
export const errorCodes = ["unsupported_capability", "device_offline", "device_locked", "foreground_required",
  "permission_missing", "permission_revoked", "approval_denied", "context_unverified", "biometric_unavailable",
  "biometric_rejected", "expired", "cancelled", "too_late", "not_found", "revision_conflict", "scope_violation",
  "idempotency_conflict", "quota_exceeded", "provider_unavailable", "timed_out", "outcome_unknown"];
export function toolError(code: string, requestId = "", expires = 0, unknown = false): PhoneReceipt {
  return { request_id: requestId, state: unknown ? "outcome_unknown" : "denied", effect: unknown ? "unknown" : "none",
    result: null, error: { code, retryable: ["device_offline", "provider_unavailable", "timed_out"].includes(code), retry_after_ms: 1000 }, expires_at_ms: expires };
}

/** Own tables share the connector's FULL-synchronous SQLite commit boundary.
 * No chat schema changes, content logs, cleanup of dedup keys, or blind replays.
 */
export class PhoneStore {
  constructor(readonly core: DeliveryStore, readonly bindingId: string) {
    core.binding(bindingId);
    core.db.exec(`
      CREATE TABLE IF NOT EXISTS phone_mcp_config(binding_id TEXT PRIMARY KEY REFERENCES bindings(id) ON DELETE CASCADE, token TEXT NOT NULL, port INTEGER NOT NULL DEFAULT 0);
      CREATE TABLE IF NOT EXISTS phone_mcp_tools(binding_id TEXT NOT NULL REFERENCES bindings(id) ON DELETE CASCADE, name TEXT NOT NULL, enabled INTEGER NOT NULL, PRIMARY KEY(binding_id,name));
      CREATE TABLE IF NOT EXISTS phone_requests(sequence INTEGER PRIMARY KEY AUTOINCREMENT, binding_id TEXT NOT NULL REFERENCES bindings(id) ON DELETE CASCADE, request_id TEXT UNIQUE NOT NULL, tool TEXT NOT NULL, operation_id TEXT NOT NULL, phone_id TEXT NOT NULL, fingerprint TEXT NOT NULL, event TEXT NOT NULL, receipt TEXT NOT NULL, sent INTEGER NOT NULL DEFAULT 0, UNIQUE(binding_id,tool,operation_id));
      CREATE INDEX IF NOT EXISTS phone_requests_target ON phone_requests(binding_id,phone_id,sequence);
    `);
    core.transaction(() => {
      core.db.query("INSERT OR IGNORE INTO phone_mcp_config(binding_id,token) VALUES(?,?)").run(bindingId, secret());
      for (const name of ["phone_capabilities", "phone_request_status", "phone_request_cancel"])
        core.db.query("INSERT OR IGNORE INTO phone_mcp_tools(binding_id,name,enabled) VALUES(?,?,1)").run(bindingId, name);
    });
    core.secureFiles();
  }
  config(): PhoneConfig {
    this.core.binding(this.bindingId);
    const row = this.core.db.query<{ token: string; port: number }, [string]>("SELECT token,port FROM phone_mcp_config WHERE binding_id=?").get(this.bindingId)!;
    return { bindingId: this.bindingId, ...row };
  }
  setPort(port: number) {
    requireValue(Number.isInteger(port) && port >= 1 && port <= 65535, "invalid_phone_port");
    this.core.db.query("UPDATE phone_mcp_config SET port=? WHERE binding_id=?").run(port, this.bindingId);
  }
  enabled(name: string): boolean {
    return !!this.core.db.query("SELECT 1 FROM phone_mcp_tools WHERE binding_id=? AND name=? AND enabled=1").get(this.bindingId, name);
  }
  setEnabled(name: string, enabled: boolean) {
    requireValue(!!phoneTool(name), "unknown_phone_tool");
    this.core.transaction(() => {
      this.core.db.query("INSERT INTO phone_mcp_tools(binding_id,name,enabled) VALUES(?,?,?) ON CONFLICT(binding_id,name) DO UPDATE SET enabled=excluded.enabled").run(this.bindingId, name, enabled ? 1 : 0);
      if (!enabled) {
        for (const row of this.rows()) {
          const event = JSON.parse(row.event) as PhoneRequestEvent;
          if (event.tool !== name || terminal(JSON.parse(row.receipt))) continue;
          this.save(row.request_id, toolError("permission_revoked", row.request_id, event.expires_at_ms, !!row.sent));
        }
      }
      this.core.log(enabled ? "phone_tool_enabled" : "phone_tool_disabled");
    });
  }
  tools() { return phoneTools.filter(tool => this.enabled(tool.name)); }
  rows(): Row[] {
    return this.core.db.query<Row, [string]>("SELECT request_id,fingerprint,event,receipt,sent FROM phone_requests WHERE binding_id=? ORDER BY sequence").all(this.bindingId);
  }
  row(requestId: string): Row | null {
    return this.core.db.query<Row, [string, string]>("SELECT request_id,fingerprint,event,receipt,sent FROM phone_requests WHERE binding_id=? AND request_id=?").get(this.bindingId, requestId);
  }
  prior(tool: string, operationId: string): Row | null {
    return this.core.db.query<Row, [string, string, string]>("SELECT request_id,fingerprint,event,receipt,sent FROM phone_requests WHERE binding_id=? AND tool=? AND operation_id=?").get(this.bindingId, tool, operationId);
  }
  admitAnswer(requestId: string, answer: PhoneReceipt) {
    const usage = this.core.db.query<{ bytes: number }, [string]>("SELECT COALESCE(SUM(length(CAST(event AS BLOB))+length(CAST(receipt AS BLOB))),0) AS bytes FROM phone_requests WHERE binding_id=?").get(this.bindingId)!;
    const priorBytes = Buffer.byteLength(this.row(requestId)!.receipt);
    requireValue(usage.bytes - priorBytes + Buffer.byteLength(JSON.stringify(answer)) <= 32 * 1024 * 1024, "phone_storage_quota", 507);
  }
  save(requestId: string, receipt: PhoneReceipt) {
    this.core.db.query("UPDATE phone_requests SET receipt=? WHERE binding_id=? AND request_id=?").run(JSON.stringify(receipt), this.bindingId, requestId);
  }
  get(requestId: string, now: number): PhoneReceipt | null {
    const row = this.row(requestId);
    if (!row) return null;
    let receipt = JSON.parse(row.receipt) as PhoneReceipt;
    if (!terminal(receipt) && now >= receipt.expires_at_ms) {
      receipt = toolError(row.sent ? "outcome_unknown" : "expired", requestId, receipt.expires_at_ms, !!row.sent);
      if (!row.sent) receipt.state = "expired";
      this.save(requestId, receipt);
      this.core.log("phone_request_expired");
    }
    return receipt;
  }
  create(tool: string, args: Record<string, unknown>, now: number): { receipt: PhoneReceipt; event: PhoneRequestEvent | null } {
    const fingerprint = hash(stableJson({ tool, arguments: args }));
    return this.core.transaction(() => {
      const prior = this.prior(tool, args.operation_id as string);
      if (prior) {
        if (prior.fingerprint !== fingerprint) return { receipt: toolError("idempotency_conflict", prior.request_id), event: null };
        return { receipt: this.get(prior.request_id, now)!, event: null };
      }
      const usage = this.core.db.query<{ n: number; bytes: number }, [string]>("SELECT COUNT(*) AS n,COALESCE(SUM(length(CAST(event AS BLOB))+length(CAST(receipt AS BLOB))),0) AS bytes FROM phone_requests WHERE binding_id=?").get(this.bindingId)!;
      if (usage.n >= 10000 || usage.bytes + Buffer.byteLength(JSON.stringify(args)) + 2048 > 32 * 1024 * 1024)
        return { receipt: toolError("quota_exceeded"), event: null };
      const requestId = crypto.randomUUID();
      const lifetime = tool === "phone_location_get" ? (args.max_age_s === 0 ? 15000 : 5000) : tool === "desktop_request_help" ? 600000 : 300000;
      const expires = Math.min(now + lifetime, typeof args.expires_at_ms === "number" ? args.expires_at_ms : Number.MAX_SAFE_INTEGER);
      const receipt: PhoneReceipt = { request_id: requestId, state: "queued", effect: "none", result: null, error: null, expires_at_ms: expires };
      const event: PhoneRequestEvent = { type: "phone_request", version: 1, sequence: 0, binding_id: this.bindingId,
        request_id: requestId, idempotency_key: hash(stableJson([this.bindingId, tool, args.operation_id])), payload_hash: fingerprint,
        tool, phone_id: args.phone_id as string, conversation_id: args.conversation_id as string | null,
        context_verified: false, arguments: args, created_at_ms: now, expires_at_ms: expires, execution_budget_ms: 30000 };
      const inserted = this.core.db.query("INSERT INTO phone_requests(binding_id,request_id,tool,operation_id,phone_id,fingerprint,event,receipt) VALUES(?,?,?,?,?,?,?,?)").run(this.bindingId, requestId, tool, args.operation_id as string, event.phone_id, fingerprint, JSON.stringify(event), JSON.stringify(receipt));
      event.sequence = Number(inserted.lastInsertRowid);
      this.core.db.query("UPDATE phone_requests SET event=? WHERE request_id=?").run(JSON.stringify(event), requestId);
      this.core.log("phone_request_saved");
      return { receipt, event };
    });
  }
  markSent(requestId: string) {
    this.core.db.query("UPDATE phone_requests SET sent=1 WHERE binding_id=? AND request_id=?").run(this.bindingId, requestId);
  }
}

/** App errors may contain only the reviewed vocabulary, never platform exception text. */
export function validAnswer(answer: PhoneAnswer): boolean {
  if (!record(answer) || Object.keys(answer).sort().join() !== "effect,error,result,state") return false;
  if (!["queued", "awaiting_user", "executing", "succeeded", "denied", "cancelled", "expired", "outcome_unknown"].includes(answer.state) || !["none", "confirmed", "unknown"].includes(answer.effect)) return false;
  if (answer.error !== null && (!record(answer.error) || Object.keys(answer.error).sort().join() !== "code,retry_after_ms,retryable" || !errorCodes.includes(answer.error.code) || typeof answer.error.retryable !== "boolean" || !Number.isSafeInteger(answer.error.retry_after_ms) || answer.error.retry_after_ms < 0)) return false;
  if (answer.state === "succeeded") return answer.error === null && answer.effect === "confirmed";
  if (answer.result !== null) return false;
  if (answer.state === "outcome_unknown") return answer.effect === "unknown" && answer.error !== null;
  return answer.effect === "none" && (["denied", "cancelled", "expired"].includes(answer.state) ? answer.error !== null : answer.error === null);
}
