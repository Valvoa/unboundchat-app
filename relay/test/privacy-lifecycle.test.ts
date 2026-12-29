// SPDX-License-Identifier: MIT
import { assertCleanupAlarm } from "./retention-invariant-fixture";
import { connectStockFixtureHermes } from "./stock-fixture";
import { downgradeOperationalFixture } from "./operational-legacy-fixture";
import {
  env,
  evictDurableObject,
  runDurableObjectAlarm,
  runInDurableObject,
} from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { sha256 } from "../src/crypto";
import { MAX_RETENTION_MS } from "../src/limits";
import { stableJson } from "../src/protocol";
import { connectHermes, enrollGateway, withControlledGatewayAlarms } from "./helpers";

describe("encrypted retention lifecycle", () => {
  it("creates schema v14 and upgrades the exact schema v8 predecessor", async () => {
    const gateway = await enrollGateway();
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      await downgradeOperationalFixture(state);
      // The actual pre-provider schema had only the original FCM admission row.
      state.storage.sql.exec("DELETE FROM push_provider_admission WHERE provider IN ('apns','unifiedpush')");
      expect(
        state.storage.sql
          .exec<{ version: number }>(
            "SELECT MAX(version) AS version FROM _sql_schema_migrations",
          )
          .one().version,
      ).toBe(13);
      expect(
        state.storage.sql
          .exec<{ provider: string }>(
            "SELECT provider FROM push_provider_admission",
          )
          .toArray(),
      ).toEqual([{ provider: "fcm" }]);
      for (const table of ["app_prompts", "app_prompt_answers", "app_control_actions"]) {
        state.storage.sql.exec(`DROP TABLE IF EXISTS ${table}`);
      }
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version >= 10");
      state.storage.sql.exec("DROP TABLE push_provider_admission");
      state.storage.sql.exec(
        "UPDATE _sql_schema_migrations SET version = 8 WHERE version = 9",
      );
    });

    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const fresh = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    expect(await fresh.getStatus(gateway.access)).toMatchObject({
      state: "active",
    });
    await runInDurableObject(fresh, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ version: number }>(
            "SELECT MAX(version) AS version FROM _sql_schema_migrations",
          )
          .one().version,
      ).toBe(19);
      expect(
        state.storage.sql
          .exec<{
            provider: string;
            not_before: number;
            failure_count: number;
            revision: number;
          }>("SELECT * FROM push_provider_admission ORDER BY provider")
          .toArray(),
      ).toEqual([
        { provider: "apns", not_before: 0, failure_count: 0, revision: 0 },
        { provider: "fcm", not_before: 0, failure_count: 0, revision: 0 },
        { provider: "unifiedpush", not_before: 0, failure_count: 0, revision: 0 },
      ]);
    });
  });

  it("runs the full live v3 migration before recording schema v14", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Old live gateway",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const submission = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "v3-live-message",
      text: "preserved from real v3 shape",
    });
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      await downgradeOperationalFixture(state);
      // The actual pre-provider schema had only the original FCM admission row.
      state.storage.sql.exec("DELETE FROM push_provider_admission WHERE provider IN ('apns','unifiedpush')");
      state.storage.sql.exec("DROP TABLE push_deliveries");
      state.storage.sql.exec("DROP TABLE device_push_registrations");
      for (const table of ["app_prompts", "app_prompt_answers", "app_control_actions"]) {
        state.storage.sql.exec(`DROP TABLE IF EXISTS ${table}`);
      }
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version >= 10");
      state.storage.sql.exec("DROP TABLE push_provider_admission");
      state.storage.sql.exec("ALTER TABLE devices DROP COLUMN push_revision");
      state.storage.sql.exec("ALTER TABLE devices DROP COLUMN device_generation");
      state.storage.sql.exec("ALTER TABLE event_recipients DROP COLUMN device_generation");
      state.storage.sql.exec("ALTER TABLE devices DROP COLUMN app_socket_nonce");
      state.storage.sql.exec(
        "ALTER TABLE gateway_meta DROP COLUMN hermes_socket_nonce",
      );
      for (const column of [
        "account_id",
        "account_generation",
        "operation_id",
      ]) {
        state.storage.sql.exec(
          `ALTER TABLE gateway_tombstones DROP COLUMN ${column}`,
        );
      }
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations");
      state.storage.sql.exec(
        `INSERT INTO _sql_schema_migrations (version, applied_at)
         VALUES (3, ?)`,
        Date.now(),
      );
    });

    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const fresh = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    await runInDurableObject(fresh, (_instance, state) => {
      const metaColumns = state.storage.sql
        .exec<{ name: string }>("PRAGMA table_info(gateway_meta)")
        .toArray()
        .map((column) => column.name);
      const deviceColumns = state.storage.sql
        .exec<{ name: string }>("PRAGMA table_info(devices)")
        .toArray()
        .map((column) => column.name);
      expect(metaColumns).toContain("hermes_socket_nonce");
      expect(deviceColumns).toEqual(expect.arrayContaining([
        "app_socket_nonce",
        "push_revision",
        "device_generation",
      ]));
      expect(
        state.storage.sql
          .exec<{ version: number }>(
            "SELECT MAX(version) AS version FROM _sql_schema_migrations",
          )
          .one().version,
      ).toBe(19);
      expect(
        state.storage.sql
          .exec<{
            provider: string;
            not_before: number;
            failure_count: number;
            revision: number;
          }>("SELECT * FROM push_provider_admission ORDER BY provider")
          .toArray(),
      ).toEqual([
        { provider: "apns", not_before: 0, failure_count: 0, revision: 0 },
        { provider: "fcm", not_before: 0, failure_count: 0, revision: 0 },
        { provider: "unifiedpush", not_before: 0, failure_count: 0, revision: 0 },
      ]);
      expect(deviceColumns).toEqual(expect.arrayContaining([
        "capability_revision",
        "capability_names",
        "rich_app_socket_nonce",
      ]));
    });
    expect(await fresh.getStatus(gateway.access)).toMatchObject({
      deviceCount: 1,
    });
    expect(
      await fresh.registerDevice({ ...gateway.access, deviceId }),
    ).toMatchObject({ deviceId, deviceGeneration: expect.any(String) });
    expect(
      await fresh.readEvents({
        ...gateway.access,
        deviceId,
        afterCursor: 0,
      }),
    ).toMatchObject({
      events: [{
        sequence: submission.sequence,
        content: "preserved from real v3 shape",
      }],
    });
    const hermes = await connectStockFixtureHermes(gateway);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await expect(hermes.next()).resolves.toMatchObject({ type: "descriptor" });
    hermes.close();
  });

  it("upgrades v4 in place without losing device or event state", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Migration",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const submission = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "v4-preserved-message",
      text: "preserved through v6",
    });
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      await downgradeOperationalFixture(state);
      // The actual pre-provider schema had only the original FCM admission row.
      state.storage.sql.exec("DELETE FROM push_provider_admission WHERE provider IN ('apns','unifiedpush')");
      state.storage.sql.exec("DROP TABLE push_deliveries");
      state.storage.sql.exec("DROP TABLE device_push_registrations");
      for (const table of ["app_prompts", "app_prompt_answers", "app_control_actions"]) {
        state.storage.sql.exec(`DROP TABLE IF EXISTS ${table}`);
      }
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version >= 10");
      state.storage.sql.exec("DROP TABLE push_provider_admission");
      state.storage.sql.exec("ALTER TABLE devices DROP COLUMN push_revision");
      state.storage.sql.exec("ALTER TABLE devices DROP COLUMN device_generation");
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version >= 5");
      state.storage.sql.exec(
        `INSERT OR IGNORE INTO _sql_schema_migrations (version, applied_at)
         VALUES (4, ?)`,
        Date.now(),
      );
    });

    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const fresh = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    expect(await fresh.getStatus(gateway.access)).toMatchObject({ deviceCount: 1 });
    expect(
      await fresh.readEvents({
        ...gateway.access,
        deviceId,
        afterCursor: 0,
      }),
    ).toMatchObject({
      events: [
        {
          sequence: submission.sequence,
          direction: "app_to_hermes",
          content: "preserved through v6",
        },
      ],
    });
    await runInDurableObject(fresh, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ version: number }>(
            "SELECT MAX(version) AS version FROM _sql_schema_migrations",
          )
          .one().version,
      ).toBe(19);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM sqlite_master
             WHERE type = 'table' AND name = 'device_push_registrations'`,
          )
          .one().count,
      ).toBe(1);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM sqlite_master
             WHERE type = 'table' AND name = 'push_provider_admission'`,
          )
          .one().count,
      ).toBe(1);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM sqlite_master
             WHERE type = 'table' AND name = 'push_deliveries'`,
          )
          .one().count,
      ).toBe(1);
      const device = state.storage.sql
        .exec<{ push_revision: number; device_generation: string }>(
          `SELECT push_revision, device_generation FROM devices
           WHERE device_id = ?`,
          deviceId,
        )
        .one();
      expect(device.push_revision).toBe(0);
      expect(device.device_generation).toMatch(
        /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i,
      );
    });
  });

  it("replays a partially applied v5 migration idempotently", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      await downgradeOperationalFixture(state);
      // The actual pre-provider schema had only the original FCM admission row.
      state.storage.sql.exec("DELETE FROM push_provider_admission WHERE provider IN ('apns','unifiedpush')");
      state.storage.sql.exec("DROP TABLE push_deliveries");
      state.storage.sql.exec("DROP TABLE device_push_registrations");
      for (const table of ["app_prompts", "app_prompt_answers", "app_control_actions"]) {
        state.storage.sql.exec(`DROP TABLE IF EXISTS ${table}`);
      }
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version >= 10");
      state.storage.sql.exec("DROP TABLE push_provider_admission");
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version >= 5");
      state.storage.sql.exec(
        `INSERT OR IGNORE INTO _sql_schema_migrations (version, applied_at)
         VALUES (4, ?)`,
        Date.now(),
      );
    });

    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const fresh = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    expect(await fresh.getStatus(gateway.access)).toMatchObject({ deviceCount: 1 });
    await fresh.registerPushToken({
      ...gateway.access,
      deviceId,
      provider: "fcm",
      token: "partial-migration-private-token",
    });
    await expect(
      fresh.testReadPushRegistration({ ...gateway.access, deviceId }),
    ).resolves.toMatchObject({
      provider: "fcm",
      tokenRevision: 1,
    });
  });

  it("encrypts every content copy and persists lifecycle-scoped keyed fingerprints", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Private",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
    const canary = "UNIQUE_RAW_SQL_PRIVACY_CANARY";
    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "privacy-one",
      text: canary,
    });
    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "privacy-two",
      text: canary,
    });

    const hermes = await connectStockFixtureHermes(gateway);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    await hermes.next();
    const action = {
      op: "send",
      chat_id: channel.channelId,
      content: canary,
    };
    hermes.send({
      type: "outbound",
      requestId: "privacy-action",
      action,
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "privacy-action",
      result: { success: true },
    });

    let firstContentHash = "";
    let actionFingerprint = "";
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const tables = [
        "messages",
        "inbound_queue",
        "app_events",
        "user_submissions",
        "outbound_requests",
        "push_dispatches",
      ];
      for (const table of tables) {
        const rows = state.storage.sql
          .exec<Record<string, SqlStorageValue>>(`SELECT * FROM ${table}`)
          .toArray();
        expect(JSON.stringify(rows), table).not.toContain(canary);
      }
      const copies = state.storage.sql
        .exec<{ nonce: string; ciphertext: string }>(
          `SELECT hex(nonce) AS nonce, hex(ciphertext) AS ciphertext FROM messages
           WHERE message_id IN ('privacy-one', 'privacy-two')
           UNION ALL
           SELECT hex(nonce), hex(ciphertext) FROM inbound_queue
           WHERE client_message_id IN ('privacy-one', 'privacy-two')
           UNION ALL
           SELECT hex(nonce), hex(ciphertext) FROM app_events
           WHERE message_id IN ('privacy-one', 'privacy-two')`,
        )
        .toArray();
      expect(copies).toHaveLength(6);
      expect(new Set(copies.map((copy) => copy.nonce)).size).toBe(6);
      expect(new Set(copies.map((copy) => copy.ciphertext)).size).toBe(6);
      const contentHashes = state.storage.sql
        .exec<{ content_hash: string }>(
          `SELECT content_hash FROM messages
           WHERE message_id IN ('privacy-one', 'privacy-two')
           ORDER BY message_id`,
        )
        .toArray();
      expect(contentHashes).toHaveLength(2);
      expect(new Set(contentHashes.map((row) => row.content_hash)).size).toBe(1);
      firstContentHash = contentHashes[0]?.content_hash ?? "";
      actionFingerprint = state.storage.sql
        .exec<{ fingerprint_hash: string }>(
          "SELECT fingerprint_hash FROM outbound_requests WHERE request_id = ?",
          "privacy-action",
        )
        .one().fingerprint_hash;
      expect(actionFingerprint).toMatch(/^[0-9a-f]{64}$/);
    });
    expect(actionFingerprint).not.toBe(await sha256(stableJson(action)));

    const independent = await enrollGateway();
    const independentChannel = await independent.stub.createChannel({
      ...independent.access,
      displayName: "Independent private",
    });
    const independentDeviceId = crypto.randomUUID();
    await independent.stub.registerDevice({ ...independent.access, deviceId: independentDeviceId });

    await independent.stub.submitUserMessage({
      ...independent.access,
      channelId: independentChannel.channelId,
      clientMessageId: "privacy-one",
      text: canary,
    });
    let independentContentHash = "";
    await runInDurableObject(independent.stub, (_instance, state) => {
      independentContentHash = state.storage.sql
        .exec<{ content_hash: string }>(
          "SELECT content_hash FROM messages WHERE message_id = 'privacy-one'",
        )
        .one().content_hash;
    });
    expect(independentContentHash).toMatch(/^[0-9a-f]{64}$/);
    expect(independentContentHash).not.toBe(firstContentHash);
    const page = await gateway.stub.readEvents({
      ...gateway.access,
      afterCursor: 0,
    });
    expect(page.events.map((event) => event.content)).toEqual([
      canary,
      canary,
      canary,
    ]);
    hermes.close();
  });

  it("fails closed for tampered ciphertext and a missing key version", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Private",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });

    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "tamper-message",
      text: "tamper protected",
    });
    let originalCiphertext: ArrayBuffer | undefined;
    await runInDurableObject(gateway.stub, (_instance, state) => {
      originalCiphertext = state.storage.sql
        .exec<{ ciphertext: ArrayBuffer }>(
          "SELECT ciphertext FROM app_events WHERE sequence = 1",
        )
        .one().ciphertext;
      const changed = new Uint8Array(originalCiphertext.slice(0));
      changed[0] = (changed[0] ?? 0) ^ 1;
      state.storage.sql.exec(
        "UPDATE app_events SET ciphertext = ? WHERE sequence = 1",
        changed.buffer,
      );
    });
    await expectRpcFailure(
      gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 }),
      "content_decryption_failed",
    );
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM app_events WHERE sequence = 1",
          )
          .one().count,
      ).toBe(1);
      if (originalCiphertext === undefined) throw new Error("missing_original_ciphertext");
      state.storage.sql.exec(
        "UPDATE app_events SET ciphertext = ?, key_version = 99 WHERE sequence = 1",
        originalCiphertext,
      );
    });
    await expectRpcFailure(
      gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 }),
      "missing_data_key_version",
    );
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM app_events WHERE sequence = 1",
          )
          .one().count,
      ).toBe(1);
    });
  });

  it("keeps expiry fixed across reads and eviction, then alarms every copy away", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Retention",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
    const first = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "expires-first",
      text: "first retained text",
    });
    const second = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "expires-second",
      text: "second retained text",
    });
    let expiryBefore = 0;
    let queueExpiryBefore = 0;
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const row = state.storage.sql
        .exec<{ created_at: number; expires_at: number }>(
          "SELECT created_at, expires_at FROM app_events WHERE sequence = ?",
          first.sequence,
        )
        .one();
      expect(row.expires_at - row.created_at).toBeLessThanOrEqual(MAX_RETENTION_MS);
      expiryBefore = row.expires_at;
      queueExpiryBefore = state.storage.sql
        .exec<{ expires_at: number }>(
          "SELECT expires_at FROM inbound_queue WHERE buffer_id = ?",
          first.bufferId,
        )
        .one().expires_at;
    });
    await gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 });
    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: first.messageId,
      text: "first retained text",
    });
    for (let reconnect = 0; reconnect < 2; reconnect += 1) {
      const hermes = await connectStockFixtureHermes(gateway);
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      await hermes.next();
      await hermes.next();
      hermes.close();
    }
    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const fresh = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    // Guard the restarted instance before expiry can schedule more cleanup.
    await withControlledGatewayAlarms({ ...gateway, stub: fresh }, async (alarm) => {
      await fresh.readEvents({ ...gateway.access, afterCursor: 0 });
      await runInDurableObject(fresh, (_instance, state) => {
        expect(
          state.storage.sql
            .exec<{ expires_at: number }>(
              "SELECT expires_at FROM app_events WHERE sequence = ?",
              first.sequence,
            )
            .one().expires_at,
        ).toBe(expiryBefore);
        expect(
          state.storage.sql
            .exec<{ expires_at: number }>(
              "SELECT expires_at FROM inbound_queue WHERE buffer_id = ?",
              first.bufferId,
            )
            .one().expires_at,
        ).toBe(queueExpiryBefore);
        const past = Date.now() - 1;
        for (const [table, column, value] of [
          ["messages", "message_id", first.messageId],
          ["inbound_queue", "buffer_id", first.bufferId],
          ["app_events", "sequence", first.sequence],
          ["user_submissions", "event_sequence", first.sequence],
          ["push_dispatches", "sequence", first.sequence],
        ] as const) {
          state.storage.sql.exec(
            `UPDATE ${table} SET expires_at = ? WHERE ${column} = ?`,
            past,
            value,
          );
        }
      });
      await runInDurableObject(fresh, async (_instance, state) =>
        expect(await state.storage.getAlarm()).not.toBeNull());
      await runInDurableObject(fresh, () => alarm());
      await runInDurableObject(fresh, async (_instance, state) => {
        expect(
          state.storage.sql
            .exec<{ count: number }>(
              "SELECT COUNT(*) AS count FROM app_events WHERE sequence = ?",
              first.sequence,
            )
            .one().count,
        ).toBe(0);
        expect(
          state.storage.sql
            .exec<{ count: number }>(
              "SELECT COUNT(*) AS count FROM app_events WHERE sequence = ?",
              second.sequence,
            )
            .one().count,
        ).toBe(1);
        expect(await state.storage.getAlarm()).not.toBeNull();
        const past = Date.now() - 1;
        for (const table of [
          "messages",
          "inbound_queue",
          "app_events",
          "user_submissions",
          "outbound_requests",
          "push_dispatches",
          "devices",
        ]) {
          state.storage.sql.exec(`UPDATE ${table} SET expires_at = ?`, past);
        }
      });
      await runInDurableObject(fresh, async (_instance, state) =>
        expect(await state.storage.getAlarm()).not.toBeNull());
      await runInDurableObject(fresh, () => alarm());
      await runInDurableObject(fresh, async (_instance, state) => {
        for (const table of [
          "messages",
          "inbound_queue",
          "app_events",
          "user_submissions",
          "outbound_requests",
          "push_dispatches",
          "devices",
          "event_recipients",
        ]) {
          expect(
            state.storage.sql
              .exec<{ count: number }>(`SELECT COUNT(*) AS count FROM ${table}`)
              .one().count,
            table,
          ).toBe(0);
        }
        if (await state.storage.getAlarm() !== null) await assertCleanupAlarm(_instance,state);
      });
      // SQL expiry can retire the final event before its saved pages are gone.
      // Require the cleanup to finish, then preserve the idle/no-alarm contract.
      for (let turn=0;await runInDurableObject(fresh,(_instance,state)=>state.storage.getAlarm())!==null;turn++) {
        expect(turn,"final cleanup must finish in bounded turns").toBeLessThan(10);
        await runInDurableObject(fresh,(instance,state)=>assertCleanupAlarm(instance,state));
        await runInDurableObject(fresh, () => alarm());
      }
      await runInDurableObject(fresh,async(_instance,state)=>expect(await state.storage.getAlarm()).toBeNull());
      expect(await runDurableObjectAlarm(fresh)).toBe(false);
    });
  });
});

async function expectRpcFailure(
  promise: PromiseLike<unknown>,
  message: string,
): Promise<void> {
  let caught: unknown;
  try {
    await promise;
  } catch (error) {
    caught = error;
  }
  expect(caught).toMatchObject({ message });
}

import { conversationFixture,conversationRequest,textAction } from "./conversation-fixture";
it("purges conversation titles, tombstones, bucket meters and cursor state",async () => {
  const current=await conversationFixture(),action=textAction(current.root.channelId);
  expect((await conversationRequest(current,"actions","POST",action)).status).toBe(201);
  const title="synthetic private conversation title";
  expect((await conversationRequest(current,`conversations/${action.conversationId}`,"PATCH",{
    channelId:current.root.channelId,clientActionId:crypto.randomUUID(),expectedRevision:1,title,
  })).status).toBe(200);
  expect((await conversationRequest(current,`conversations/${action.conversationId}`,"DELETE",{
    channelId:current.root.channelId,clientActionId:crypto.randomUUID(),expectedRevision:2,
  })).status).toBe(200);
  await runInDurableObject(current.gateway.stub,(_instance,state) => {
    const tombstone=state.storage.sql.exec("SELECT * FROM relay_conversations WHERE conversation_id=?",action.conversationId).one();
    expect(tombstone.title).toBeNull();expect(tombstone.connector_initial_title).toBeNull();expect(tombstone.deleted_at).not.toBeNull();
    expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM channels").one().n).toBe(1);
  });
  expect(await current.gateway.stub.purge(current.gateway.access)).toBe(true);
  await runInDurableObject(current.gateway.stub,(_instance,state) => {
    for(const table of ["relay_conversations","conversation_bucket_usage","conversation_dispatch_cursors","channels","messages","app_events","app_control_actions"])
      expect(state.storage.sql.exec(`SELECT COUNT(*) AS n FROM ${table}`).one().n,table).toBe(0);
    expect(state.storage.kv.get("conversation-topology:v3")).toBeUndefined();
    expect([...state.storage.kv.list({prefix:"conversation-counts-incomplete:v3:"})].length).toBe(0);
  });
});
