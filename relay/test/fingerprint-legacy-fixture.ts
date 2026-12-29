// SPDX-License-Identifier: MIT
import { downgradeRetainedHistoryFixture } from "./retained-history-legacy-fixture";
import { env } from "cloudflare:test";
import type { FingerprintIdentity, FingerprintPurpose } from "../src/crypto";

/** Independent pre-rotation vector: never calls the current fingerprint writer. */
export async function legacyFingerprint(
  identity: FingerprintIdentity,
  purpose: FingerprintPurpose,
  value: string,
): Promise<string> {
  const encoder = new TextEncoder();
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(env.RELAY_INTERNAL_KEY),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signed = await crypto.subtle.sign(
    "HMAC",
    key,
    encoder.encode(JSON.stringify([
      "unbound-relay-fingerprint:v1",
      purpose,
      identity.accountId,
      identity.accountGeneration,
      identity.gatewayId,
      identity.gatewayGeneration,
      value,
    ])),
  );
  return [...new Uint8Array(signed)].map((byte) =>
    byte.toString(16).padStart(2, "0")
  ).join("");
}

/** Call only after rows have genuine legacy digests, or while digest tables are empty. */
export function dropFingerprintFixtureTags(sql: SqlStorage): void {
  downgradeRetainedHistoryFixture(sql);
  for (
    const table of [
      "messages",
      "user_submissions",
      "outbound_requests",
      "app_prompts",
      "app_prompt_answers",
      "app_control_actions",
      "media_actions",
      "devices",
    ]
  ) {
    if (
      sql.exec(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
        table,
      ).toArray().length === 0
    ) continue;
    const column = table === "devices"
      ? "media_ack_fingerprint_key_version"
      : "fingerprint_key_version";
    if (
      !sql.exec<{ name: string }>(`PRAGMA table_info(${table})`).toArray().some(
        (row) => row.name === column,
      )
    ) continue;
    const digest = table === "devices"
      ? "media_ack_replay_json"
      : table === "media_actions"
      ? "intent_fingerprint"
      : table === "messages" || table === "user_submissions"
      ? "content_hash"
      : table === "app_prompts"
      ? "action_fingerprint_hash"
      : "fingerprint_hash";
    if (
      sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM ${table} WHERE ${digest} IS NOT NULL AND ${column}!=0`,
      ).one().count !== 0
    ) {
      throw new Error("fixture_requires_genuine_legacy_fingerprint");
    }
    sql.exec(`ALTER TABLE ${table} DROP COLUMN ${column}`);
  }
  sql.exec("DROP TABLE IF EXISTS push_terminal_failure_state");
  sql.exec("DROP TABLE IF EXISTS push_failure_coverage");
  sql.exec("DELETE FROM _sql_schema_migrations WHERE version>=14");
}

/** Narrow pre-controls fixtures contain plain/reply user messages only. */
export async function downgradeFingerprintFixture(
  state: DurableObjectState,
): Promise<void> {
  const { decryptContent } = await import("../src/crypto");
  const { decodeStoredRichPayload } = await import(
    "../src/app-event-projector"
  );
  const { stableJson } = await import("../src/protocol");
  const sql = state.storage.sql;
  const meta = sql.exec<
    {
      account_id: string;
      account_generation: string;
      gateway_id: string;
      gateway_generation: string;
    }
  >("SELECT * FROM gateway_meta").one();
  const identity = {
    accountId: meta.account_id,
    accountGeneration: meta.account_generation,
    gatewayId: meta.gateway_id,
    gatewayGeneration: meta.gateway_generation,
  };
  for (
    const row of sql.exec<
      {
        channel_id: string;
        message_id: string;
        direction: string;
        fingerprint_key_version: number;
        aad_version: number;
        key_version: number;
        nonce: ArrayBuffer;
        ciphertext: ArrayBuffer;
        created_at: number;
        expires_at: number;
        revision: number;
      }
    >("SELECT * FROM messages WHERE fingerprint_key_version!=0").toArray()
  ) {
    if (row.direction !== "user") {
      throw new Error("fixture_requires_explicit_stock_fingerprint");
    }
    const plain = await decryptContent({
      aadVersion: row.aad_version,
      keyVersion: row.key_version,
      nonce: row.nonce,
      ciphertext: row.ciphertext,
    }, {
      ...identity,
      kind: "message",
      recordId: `${row.channel_id}:${row.message_id}`,
      direction: "app_to_hermes",
      channelId: row.channel_id,
      messageId: row.message_id,
      eventType: "message_content",
      createdAt: row.created_at,
      expiresAt: row.expires_at,
      revision: row.revision,
    }, env);
    const payload = decodeStoredRichPayload(plain);
    if ("contentKind" in payload) {
      throw new Error("fixture_requires_explicit_media_fingerprint");
    }
    const messageHash = await legacyFingerprint(
      identity,
      "message_content",
      payload.fallbackText,
    );
    const reply = payload.rich?.replyToMessageId ?? null;
    const submissionHash = reply === null
      ? messageHash
      : await legacyFingerprint(
        identity,
        "reply_submission",
        stableJson({
          type: "send_reply",
          channelId: row.channel_id,
          clientMessageId: row.message_id,
          replyToMessageId: reply,
          text: payload.fallbackText,
        }),
      );
    sql.exec(
      "UPDATE messages SET content_hash=?,fingerprint_key_version=0 WHERE channel_id=? AND message_id=?",
      messageHash,
      row.channel_id,
      row.message_id,
    );
    sql.exec(
      "UPDATE user_submissions SET content_hash=?,fingerprint_key_version=0 WHERE channel_id=? AND client_message_id=?",
      submissionHash,
      row.channel_id,
      row.message_id,
    );
  }
  dropFingerprintFixtureTags(sql);
}
