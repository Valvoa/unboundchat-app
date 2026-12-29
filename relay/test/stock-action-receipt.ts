// SPDX-License-Identifier: MIT
import { GatewayRelay as ProductGatewayRelay, type GatewayAccess } from "../src/index";
import { fingerprintAtVersion, type FingerprintKeyEnvironment } from "../src/crypto";

export type StockActionType = "send_text" | "answer_prompt" | "stop_run";

/** Only the stock Wrangler entrypoint exports this class. Product code and
 * migrations stay untouched. A public event lacks the saved bufferId, and Stop
 * has no event at all, so recovery must read the actual receipt instead. */
export class GatewayRelay extends ProductGatewayRelay {
  constructor(private readonly stockState: DurableObjectState, private readonly stockKeys: Env) {
    super(stockState, stockKeys);
    if (Reflect.get(stockKeys, "RELAY_TEST_MODE") !== "true") throw new Error("stock_test_mode_required");
  }

  async stockActionReceipt(access: GatewayAccess, type: StockActionType, channelId: string, id: string) {
    return readStockActionReceipt(this, this.stockState, access, type, channelId, id, this.stockKeys);
  }
}

export async function readStockActionReceipt(gateway: ProductGatewayRelay, state: DurableObjectState,
  access: GatewayAccess, type: StockActionType, channelId: string, id: string, keys: FingerprintKeyEnvironment) {
  const sql = state.storage.sql;
  if (type === "send_text") {
    const row = sql.exec<{ buffer_id: string; event_id: string; event_sequence: number; expires_at: number;
      content_hash: string; fingerprint_key_version: number }>(
      `SELECT buffer_id,event_id,event_sequence,expires_at,content_hash,fingerprint_key_version FROM user_submissions
       WHERE channel_id=? AND client_message_id=?`, channelId, id).toArray()[0];
    const residue = row === undefined ? sql.exec<{ n: number }>(`SELECT (
        EXISTS(SELECT 1 FROM messages WHERE channel_id=? AND message_id=?) +
        EXISTS(SELECT 1 FROM app_events WHERE channel_id=? AND message_id=?) +
        EXISTS(SELECT 1 FROM inbound_queue WHERE channel_id=? AND client_message_id=?)
      ) AS n`, channelId, id, channelId, id, channelId, id).one().n : 0;
    // Snapshot before getStatus: its expiry sweep must not turn an expired
    // receipt into evidence of absence. Validate access before returning it.
    await gateway.getStatus(access);
    if (row === undefined) {
      return residue === 0 ? { action: null, result: null } : { unknown: true };
    }
    if (row.expires_at <= Date.now()) return { unknown: true };
    const text = await gateway.testReadMessageContent({ access, channelId, messageId: id });
    const fingerprint = await fingerprintAtVersion(access, "message_content", text, row.fingerprint_key_version, keys);
    if (fingerprint.digest !== row.content_hash) return { unknown: true };
    return { action: { type, channelId, clientMessageId: id, text }, result: [201, {
      protocolVersion: 2, type: "message_accepted", gatewayId: access.gatewayId,
      channelId, messageId: id, bufferId: row.buffer_id, eventId: row.event_id, sequence: row.event_sequence,
    }] };
  }
  // Never filter out expired or reserved receipts: either is UNKNOWN rather
  // than evidence of absence. These are point reads, not history scans.
  const row = type === "answer_prompt"
    ? sql.exec<{ state: string; result_json: string | null; expires_at: number }>(
      "SELECT state,result_json,expires_at FROM app_prompt_answers WHERE answer_id=?", id).toArray()[0]
    : sql.exec<{ state: string; result_json: string | null; expires_at: number }>(
      "SELECT state,result_json,expires_at FROM app_control_actions WHERE client_action_id=?", id).toArray()[0];
  await gateway.getStatus(access);
  if (row === undefined) return { action: null, result: null };
  if (row.expires_at <= Date.now() || row.result_json === null ||
      !(type === "answer_prompt" ? ["submitted", "acknowledged"] : ["requested"]).includes(row.state)) {
    return { unknown: true };
  }
  const result = JSON.parse(row.result_json) as Record<string, unknown>;
  const action = type === "answer_prompt"
    ? { type, channelId: result.channelId, answerId: result.answerId, promptId: result.promptId,
        promptMessageId: result.promptMessageId, optionId: result.optionId }
    : { type, channelId: result.channelId, clientActionId: result.clientActionId };
  return { action, result: [202, result] };
}
