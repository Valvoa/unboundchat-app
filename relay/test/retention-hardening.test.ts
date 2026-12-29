// SPDX-License-Identifier: MIT
import { setCloudMode } from "./cloud-mode-fixture";
import {
  evictDurableObject,
  runDurableObjectAlarm,
  runInDurableObject,
} from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { downgradeRetainedHistoryFixture } from "./retained-history-legacy-fixture";
import {
  ABSOLUTE_MAX_RETENTION_MS,
  CONTENT_RETENTION_MS,
} from "../src/limits";
import { connectHermes, enrollGateway } from "./helpers";

describe("logical retention without alarm timing", () => {
  it("reuses expired app and Hermes idempotency keys immediately", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Reuse",
    });
    // Explicit foreground actor for this new submission; no historical authority is adopted.
    const submittingDeviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
    const first = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "reused-app-id",
      text: "old body",
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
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
    await expect(
      gateway.stub.submitUserMessage({
        ...gateway.access,
        channelId: channel.channelId,
        clientMessageId: "reused-app-id",
        text: "new body",
      }),
    ).resolves.toMatchObject({ messageId: "reused-app-id" });

    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    await hermes.next();
    hermes.send({
      type: "outbound",
      requestId: "reused-hermes-id",
      action: { op: "get_chat_info", chat_id: channel.channelId },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE outbound_requests SET expires_at = ? WHERE request_id = ?",
        Date.now() - 1,
        "reused-hermes-id",
      );
    });
    hermes.send({
      type: "outbound",
      requestId: "reused-hermes-id",
      action: { op: "typing", chat_id: channel.channelId },
    });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    hermes.close();
  });

  it("removes backdated devices and rows on a late, repeatable alarm", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Late cleanup",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    await gateway.stub.registerPushToken({
      ...gateway.access,
      deviceId,
      provider: "fcm",
      token: "expiry-private-push-token",
    });

    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "late-cleanup",
      text: "gone logically now",
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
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
    expect(await gateway.stub.getStatus(gateway.access)).toMatchObject({
      deviceCount: 0,
      queuedMessageCount: 0,
      undeliveredEventCount: 0,
      undeliveredBytes: 0,
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      for (const table of [
        "messages",
        "inbound_queue",
        "app_events",
        "user_submissions",
        "outbound_requests",
        "push_dispatches",
        "devices",
        "event_recipients",
        "device_push_registrations",
      ]) {
        expect(
          state.storage.sql
            .exec<{ count: number }>(`SELECT COUNT(*) AS count FROM ${table}`)
            .one().count,
        ).toBe(0);
      }
    });
    await runDurableObjectAlarm(gateway.stub);
    await runDurableObjectAlarm(gateway.stub);
    expect(await gateway.stub.getStatus(gateway.access)).toMatchObject({
      undeliveredBytes: 0,
    });
  });

  it("renews an active device before its prior lease can discard fresh events", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Lease renewal",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE devices SET expires_at = ? WHERE device_id = ?",
        Date.now() + 1_000,
        deviceId,
      );
    });

    await gateway.stub.registerDevice({ ...gateway.access, deviceId });

    await new Promise((resolve) => setTimeout(resolve, 850));
    const submitted = await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "near-prior-device-expiry",
      text: "must survive the renewed device lease",
    });
    await new Promise((resolve) => setTimeout(resolve, 250));

    const page = await gateway.stub.readEvents({
      ...gateway.access,
      deviceId,
      afterCursor: 0,
      limit: 10,
    });
    expect(page.events.map((event) => event.sequence)).toContain(
      submitted.sequence,
    );
    expect(await gateway.stub.getStatus(gateway.access)).toMatchObject({
      deviceCount: 1,
      undeliveredEventCount: 1,
    });
  });

  it("keeps Free content to seven days independently of the transport lease", async () => {
    expect(CONTENT_RETENTION_MS).toBeLessThan(ABSOLUTE_MAX_RETENTION_MS);
    const gateway = await enrollGateway();
    await setCloudMode(gateway.stub, "on");
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Expiry margin",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });

    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "expiry-margin",
      text: "margin",
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      for (const table of ["messages", "inbound_queue", "app_events"]) {
        const row = state.storage.sql
          .exec<{ expires_at: number; created_at: number }>(
            `SELECT expires_at, created_at FROM ${table} LIMIT 1`,
          )
          .one();
        expect(row.expires_at - row.created_at).toBe(7 * 86400000);
        expect(row.expires_at - row.created_at).toBeLessThan(
          ABSOLUTE_MAX_RETENTION_MS,
        );
      }
      const device = state.storage.sql
        .exec<{ expires_at: number; created_at: number }>(
          "SELECT expires_at, created_at FROM devices LIMIT 1",
        )
        .one();
      expect(device.expires_at - device.created_at).toBe(CONTENT_RETENTION_MS);
    });
  });

  it("keeps the media submission binding strict on current and pre-binding media tables", async () => {
    const gateway = await enrollGateway();
    await assertMediaBindingSchema(gateway, "initial");
    await runInDurableObject(gateway.stub, (_instance, state) => {
      downgradeRetainedHistoryFixture(state.storage.sql);
      state.storage.sql.exec(
        "DROP INDEX media_actions_submission_event_sequence",
      );
      state.storage.sql.exec(
        "DROP INDEX user_submissions_event_sequence_expiry",
      );
      state.storage.sql.exec("DROP INDEX media_actions_expiry");
      state.storage.sql.exec(
        "ALTER TABLE media_actions RENAME TO media_actions_with_binding",
      );
      state.storage.sql.exec(`CREATE TABLE media_actions (
        media_action_id TEXT PRIMARY KEY,
        media_id TEXT UNIQUE,
        intent_fingerprint TEXT,
        fingerprint_key_version INTEGER NOT NULL DEFAULT 0,
        state TEXT NOT NULL CHECK (state IN ('in_progress','outcome_unknown','cleanup_pending','retryable','ready','cancel_pending','cancelled','committed')),
        aad_version INTEGER,
        key_version INTEGER,
        nonce BLOB,
        ciphertext BLOB,
        device_id TEXT NOT NULL,
        device_generation TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL,
        revision INTEGER NOT NULL,
        CHECK ((aad_version IS NULL AND key_version IS NULL AND nonce IS NULL AND ciphertext IS NULL) OR
               (aad_version IS NOT NULL AND key_version IS NOT NULL AND nonce IS NOT NULL AND ciphertext IS NOT NULL))
      )`);
      state.storage.sql.exec(
        `INSERT INTO media_actions
         (media_action_id,media_id,intent_fingerprint,state,aad_version,
          key_version,nonce,ciphertext,device_id,device_generation,
          created_at,expires_at,revision)
         VALUES ('legacy-committed',NULL,NULL,'committed',NULL,NULL,NULL,NULL,
                 'legacy-device','legacy-generation',?,?,1)`,
        Date.now(),
        Date.now() + 60_000,
      );
      state.storage.sql.exec("DROP TABLE media_actions_with_binding");
    });
    await evictDurableObject(gateway.stub);
    await gateway.stub.getStatus(gateway.access);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{
        submission_event_sequence: number | null;
      }>(
        `SELECT submission_event_sequence FROM media_actions
         WHERE media_action_id='legacy-committed'`,
      ).one().submission_event_sequence).toBeNull();
    });
    await assertMediaBindingSchema(gateway, "guarded");
  });
});

type TestGateway = Awaited<ReturnType<typeof enrollGateway>>;

async function assertMediaBindingSchema(
  gateway: TestGateway,
  prefix: string,
): Promise<void> {
  await runInDurableObject(gateway.stub, (_instance, state) => {
    const column = state.storage.sql.exec<{
      name: string;
      type: string;
    }>("PRAGMA table_info(media_actions)").toArray()
      .find((item) => item.name === "submission_event_sequence");
    expect(column).toMatchObject({
      name: "submission_event_sequence",
      type: "INTEGER",
    });
    const tableSql = state.storage.sql.exec<{ sql: string }>(
      `SELECT sql FROM sqlite_master
       WHERE type='table' AND name='media_actions'`,
    ).one().sql;
    expect(tableSql).toContain("typeof(submission_event_sequence) = 'integer'");
    expect(tableSql).toContain("submission_event_sequence > 0");
    const indexSql = state.storage.sql.exec<{ sql: string }>(
      `SELECT sql FROM sqlite_master
       WHERE type='index' AND name='media_actions_submission_event_sequence'`,
    ).one().sql;
    expect(indexSql).toContain("UNIQUE INDEX");
    expect(indexSql).toContain("WHERE submission_event_sequence IS NOT NULL");
    const submissionIndex = state.storage.sql.exec<{
      name: string;
      unique: number;
    }>("PRAGMA index_list(user_submissions)").toArray()
      .find((item) => item.name === "user_submissions_event_sequence_expiry");
    expect(submissionIndex).toMatchObject({
      name: "user_submissions_event_sequence_expiry",
      unique: 0,
    });
    expect(state.storage.sql.exec<{
      name: string;
    }>("PRAGMA index_info(user_submissions_event_sequence_expiry)").toArray()
      .map((item) => item.name)).toEqual(["event_sequence", "expires_at"]);
    const plan = state.storage.sql.exec<{ detail: string }>(
      `EXPLAIN QUERY PLAN
       SELECT COUNT(*) FROM media_actions AS action
       WHERE action.expires_at > ?
         AND NOT EXISTS (
           SELECT 1 FROM user_submissions AS submission
           WHERE submission.event_sequence = action.submission_event_sequence
             AND submission.expires_at > ?
         )`,
      Date.now(),
      Date.now(),
    ).toArray().map((item) => item.detail);
    expect(plan.some((detail) =>
      detail.includes("user_submissions_event_sequence_expiry")
    )).toBe(true);
    expect(plan.some((detail) => detail === "SCAN submission")).toBe(false);

    const firstId = `${prefix}-binding-first`;
    const secondId = `${prefix}-binding-second`;
    for (const id of [firstId, secondId]) {
      state.storage.sql.exec(
        `INSERT INTO media_actions
         (media_action_id,media_id,intent_fingerprint,state,aad_version,
          key_version,nonce,ciphertext,device_id,device_generation,
          submission_event_sequence,created_at,expires_at,revision)
         VALUES (?,NULL,NULL,'cancelled',NULL,NULL,NULL,NULL,
                 'schema-device','schema-generation',NULL,?,?,1)`,
        id,
        Date.now(),
        Date.now() + 60_000,
      );
    }
    for (const invalid of [0, -1, 1.5, "1.5", "invalid"]) {
      expect(() => state.storage.sql.exec(
        `UPDATE media_actions SET submission_event_sequence=?
         WHERE media_action_id=?`,
        invalid,
        firstId,
      )).toThrow();
    }
    state.storage.sql.exec(
      `UPDATE media_actions SET submission_event_sequence=41
       WHERE media_action_id=?`,
      firstId,
    );
    expect(() => state.storage.sql.exec(
      `UPDATE media_actions SET submission_event_sequence=41
       WHERE media_action_id=?`,
      secondId,
    )).toThrow();
  });
}
