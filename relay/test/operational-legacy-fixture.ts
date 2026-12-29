// SPDX-License-Identifier: MIT
import { downgradeFingerprintFixture } from "./fingerprint-legacy-fixture";
import { env } from "cloudflare:test";
import { openOperationalJson, type OperationalIdentity } from "../src/crypto";

// Historical fixtures must carry independently encoded v1 bytes before removing
// their tags. This helper is test-only; the production writer has no legacy mode.
export async function downgradeOperationalFixture(state: DurableObjectState): Promise<void> {
  await state.blockConcurrencyWhile(async () => {
    await downgradeFingerprintFixture(state);
    const sql = state.storage.sql;
    const meta = sql.exec<{
      account_id: string; account_generation: string;
      gateway_id: string; gateway_generation: string; credential_revision: number;
    }>("SELECT * FROM gateway_meta").one();
    const active: OperationalIdentity = {
      purpose: "active_gateway", accountId: meta.account_id,
      accountGeneration: meta.account_generation, objectId: meta.gateway_id,
      generation: meta.gateway_generation, revision: meta.credential_revision,
    };
    const rows: Array<{ table: string; prefix: string; identity: OperationalIdentity; deviceId?: string }> = [
      { table: "gateway_meta", prefix: "credential", identity: active },
    ];
    for (const row of sql.exec<{ device_id: string; device_generation: string; token_revision: number }>(
      `SELECT p.device_id, d.device_generation, p.token_revision
       FROM device_push_registrations p JOIN devices d ON d.device_id = p.device_id`,
    ).toArray()) {
      rows.push({ table: "device_push_registrations", prefix: "token", deviceId: row.device_id,
        identity: { ...active, purpose: "device_push", objectId: `${meta.gateway_id}:${row.device_id}`,
          generation: `${meta.gateway_generation}:${row.device_generation}`, revision: row.token_revision } });
    }
    for (const { table, prefix, identity, deviceId } of rows) {
      const where = deviceId === undefined ? "" : " WHERE device_id = ?";
      const bindings = deviceId === undefined ? [] : [deviceId];
      const row = sql.exec<{ format: 1 | 2; version: number; nonce: ArrayBuffer; ciphertext: ArrayBuffer }>(
        `SELECT ${prefix}_format_version AS format, ${prefix}_key_version AS version,
         ${prefix}_nonce AS nonce, ${prefix}_ciphertext AS ciphertext FROM ${table}${where}`, ...bindings,
      ).one();
      const value = await openOperationalJson({ formatVersion: row.format, keyVersion: row.version,
        nonce: row.nonce, ciphertext: row.ciphertext }, identity, env);
      const sealed = await legacyFixture(value, identity);
      sql.exec(`UPDATE ${table} SET ${prefix}_nonce = ?, ${prefix}_ciphertext = ?${where}`,
        sealed.nonce, sealed.ciphertext, ...bindings);
    }
    for (const [table, prefix] of [["gateway_meta", "credential"], ["device_push_registrations", "token"]]) {
      sql.exec(`ALTER TABLE ${table} DROP COLUMN ${prefix}_format_version`);
      sql.exec(`ALTER TABLE ${table} DROP COLUMN ${prefix}_key_version`);
    }
  });
}

async function legacyFixture(value: unknown, identity: OperationalIdentity) {
  const encoder = new TextEncoder();
  const context = [identity.purpose, identity.accountId, identity.accountGeneration, identity.objectId, identity.generation];
  const master = await crypto.subtle.importKey("raw", encoder.encode(env.RELAY_INTERNAL_KEY), "HKDF", false, ["deriveKey"]);
  const key = await crypto.subtle.deriveKey({ name: "HKDF", hash: "SHA-256",
    salt: await crypto.subtle.digest("SHA-256", encoder.encode(JSON.stringify(["unbound-relay-operational-key:v1", ...context]))),
    info: encoder.encode(`unbound-relay-operational:${identity.purpose}:v1`),
  }, master, { name: "AES-GCM", length: 256 }, false, ["encrypt"]);
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const ciphertext = await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce, tagLength: 128,
    additionalData: encoder.encode(JSON.stringify(["unbound-relay-operational-aad:v1", ...context, identity.revision])),
  }, key, encoder.encode(JSON.stringify(value)));
  return { nonce: nonce.buffer, ciphertext };
}
