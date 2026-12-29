// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import type { EnrolledGateway } from "./helpers";

/** Pre-P10 gateways admitted ten devices without a paid grant. Retention load
 * tests must keep exercising that valid predecessor state after Free admission
 * drops to two. New-plan admission is tested through the public API instead.
 */
export async function seedLegacyDevice(gateway: EnrolledGateway, deviceId = crypto.randomUUID()) {
  const existing = await runInDurableObject(gateway.stub, (_instance, state) => state.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM devices").one().count);
  if (existing < 2) return gateway.stub.registerDevice({ ...gateway.access, deviceId });
  if (existing >= 10) throw new Error("legacy_device_fixture_limit");
  const createdAt = Date.now(), deviceGeneration = crypto.randomUUID();
  await runInDurableObject(gateway.stub, (_instance, state) => state.storage.transactionSync(() => {
    const sql = state.storage.sql;
    const columns = sql.exec<{ name: string }>("PRAGMA table_info(devices)").toArray().map(c => c.name);
    const overrides: Record<string, SqlStorageValue> = { device_id: deviceId, device_generation: deviceGeneration, created_at: createdAt,
      expires_at: createdAt + 28 * 86400000, revoked_at: null, last_ack_cursor: 0, revision: 1, push_revision: 1,
      capability_revision: 0, capability_names: "", app_socket_nonce: "", rich_app_socket_nonce: "", media_ack_replay_json: null,
      media_ack_fingerprint_key_version: 0, media_ack_replay_expires_at: 0 };
    const values: SqlStorageValue[] = [];
    const select = columns.map(name => { if (!Object.hasOwn(overrides, name)) return `"${name}"`; values.push(overrides[name]!); return "?"; });
    sql.exec(`INSERT INTO devices (${columns.map(c => `"${c}"`).join(",")}) SELECT ${select.join(",")} FROM devices LIMIT 1`, ...values);
  }));
  return { deviceId, createdAt, deviceGeneration };
}
