// SPDX-License-Identifier: MIT
import { enrollOnGateway as enrollGateway } from "./cloud-mode-fixture";
import { runInDurableObject } from "cloudflare:test";
import { afterEach, expect, it, vi } from "vitest";
import { connectHermes } from "./helpers";
import { paidCloudGrant } from "./cloud-grant-fixture";
import { CloudBindingPlan } from "../src/grants/cloud-plan";
import { MAX_RETAINED_BYTES, MAX_CHANNEL_RETAINED_BYTES } from "../src/retained-limits";
import { configureCloudHistoryCapacity } from "../src/grants/cloud-history";
import { CLOUD_AAD_TABLES } from "../src/grants/cloud-history-schema";
import { GATEWAY_HEALTH_SCHEMA_COLUMNS } from "../src/operation-health-protocol";
import { retainedByteExpression } from "../src/retained-history";

afterEach(() => vi.restoreAllMocks());

/** Genuine predecessor columns and meters, retaining encrypted bytes. */
function predecessor(sql: SqlStorage, kv: SyncKvStorage): void {
  const triggers = sql.exec<{name:string;sql:string}>("SELECT name,sql FROM sqlite_master WHERE type='trigger' ORDER BY rowid").toArray();
  for (const row of triggers) sql.exec(`DROP TRIGGER "${row.name}"`);
  for (const table of CLOUD_AAD_TABLES) sql.exec(`ALTER TABLE ${table} DROP COLUMN aad_expires_at`);
  for (const row of triggers) {
    if (CLOUD_AAD_TABLES.some(table => row.name === `cloud_${table}_ciphertext_update`)) continue;
    let body = row.sql;
    for (const table of CLOUD_AAD_TABLES) if (row.name.startsWith(`retained_${table}_`)) {
      const columns = GATEWAY_HEALTH_SCHEMA_COLUMNS[table];
      for (const prefix of ["NEW.","OLD."]) body = body.replaceAll(retainedByteExpression(columns,prefix),retainedByteExpression(columns.filter(column => column !== "aad_expires_at"),prefix));
    }
    sql.exec(body);
  }
  kv.delete("cloud-history-schema:v1");
}

it("upgrades genuine v19 ciphertext and meters atomically, including a refused commit", async () => {
  const gateway = await enrollGateway(), channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Migration" });
  await gateway.stub.submitUserMessage({ ...gateway.access, channelId: channel.channelId, clientMessageId: "before", text: "preserved bytes" });
  await runInDurableObject(gateway.stub, (instance,state) => {
    const sql = state.storage.sql;
    const bytes = sql.exec("SELECT bytes FROM retained_totals").one().bytes;
    const content = sql.exec("SELECT nonce,ciphertext FROM messages").toArray();
    predecessor(sql,state.storage.kv);
    const head = () => sql.exec("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version;
    expect(head()).toBe(19);
    const put = state.storage.kv.put.bind(state.storage.kv);
    const failure = vi.spyOn(state.storage.kv,"put").mockImplementation((key,value) => {
      if (key === "cloud-history-schema:v1") throw new Error("synthetic_cloud_commit_refused");
      put(key,value);
    });
    const log = vi.spyOn(console,"log").mockImplementation(() => {});
    try { expect(() => instance.testRunMigrations()).toThrow("synthetic_cloud_commit_refused"); }
    finally { failure.mockRestore(); }
    expect(JSON.stringify(log.mock.calls)).toContain("cloud_history_migration_failed");
    expect(state.storage.kv.get("cloud-history-schema:v1")).toBeUndefined();
    expect(head()).toBe(19);
    expect(sql.exec<{name:string}>("PRAGMA table_info(messages)").toArray().some(row => row.name === "aad_expires_at")).toBe(false);
    expect(sql.exec("SELECT bytes FROM retained_totals").one().bytes).toBe(bytes);
    instance.testRunMigrations();
    expect(head()).toBe(19);
    expect(state.storage.kv.get("cloud-history-schema:v1")).toBe(1);
    expect(sql.exec("SELECT nonce,ciphertext FROM messages").toArray()).toEqual(content);
    expect(sql.exec("SELECT bytes FROM retained_totals").one().bytes).toBe(bytes);
  });
  expect(await gateway.stub.testReadMessageContent({ access: gateway.access, channelId: channel.channelId, messageId: "before" })).toBe("preserved bytes");
});

it("resets authenticated-expiry metadata when retained ciphertext is edited", async () => {
  const gateway = await enrollGateway(), channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Edited archive" });
  await gateway.stub.applyCloudGrant(gateway.access, paidCloudGrant());
  const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
  try {
    hermes.send({ type: "hello", platform: "relay", botId: "" }); await hermes.next();
    hermes.send({ type: "outbound", requestId: crypto.randomUUID(), action: { op: "send", chat_id: channel.channelId, message_id: "reply", content: "original" } });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    await gateway.stub.applyCloudGrant(gateway.access, null);
    for (let i = 0; i < 8; i++) await gateway.stub.getStatus(gateway.access);
    expect(await gateway.stub.testReadMessageContent({ access: gateway.access, channelId: channel.channelId, messageId: "reply" })).toBe("original");
    expect(await gateway.stub.testEditHermesMessage({ access: gateway.access, channelId: channel.channelId, messageId: "reply", content: "updated" })).toEqual({ success: true });
    expect(await gateway.stub.testReadMessageContent({ access: gateway.access, channelId: channel.channelId, messageId: "reply" })).toBe("updated");
    await runInDurableObject(gateway.stub, (_instance,state) => expect(state.storage.sql.exec("SELECT aad_expires_at FROM messages WHERE message_id='reply'").one().aad_expires_at).toBeNull());
  } finally { hermes.close(); }
});

it("logs and refuses a damaged authenticated-expiry schema", async () => {
  const gateway = await enrollGateway(), log = vi.spyOn(console,"log").mockImplementation(() => {});
  await runInDurableObject(gateway.stub, (instance,state) => {
    state.storage.sql.exec("DROP TRIGGER cloud_messages_ciphertext_update");
    expect(() => instance.testRunMigrations()).toThrow("cloud_history_schema_invalid");
  });
  expect(JSON.stringify(log.mock.calls)).toContain("cloud_history_schema_invalid");
});

it("replaces an installed binary SQL capacity with the signed decimal ceiling without blocking archive deletion", async () => {
  const gateway = await enrollGateway();
  await runInDurableObject(gateway.stub, (_instance, state) => {
    const sql = state.storage.sql, kv = state.storage.kv, plan = new CloudBindingPlan(kv, Date.now, "on");
    plan.record(paidCloudGrant());
    sql.exec("INSERT INTO channels(channel_id,display_name,ordinal,created_at,revision) VALUES ('old-archive','test',999,1,1)");
    // Reproduce the previously installed paid trigger catalog and version pin.
    const old = sql.exec<{ name: string; sql: string }>("SELECT name,sql FROM sqlite_master WHERE type='trigger' ORDER BY rowid").toArray();
    state.storage.transactionSync(() => {
      for (const row of old) sql.exec(`DROP TRIGGER "${row.name}"`);
      for (const row of old) {
        let body = row.sql;
        if (row.name.startsWith("retained_")) for (const from of [MAX_RETAINED_BYTES - 65536, MAX_RETAINED_BYTES, MAX_CHANNEL_RETAINED_BYTES]) body = body.replace(new RegExp(`(?<![0-9])${from}(?![0-9])`, "g"), "53687091200");
        sql.exec(body);
      }
      kv.put("cloud:sql-capacity:v1", true); kv.delete("cloud:sql-capacity:v2");
      configureCloudHistoryCapacity(sql, kv, plan);
    });
    const installed = sql.exec<{ sql: string }>("SELECT sql FROM sqlite_master WHERE type='trigger' AND name GLOB 'retained_*'").toArray().map(row => row.sql).join("\n");
    expect(installed).not.toContain("53687091200");
    expect(installed).toContain("50000000000");
    sql.exec("UPDATE retained_totals SET bytes=50000000000 WHERE singleton=1");
    expect(() => sql.exec("INSERT INTO channels(channel_id,display_name,ordinal,created_at,revision) VALUES ('growth','test',1000,1,1)")).toThrow("retained_byte_quota_exceeded");
    sql.exec("UPDATE retained_totals SET bytes=53000000000 WHERE singleton=1");
    expect(sql.exec("SELECT channel_id FROM channels WHERE channel_id='old-archive'").toArray()).toHaveLength(1);
    expect(() => sql.exec("DELETE FROM channels WHERE channel_id='old-archive'")).not.toThrow();
  });
});
