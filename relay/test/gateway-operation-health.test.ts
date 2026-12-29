// SPDX-License-Identifier: MIT
import {MAX_RETAINED_BYTES,MAX_RETAINED_EVENTS,MAX_RETAINED_RECEIPTS} from "../src/retained-history";
import {
  env,
  runDurableObjectAlarm,
  runInDurableObject,
} from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { GatewayRelay } from "../src/gateway-relay";
import type { FcmWakeSender } from "../src/fcm";
import {
  MAX_APP_EVENTS,
  MAX_CHANNELS_PER_GATEWAY,
  MAX_DEVICE_RECORDS_PER_GATEWAY,
  MAX_DEVICES_PER_GATEWAY,
  MAX_INBOUND_QUEUE,
  MAX_OUTBOUND_REQUESTS,
  MAX_REFERENCED_MEDIA_BYTES,
  MAX_REFERENCED_MEDIA_OBJECTS,
  MAX_UNDELIVERED_BYTES,
  MAX_UNREFERENCED_MEDIA_BYTES,
  MAX_UNREFERENCED_MEDIA_OBJECTS,
  MAX_USER_SUBMISSIONS,
} from "../src/limits";
import type { OperationIdentity } from "../src/operation-control";
import type {
  GatewayHealthEvidenceV1,
  GatewayQuotaHealth,
  GatewayQuotaMetric,
  OperationHealthEnvelope,
} from "../src/operation-health";
import {
  OPERATION_HEALTH_MAX_CLOSED_MEDIA_CHAINS,
  OPERATION_HEALTH_MAX_MEDIA_WRITES_PER_CHAIN,
} from "../src/operation-health";
import { enrollGateway, qualifyMediaGateway } from "./helpers";

type Enrolled = Awaited<ReturnType<typeof enrollGateway>>;

const quotaLimits = {
  retained_events:MAX_RETAINED_EVENTS,
  retained_receipts:MAX_RETAINED_RECEIPTS,
  retained_bytes:MAX_RETAINED_BYTES,
  inbound_queue_rows: MAX_INBOUND_QUEUE,
  logical_user_actions: MAX_RETAINED_RECEIPTS,
  app_event_slots: MAX_APP_EVENTS,
  undelivered_bytes: MAX_UNDELIVERED_BYTES,
  unreferenced_media_objects: MAX_UNREFERENCED_MEDIA_OBJECTS,
  unreferenced_media_bytes: MAX_UNREFERENCED_MEDIA_BYTES,
  referenced_media_objects: MAX_REFERENCED_MEDIA_OBJECTS,
  referenced_media_bytes: MAX_REFERENCED_MEDIA_BYTES,
  outbound_requests: MAX_RETAINED_RECEIPTS,
  channels: MAX_CHANNELS_PER_GATEWAY,
  device_records: MAX_DEVICE_RECORDS_PER_GATEWAY,
  active_devices: MAX_DEVICES_PER_GATEWAY,
} as const;

function identity(
  gateway: Enrolled,
): Extract<OperationIdentity, { gatewayId: string }> & { kind: "gateway" } {
  return { kind: "gateway", ...gateway.access };
}

function isolatedEnv(noChild: ReturnType<typeof vi.fn>): Env {
  const namespace = env.GATEWAY_RELAY;
  return {
    ...env,
    RELAY_OPERATIONS_MODE: "quarantine",
    GATEWAY_RELAY: {
      idFromName: namespace.idFromName.bind(namespace),
      getByName: noChild,
      get: noChild,
    },
    RELAY_ACCOUNT: { getByName: noChild, get: noChild },
    GATEWAY_DIRECTORY: { getByName: noChild, get: noChild },
    ENROLLMENT_TOKEN: { getByName: noChild, get: noChild },
    ABUSE_GUARD: { getByName: noChild, get: noChild },
  } as unknown as Env;
}

async function observe(
  gateway: Enrolled,
  requested: OperationIdentity = identity(gateway),
) {
  return runInDurableObject(gateway.stub, async (_instance, state) => {
    const noChild = vi.fn(() => {
      throw new Error("unexpected_child_call");
    });
    const observer = new GatewayRelay(state, isolatedEnv(noChild));
    const fcm = vi.fn();
    const r2 = {
      head: vi.fn(),
      get: vi.fn(),
      put: vi.fn(),
      delete: vi.fn(),
      list: vi.fn(),
      createMultipartUpload: vi.fn(),
      resumeMultipartUpload: vi.fn(),
    } as unknown as R2Bucket;
    observer.testSetFcmSender({ send: fcm });
    observer.testSetMediaBucket(r2);
    const beforeChanges = state.storage.sql.exec<{ n: number }>(
      "SELECT total_changes() AS n",
    ).one().n;
    const beforeKv = structuredClone([...state.storage.kv.list({ limit: 512 })]);
    const beforeAlarm = await state.storage.getAlarm();
    const setAlarm = vi.spyOn(state.storage, "setAlarm");
    const deleteAlarm = vi.spyOn(state.storage, "deleteAlarm");
    const result = await observer.inspectOperationHealth(requested);
    expect(state.storage.sql.exec<{ n: number }>("SELECT total_changes() AS n")
      .one().n).toBe(beforeChanges);
    expect([...state.storage.kv.list({ limit: 512 })]).toEqual(beforeKv);
    expect(await state.storage.getAlarm()).toBe(beforeAlarm);
    expect(setAlarm).not.toHaveBeenCalled();
    expect(deleteAlarm).not.toHaveBeenCalled();
    expect(fcm).not.toHaveBeenCalled();
    for (const call of Object.values(r2) as ReturnType<typeof vi.fn>[]) {
      expect(call).not.toHaveBeenCalled();
    }
    expect(noChild).not.toHaveBeenCalled();
    setAlarm.mockRestore();
    deleteAlarm.mockRestore();
    return result;
  });
}

function quotaMap(result: Awaited<ReturnType<typeof observe>>) {
  if (result.evidence === null) throw new Error("expected_known_health");
  return Object.fromEntries(result.evidence.quotas.map((entry) => [
    entry.metric,
    entry,
  ])) as Record<GatewayQuotaMetric, GatewayQuotaHealth>;
}

function expectOnlyMediaQuotasUnknown(
  quotas: Record<GatewayQuotaMetric, GatewayQuotaHealth>,
): void {
  for (const value of Object.values(quotas)) {
    expect(value).toMatchObject(value.metric.includes("_media_")
      ? { state: "UNKNOWN", used: null }
      : { state: "KNOWN" });
  }
}

function insertQuotaExpiryFixture(
  sql: SqlStorage,
  source: "devices" | "user_submissions" | "app_prompt_answers" |
    "app_control_actions" | "media_actions",
  expiresAt: number | string,
): void {
  const suffix = crypto.randomUUID();
  if (source === "devices") {
    sql.exec(
      `INSERT INTO devices
       (device_id,created_at,expires_at,revoked_at,last_ack_cursor,revision)
       VALUES (?,0,?,NULL,0,1)`,
      `health-expiry-${suffix}`,
      expiresAt,
    );
  } else if (source === "user_submissions") {
    sql.exec(
      `INSERT INTO user_submissions
       (channel_id,client_message_id,content_hash,buffer_id,event_id,
        event_sequence,expires_at)
       VALUES ('private',?,'hash',?,?,1,?)`,
      `health-expiry-${suffix}`,
      `buffer-${suffix}`,
      `event-${suffix}`,
      expiresAt,
    );
  } else if (source === "app_prompt_answers") {
    sql.exec(
      `INSERT INTO app_prompt_answers
       (answer_id,prompt_id,channel_id,prompt_message_id,option_id,
        fingerprint_hash,device_id,device_generation,capability_revision,
        control_message_id,buffer_id,delivery_connection_nonces_json,
        acked_connection_nonce,state,result_json,created_at,expires_at,revision)
       VALUES (?,?,'private','private','private','hash','private','private',1,
               ?,?,'[]',NULL,'submitted','{}',0,?,1)`,
      `answer-${suffix}`,
      `prompt-${suffix}`,
      `control-${suffix}`,
      `buffer-${suffix}`,
      expiresAt,
    );
  } else if (source === "app_control_actions") {
    sql.exec(
      `INSERT INTO app_control_actions
       (client_action_id,fingerprint_hash,channel_id,device_id,
        device_generation,capability_revision,control_message_id,
        hermes_connection_nonce,state,result_json,created_at,expires_at)
       VALUES (?,'hash','private','private','private',1,?,'private','reserved',
               NULL,0,?)`,
      `action-${suffix}`,
      `control-${suffix}`,
      expiresAt,
    );
  } else {
    sql.exec(
      `INSERT INTO media_actions
       (media_action_id,media_id,intent_fingerprint,state,aad_version,
        key_version,nonce,ciphertext,device_id,device_generation,
        submission_event_sequence,created_at,expires_at,revision)
       VALUES (?,NULL,NULL,'cancelled',NULL,NULL,NULL,NULL,'private','private',
               NULL,0,?,1)`,
      `media-action-${suffix}`,
      expiresAt,
    );
  }
}

describe("gateway private operation health", () => {
  it("returns the closed envelope and raw scheduled alarm without exposing content", async () => {
    const gateway = await enrollGateway();
    const sentinel = "PRIVATE-PAYLOAD-SENTINEL";
    const scheduledAt = Date.now() + 60_000;
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      state.storage.sql.exec(
        `INSERT INTO outbound_requests
         (request_id,channel_id,fingerprint_hash,result_json,expires_at)
         VALUES ('health-privacy',NULL,'hash',?,?)`,
        sentinel,
        Date.now() + 60_000,
      );
      await state.storage.setAlarm(scheduledAt);
    });
    const result = await observe(gateway);
    expect(Object.keys(result)).toEqual([
      "version", "objectKind", "state", "identity", "schemaVersion",
      "schemaStatus", "sourceObservationAt", "evidence",
      "inventoryQualified", "providerProof",
    ]);
    expect(result).toMatchObject({
      version: 1,
      objectKind: "gateway",
      state: "KNOWN",
      identity: identity(gateway),
      schemaVersion: 19,
      schemaStatus: "SUPPORTED",
      inventoryQualified: false,
      providerProof: false,
    });
    expect(result.evidence?.alarm).toMatchObject({
      coverage: "INCOMPLETE",
      reason: "alarm_evidence_missing",
    });
    expect(result.evidence?.alarm.storedAt).toBe(scheduledAt);
    expect(result.evidence?.alarm.readAt).toBeLessThanOrEqual(
      result.sourceObservationAt,
    );
    expect(result.evidence?.push.failureEvidence).toEqual({
      coverage: "COMPLETE",
      reason: null,
      failedRows: 0,
      lastFailureAt: null,
    });
    expect(result.evidence?.quotas.map((item) => item.metric)).toEqual(
      Object.keys(quotaLimits),
    );
    expect(result.evidence?.quotas.map((item) => item.limit)).toEqual(
      Object.values(quotaLimits),
    );
    expect(new TextEncoder().encode(JSON.stringify(result)).byteLength)
      .toBeLessThanOrEqual(16 * 1024);
    expect(JSON.stringify(result)).not.toContain(sentinel);
  });

  it("reports a fresh gateway with an acknowledged plan as complete and healthy", async () => {
    const gateway = await enrollGateway();
    const empty = await observe(gateway);
    expect(empty.evidence?.alarm).toMatchObject({
      version: 2, storedAt: null, coverage: "COMPLETE", reason: null, state: "HEALTHY",
    });
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: crypto.randomUUID() });
    await runInDurableObject(gateway.stub, async (instance) => {
      await Reflect.get(instance, "reconcileAlarm").call(instance);
    });
    const result = await observe(gateway);
    expect(result).toMatchObject({ state: "KNOWN", schemaVersion: 19 });
    const alarm = result.evidence?.alarm;
    if (alarm === undefined || !("projection" in alarm) || alarm.projection === null) {
      throw new Error("missing_alarm_projection");
    }
    expect(alarm).toMatchObject({ version: 2, coverage: "COMPLETE", reason: null, state: "HEALTHY" });
    expect(alarm.projection).toMatchObject({
      coverage: "COMPLETE", application: "APPLIED", uncertainty: "NONE", failure: null, running: null,
    });
    expect(alarm.projection.pendingRows).toBeGreaterThan(0);
    expect(alarm.storedAt).toBe(alarm.projection.physicalDueAt);
    expect(alarm.projection.appliedRevision).toBe(alarm.projection.revision);
    expect(JSON.stringify(alarm)).not.toContain(gateway.access.gatewayId);
  });

  it("keeps a lost physical alarm behind a nonempty plan unknown, not healthy", async () => {
    const gateway = await enrollGateway();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId: crypto.randomUUID() });
    await runInDurableObject(gateway.stub, async (instance, state) => {
      await Reflect.get(instance, "reconcileAlarm").call(instance);
      expect(await state.storage.getAlarm()).not.toBeNull();
      await state.storage.deleteAlarm();
    });
    const result = await observe(gateway);
    expect(result).toMatchObject({ state: "KNOWN" });
    expect(result.evidence?.alarm).toMatchObject({
      storedAt: null,
      version: 2,
      coverage: "INCOMPLETE",
      reason: "alarm_evidence_missing",
      state: "UNKNOWN",
    });
    const alarm = result.evidence?.alarm;
    if (alarm === undefined || !("projection" in alarm) || alarm.projection === null) {
      throw new Error("missing_alarm_projection");
    }
    expect(alarm.projection.pendingRows).toBeGreaterThan(0);
    expect(alarm.projection.application).toBe("APPLIED");
    expect(result.evidence).not.toHaveProperty("expectedAt");
  });

  it("reports an actual in-flight null alarm only as unavailable raw evidence", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    await gateway.stub.registerPushToken({
      ...gateway.access,
      deviceId,
      provider: "fcm",
      token: "health-private-token-1234567890",
    });
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Private health fixture",
    });
    let enter = () => {};
    let release = () => {};
    const entered = new Promise<void>((resolve) => {
      enter = resolve;
    });
    const held = new Promise<void>((resolve) => {
      release = resolve;
    });
    const captured: {
      observation: OperationHealthEnvelope<GatewayHealthEvidenceV1> | null;
    } = { observation: null };
    let send = vi.fn<FcmWakeSender["send"]>();
    await runInDurableObject(gateway.stub, (instance) => {
      send = vi.fn(async () => {
        captured.observation = await instance.inspectOperationHealth(
          identity(gateway),
        );
        enter();
        await held;
        throw new Error("synthetic_inflight_unknown");
      });
      instance.testSetFcmSender({ send });
    });
    await runInDurableObject(gateway.stub, async (instance, state) => {
      // Health observes an incoming wake, after its debounce window.
      expect(await Reflect.apply(Reflect.get(instance, "handleOutbound"), instance, ["health-inflight", {
        op: "send", chat_id: channel.channelId, content: "private",
      }])).toMatchObject({ success: true });
      state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0");
    });
    const alarm = runDurableObjectAlarm(gateway.stub);
    try {
      await entered;
      expect(send).toHaveBeenCalledTimes(1);
      const result = captured.observation;
      if (result === null) throw new Error("missing_inflight_observation");
      expect(result).toMatchObject({ state: "KNOWN" });
      expect(result.evidence?.alarm).toMatchObject({
        storedAt: null,
        coverage: "INCOMPLETE",
        reason: "alarm_evidence_missing",
      });
      expect(send).toHaveBeenCalledTimes(1);
    } finally {
      release();
      await alarm;
    }
  });

  it("reports push aggregates from exact event joins and provider admission", async () => {
    const gateway = await enrollGateway();
    const now = Date.now();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      for (const [sequence, attempt, leased, created] of [
        [101, 2, false, now - 3_000],
        [102, 5, true, now - 7_000],
        [103, 1, false, now - 1_000],
      ] as const) {
        state.storage.sql.exec(
          `INSERT INTO app_events
           (sequence,event_id,created_at,event_type,channel_id,message_id,
            direction,aad_version,key_version,nonce,ciphertext,expires_at,
            snapshot_count,revision)
           VALUES (?, ?, ?, 'message_created', 'private-channel', ?,
                   'hermes_to_app',1,1,zeroblob(12),zeroblob(16),?,0,1)`,
          sequence,
          `private-event-${sequence}`,
          created,
          `private-message-${sequence}`,
          now + 60_000,
        );
        state.storage.sql.exec(
          `INSERT INTO push_deliveries
           (event_sequence,device_id,attempt_count,next_attempt_at,expires_at,
            target_revision,lease_id,lease_until)
           VALUES (?,?,?,?,?,1,?,?)`,
          sequence,
          `private-device-${sequence}`,
          attempt,
          now,
          now + 60_000,
          leased ? crypto.randomUUID() : null,
          leased ? now + 10_000 : 0,
        );
      }
      state.storage.sql.exec(
        `UPDATE push_provider_admission
         SET failure_count=3,not_before=? WHERE provider='fcm'`,
        now + 30_000,
      );
    });
    const result = await observe(gateway);
    expect(result.evidence?.push).toEqual({
      pendingCount: 3,
      attemptSum: 8,
      attemptMax: 5,
      oldestEventCreatedAt: now - 7_000,
      leaseCount: 1,
      admissionFailureCount: 3,
      admissionNotBefore: now + 30_000,
      failureEvidence: {
        coverage: "COMPLETE",
        reason: null,
        failedRows: 0,
        lastFailureAt: null,
      },
    });
  });

  it("projects active failure metadata while preserving incomplete legacy coverage", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    const device = await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId,
    });
    let failedAt = 0;
    await runInDurableObject(gateway.stub, (_instance, state) => {
      failedAt = Math.max(
        Date.now(),
        state.storage.sql.exec<{ coverage_started_at: number }>(
          "SELECT coverage_started_at FROM push_failure_coverage WHERE singleton=1",
        ).one().coverage_started_at,
      );
      state.storage.sql.exec(
        `UPDATE push_failure_coverage SET history_complete=0,qualified_at=NULL,
             qualification_ref_sha256=NULL WHERE singleton=1`,
      );
      state.storage.sql.exec(
        "INSERT INTO push_terminal_failure_state VALUES (?,?,7,4,?,NULL,NULL)",
        deviceId,
        device.deviceGeneration,
        failedAt,
      );
    });
    expect((await observe(gateway)).evidence?.push.failureEvidence).toEqual({
      coverage: "INCOMPLETE",
      reason: "push_failure_evidence_unavailable",
      failedRows: 4,
      lastFailureAt: failedAt,
    });
  });

  it.each(["missing", "malformed", "wrong_marker"] as const)(
    "fails closed for %s push-failure evidence schema",
    async (kind) => {
      const gateway = await enrollGateway();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        if (kind === "missing") {
          state.storage.sql.exec("DROP TABLE push_failure_coverage");
        } else if (kind === "malformed") {
          state.storage.sql.exec("PRAGMA ignore_check_constraints=ON");
          state.storage.sql.exec(
            `UPDATE push_failure_coverage SET history_complete=1,
                 qualified_at=0,qualification_ref_sha256='invalid'`,
          );
        } else {
          state.storage.sql.exec(
            `UPDATE push_failure_coverage
                SET qualification_ref_sha256=? WHERE singleton=1`,
            "0".repeat(64),
          );
        }
      });
      expect(await observe(gateway)).toMatchObject({
        state: "UNKNOWN",
        evidence: null,
      });
    },
  );

  it("rejects more than one push-failure coverage row", async () => {
    const gateway = await enrollGateway();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec("PRAGMA ignore_check_constraints=ON");
      state.storage.sql.exec(
        `INSERT INTO push_failure_coverage
         SELECT 2,coverage_started_at,history_complete,qualified_at,
                qualification_ref_sha256
           FROM push_failure_coverage WHERE singleton=1`,
      );
    });
    expect(await observe(gateway)).toMatchObject({
      state: "UNKNOWN",
      evidence: null,
    });
  });

  it("rejects a sole push-failure coverage row with the wrong singleton", async () => {
    const gateway = await enrollGateway();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec("PRAGMA ignore_check_constraints=ON");
      state.storage.sql.exec(
        "UPDATE push_failure_coverage SET singleton=2 WHERE singleton=1",
      );
    });
    expect(await observe(gateway)).toMatchObject({
      state: "UNKNOWN",
      evidence: null,
    });
  });

  it("rejects failure rows predating the authenticated coverage window", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    const device = await gateway.stub.registerDevice({
      ...gateway.access,
      deviceId,
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const started = state.storage.sql.exec<{ coverage_started_at: number }>(
        "SELECT coverage_started_at FROM push_failure_coverage WHERE singleton=1",
      ).one().coverage_started_at;
      state.storage.sql.exec(
        "INSERT INTO push_terminal_failure_state VALUES (?,?,1,1,?,NULL,NULL)",
        deviceId,
        device.deviceGeneration,
        Math.max(0, started - 1),
      );
    });
    expect(await observe(gateway)).toMatchObject({
      state: "UNKNOWN",
      evidence: null,
    });
  });

  it.each(["orphan", "negative_attempt", "future_event"] as const)(
    "fails closed for malformed push evidence: %s",
    async (kind) => {
      const gateway = await enrollGateway();
      const now = Date.now();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        if (kind !== "orphan") {
          state.storage.sql.exec(
            `INSERT INTO app_events
             (sequence,event_id,created_at,event_type,channel_id,message_id,
              direction,aad_version,key_version,nonce,ciphertext,expires_at,
              snapshot_count,revision)
             VALUES (201,'malformed-event',?,'message_created','private',
                     'private','hermes_to_app',1,1,zeroblob(12),zeroblob(16),?,0,1)`,
            kind === "future_event" ? now + 60_000 : now,
            now + 120_000,
          );
        }
        state.storage.sql.exec(
          `INSERT INTO push_deliveries
           (event_sequence,device_id,attempt_count,next_attempt_at,expires_at,
            target_revision,lease_id,lease_until)
           VALUES (201,'private-device',?,?,?,1,NULL,0)`,
          kind === "negative_attempt" ? -1 : 0,
          now,
          now + 120_000,
        );
      });
      expect(await observe(gateway)).toMatchObject({
        state: "UNKNOWN",
        evidence: null,
      });
    },
  );

  it.each([
    ["future", Date.now() + 60_000],
    ["unsafe", Number.MAX_SAFE_INTEGER + 1],
  ] as const)(
    "fails closed when a later push timestamp is %s",
    async (_kind, invalidCreatedAt) => {
      const gateway = await enrollGateway();
      const now = Date.now();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        for (const [sequence, createdAt] of [
          [211, now - 1_000],
          [212, invalidCreatedAt],
        ] as const) {
          state.storage.sql.exec(
            `INSERT INTO app_events
             (sequence,event_id,created_at,event_type,channel_id,message_id,
              direction,aad_version,key_version,nonce,ciphertext,expires_at,
              snapshot_count,revision)
             VALUES (?, ?, ?, 'message_created','private','private',
                     'hermes_to_app',1,1,zeroblob(12),zeroblob(16),?,0,1)`,
            sequence,
            `mixed-push-${sequence}`,
            createdAt,
            now + 120_000,
          );
          state.storage.sql.exec(
            `INSERT INTO push_deliveries
             (event_sequence,device_id,attempt_count,next_attempt_at,expires_at,
              target_revision,lease_id,lease_until)
             VALUES (?, ?, 0, ?, ?, 1, NULL, 0)`,
            sequence,
            `mixed-device-${sequence}`,
            now,
            now + 120_000,
          );
        }
      });
      expect(await observe(gateway)).toMatchObject({
        state: "UNKNOWN",
        evidence: null,
      });
    },
  );

  it("counts every unresolved media-writer predicate and its oldest time", async () => {
    const gateway = await enrollGateway();
    const now = Date.now();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      for (const [index, writerState, mayExist, created] of [
        [1, "IN_PROGRESS", 0, now - 4_000],
        [2, "WRITE_UNKNOWN", 0, now - 3_000],
        [3, "SETTLED", 1, now - 2_000],
        [4, "PREPARED", 0, now - 1_000],
      ] as const) {
        state.storage.sql.exec(
          `INSERT INTO media_objects
           (media_id,media_action_id,r2_key,state,direction,plaintext_size,
            encoded_size,physical_attempt_id,envelope_key_version,r2_etag,
            created_at,expires_at,revision)
           VALUES (?,?,?,'PREPARING','app_to_hermes',1,1,?,1,NULL,?,?,1)`,
          `media-${index}`,
          `action-${index}`,
          `private-key-${index}`,
          `attempt-${index}`,
          created,
          now + 60_000,
        );
        state.storage.sql.exec(
          `INSERT INTO media_object_writes
           (write_id,media_id,r2_key,write_kind,state,condition_etag,
            result_etag,result_size,writer_may_exist,qualification_id,
            lifecycle_revision,object_revision,created_at,settled_at)
           VALUES (?,?,?,'PAYLOAD',?,NULL,NULL,NULL,?,'private',1,1,?,NULL)`,
          `write-${index}`,
          `media-${index}`,
          `private-key-${index}`,
          writerState,
          mayExist,
          created,
        );
      }
    });
    const result = await observe(gateway);
    expect(result.evidence?.mediaWriters).toEqual({
      unresolvedCount: 3,
      oldestCreatedAt: now - 4_000,
    });
  });

  it.each([
    ["future", Date.now() + 60_000],
    ["unsafe", Number.MAX_SAFE_INTEGER + 1],
  ] as const)(
    "fails closed when a later unresolved media-writer timestamp is %s",
    async (_kind, invalidCreatedAt) => {
      const gateway = await enrollGateway();
      const now = Date.now();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        for (const [index, createdAt] of [
          [1, now - 1_000],
          [2, invalidCreatedAt],
        ] as const) {
          state.storage.sql.exec(
            `INSERT INTO media_objects
             (media_id,media_action_id,r2_key,state,direction,plaintext_size,
              encoded_size,physical_attempt_id,envelope_key_version,r2_etag,
              created_at,expires_at,revision)
             VALUES (?,?,?,'PREPARING','app_to_hermes',1,1,?,1,NULL,?,?,1)`,
            `mixed-media-${index}`,
            `mixed-action-${index}`,
            `mixed-key-${index}`,
            `mixed-attempt-${index}`,
            now,
            now + 60_000,
          );
          state.storage.sql.exec(
            `INSERT INTO media_object_writes
             (write_id,media_id,r2_key,write_kind,state,condition_etag,
              result_etag,result_size,writer_may_exist,qualification_id,
              lifecycle_revision,object_revision,created_at,settled_at)
             VALUES (?,?,?,'PAYLOAD','IN_PROGRESS',NULL,NULL,NULL,0,'private',
                     1,1,?,NULL)`,
            `mixed-write-${index}`,
            `mixed-media-${index}`,
            `mixed-key-${index}`,
            createdAt,
          );
        }
      });
      expect(await observe(gateway)).toMatchObject({
        state: "UNKNOWN",
        evidence: null,
      });
    },
  );

  it("isolates orphan inventory uncertainty to the four media quotas", async () => {
    const gateway = await enrollGateway();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `INSERT INTO media_object_writes
         (write_id,media_id,r2_key,write_kind,state,condition_etag,result_etag,
          result_size,writer_may_exist,qualification_id,lifecycle_revision,
          object_revision,created_at,settled_at)
         VALUES ('orphan','missing','private-orphan','PAYLOAD','PREPARED',NULL,
                 NULL,NULL,0,'private',1,1,?,NULL)`,
        Date.now(),
      );
    });
    const quotas = quotaMap(await observe(gateway));
    expectOnlyMediaQuotasUnknown(quotas);
  });

  it.each([
    ["negative", 100, -99],
    ["fractional", 1.5, 0.5],
  ] as const)(
    "isolates %s per-row media sizes even when their sum is sane",
    async (_kind, firstSize, secondSize) => {
      const gateway = await enrollGateway();
      const now = Date.now();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        for (const [index, plaintextSize] of [
          [1, firstSize],
          [2, secondSize],
        ] as const) {
          state.storage.sql.exec(
            `INSERT INTO media_objects
             (media_id,media_action_id,r2_key,state,direction,plaintext_size,
              encoded_size,physical_attempt_id,envelope_key_version,r2_etag,
              created_at,expires_at,revision)
             VALUES (?,?,?,'READY_REFERENCED','app_to_hermes',?,1,?,1,'etag',
                     ?,?,1)`,
            `invalid-size-media-${index}`,
            `invalid-size-action-${index}`,
            `invalid-size-key-${index}`,
            plaintextSize,
            `invalid-size-attempt-${index}`,
            now,
            now + 60_000,
          );
        }
      });
      expectOnlyMediaQuotasUnknown(quotaMap(await observe(gateway)));
    },
  );

  it.each([
    ["closed chains", OPERATION_HEALTH_MAX_CLOSED_MEDIA_CHAINS, true],
    ["closed chains", OPERATION_HEALTH_MAX_CLOSED_MEDIA_CHAINS + 1, false],
  ] as const)(
    "bounds %s at %i rows (known=%s)",
    async (_kind, chainCount, expectedKnown) => {
      const gateway = await enrollGateway();
      await qualifyMediaGateway(gateway);
      const now = Date.now();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        state.storage.sql.exec(
          `WITH RECURSIVE numbers(value) AS (
             SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<?
           ) INSERT INTO media_objects
             (media_id,media_action_id,r2_key,state,direction,plaintext_size,
              encoded_size,physical_attempt_id,envelope_key_version,r2_etag,
              created_at,expires_at,revision)
           SELECT 'closed-media-' || value,'closed-action-' || value,
             'closed-key-' || value,'FENCED','app_to_hermes',1,1,
             'closed-attempt-' || value,1,NULL,?,?,1 FROM numbers`,
          chainCount,
          now,
          now + 60_000,
        );
        state.storage.sql.exec(
          `WITH RECURSIVE numbers(value) AS (
             SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<?
           ) INSERT INTO media_object_writes
             (write_id,media_id,r2_key,write_kind,state,condition_etag,
              result_etag,result_size,writer_may_exist,qualification_id,
              lifecycle_revision,object_revision,created_at,settled_at)
           SELECT 'closed-write-' || value,'closed-media-' || value,
             'closed-key-' || value,'DELETE','SETTLED',NULL,NULL,NULL,0,
             'synthetic-workerd-r2-v1',1,1,?,? FROM numbers`,
          chainCount,
          now,
          now,
        );
      });
      const quotas = quotaMap(await observe(gateway));
      if (expectedKnown) {
        for (const value of Object.values(quotas)) {
          expect(value.state).toBe("KNOWN");
        }
      } else {
        expectOnlyMediaQuotasUnknown(quotas);
      }
    },
  );

  it.each([
    [OPERATION_HEALTH_MAX_MEDIA_WRITES_PER_CHAIN, true],
    [OPERATION_HEALTH_MAX_MEDIA_WRITES_PER_CHAIN + 1, false],
  ] as const)(
    "bounds a per-chain media journal at %i rows (known=%s)",
    async (journalRows, expectedKnown) => {
      const gateway = await enrollGateway();
      await qualifyMediaGateway(gateway);
      const now = Date.now();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        state.storage.sql.exec(
          `INSERT INTO media_objects
           (media_id,media_action_id,r2_key,state,direction,plaintext_size,
            encoded_size,physical_attempt_id,envelope_key_version,r2_etag,
            created_at,expires_at,revision)
           VALUES ('journal-media','journal-action','journal-key','FENCED',
                   'app_to_hermes',1,1,'journal-attempt',1,NULL,?,?,1)`,
          now,
          now + 60_000,
        );
        state.storage.sql.exec(
          `WITH RECURSIVE numbers(value) AS (
             SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<?
           ) INSERT INTO media_object_writes
             (write_id,media_id,r2_key,write_kind,state,condition_etag,
              result_etag,result_size,writer_may_exist,qualification_id,
              lifecycle_revision,object_revision,created_at,settled_at)
           SELECT 'journal-write-' || value,'journal-media','journal-key',
             CASE WHEN value=1 THEN 'DELETE' ELSE 'HEAD' END,
             CASE WHEN value=1 THEN 'SETTLED' ELSE 'PREPARED' END,
             NULL,NULL,NULL,0,'synthetic-workerd-r2-v1',1,1,?,
             CASE WHEN value=1 THEN ? ELSE NULL END FROM numbers`,
          journalRows,
          now,
          now,
        );
      });
      const quotas = quotaMap(await observe(gateway));
      if (expectedKnown) {
        for (const value of Object.values(quotas)) {
          expect(value.state).toBe("KNOWN");
        }
      } else {
        expectOnlyMediaQuotasUnknown(quotas);
      }
    },
  );

  it.each([0, 1] as const)(
    "reports both device caps at limit minus %i",
    async (below) => {
      const gateway = await enrollGateway();
      const now = Date.now();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const total = MAX_DEVICE_RECORDS_PER_GATEWAY - below;
        const active = MAX_DEVICES_PER_GATEWAY - below;
        state.storage.sql.exec(
          `WITH RECURSIVE numbers(value) AS (
             SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<?
           ) INSERT INTO devices
             (device_id,created_at,expires_at,revoked_at,last_ack_cursor,revision)
           SELECT 'health-device-' || value, ?,
             CASE WHEN value<=? THEN ? ELSE ? END,
             CASE WHEN value<=? THEN NULL ELSE ? END,0,1 FROM numbers`,
          total,
          now,
          active,
          now + 60_000,
          now - 1,
          active,
          now,
        );
      });
      const quotas = quotaMap(await observe(gateway));
      expect(quotas.active_devices).toMatchObject({
        state: "KNOWN",
        used: MAX_DEVICES_PER_GATEWAY - below,
        limit: MAX_DEVICES_PER_GATEWAY,
      });
      expect(quotas.device_records).toMatchObject({
        state: "KNOWN",
        used: MAX_DEVICE_RECORDS_PER_GATEWAY - below,
        limit: MAX_DEVICE_RECORDS_PER_GATEWAY,
      });
    },
  );

  it.each([
    "devices",
    "user_submissions",
    "app_prompt_answers",
    "app_control_actions",
    "media_actions",
  ] as const)(
    "fails closed before applying malformed %s expiry predicates",
    async (source) => {
      const gateway = await enrollGateway();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        insertQuotaExpiryFixture(
          state.storage.sql,
          source,
          source === "devices"
            ? "private-invalid-expiry"
            : Number.MAX_SAFE_INTEGER + 1,
        );
      });
      expect(await observe(gateway)).toMatchObject({
        state: "UNKNOWN",
        evidence: null,
      });
    },
  );

  it("accepts safe future scheduling expiries for every quota predicate", async () => {
    const gateway = await enrollGateway();
    const future = Date.now() + 60_000;
    await runInDurableObject(gateway.stub, (_instance, state) => {
      for (const source of [
        "devices",
        "user_submissions",
        "app_prompt_answers",
        "app_control_actions",
        "media_actions",
      ] as const) {
        insertQuotaExpiryFixture(state.storage.sql, source, future);
      }
    });
    expect(await observe(gateway)).toMatchObject({ state: "KNOWN" });
  });

  it("reports actual exhaustion above a limit without admission side effects", async () => {
    const gateway = await enrollGateway();
    const now = Date.now();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const existing = state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM channels",
      ).one().count;
      const additional = MAX_CHANNELS_PER_GATEWAY + 1 - existing;
      state.storage.sql.exec(
        `WITH RECURSIVE numbers(value) AS (
           SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<?
         ) INSERT INTO channels
           (channel_id,display_name,ordinal,archived,home,created_at,revision)
         SELECT 'exhausted-channel-' || value,'private',2000+value,0,0,?,1
         FROM numbers`,
        additional,
        now,
      );
    });
    expect(quotaMap(await observe(gateway)).channels).toMatchObject({
      state: "KNOWN",
      used: MAX_CHANNELS_PER_GATEWAY + 1,
      limit: MAX_CHANNELS_PER_GATEWAY,
    });
  });

  it.each([0, 1] as const)(
    "uses actual prompt reservations and row helpers at limit minus %i",
    async (below) => {
      const gateway = await enrollGateway();
      const now = Date.now();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        state.storage.sql.exec(
          `INSERT INTO app_prompts
           (prompt_id,channel_id,prompt_message_id,action_fingerprint_hash,
            prompt_kind,owner_nonce,owner_connection_nonce,state,owner_evidence,
            selected_option_id,aad_version,key_version,nonce,ciphertext,
            snapshot_created_at,snapshot_expires_at,snapshot_revision,
            created_at,expires_at,revision)
           VALUES ('health-prompt','private','private','hash','clarify','owner',
                   'connection','open','matching',NULL,1,1,zeroblob(1),
                   zeroblob(1),?,?,1,?,?,1)`,
          now,
          now + 60_000,
          now,
          now + 60_000,
        );
        const eventCount = MAX_APP_EVENTS - below - 1;
        state.storage.sql.exec(
          `WITH RECURSIVE numbers(value) AS (
             SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<?
           ) INSERT INTO app_events
             (event_id,created_at,event_type,channel_id,message_id,direction,
              aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,
              revision)
           SELECT 'health-event-' || value,?,'message_created','private',
             'message-' || value,'hermes_to_app',1,1,zeroblob(0),zeroblob(0),
             ?,0,1 FROM numbers`,
          eventCount,
          now,
          now + 60_000,
        );
        state.storage.sql.exec("INSERT INTO active_event_refs SELECT sequence,channel_id,0 FROM app_events");
        state.storage.sql.exec(
          `WITH RECURSIVE numbers(value) AS (
             SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<?
           ) INSERT INTO user_submissions
             (channel_id,client_message_id,content_hash,buffer_id,event_id,
              event_sequence,expires_at)
           SELECT 'private','submission-' || value,'hash','buffer-' || value,
             'submission-event-' || value,value,? FROM numbers`,
          MAX_USER_SUBMISSIONS - below,
          now + 60_000,
        );
        state.storage.sql.exec(
          `WITH RECURSIVE numbers(value) AS (
             SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<?
           ) INSERT INTO outbound_requests
             (request_id,channel_id,fingerprint_hash,result_json,expires_at)
           SELECT 'health-request-' || value,NULL,'hash','private',? FROM numbers`,
          MAX_OUTBOUND_REQUESTS - below - 1,
          now + 60_000,
        );
      });
      const quotas = quotaMap(await observe(gateway));
      expect(quotas.app_event_slots.used).toBe(MAX_APP_EVENTS - below);
      expect(quotas.logical_user_actions.used).toBe(
        MAX_USER_SUBMISSIONS - below,
      );
      expect(quotas.outbound_requests.used).toBe(MAX_OUTBOUND_REQUESTS - below);
    },
  );

  it.each([0, 1] as const)(
    "reports exact row, media, and byte dimensions at limit minus %i",
    async (below) => {
      const gateway = await enrollGateway();
      const now = Date.now();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const channelCount = MAX_CHANNELS_PER_GATEWAY - below;
        const existingChannels = state.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM channels",
        ).one().count;
        const addChannels = channelCount - existingChannels;
        if (addChannels > 0) {
          state.storage.sql.exec(
            `WITH RECURSIVE numbers(value) AS (
               SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<?
             ) INSERT INTO channels
               (channel_id,display_name,ordinal,archived,home,created_at,revision)
             SELECT 'health-channel-' || value,'private',1000+value,0,0,?,1
             FROM numbers`,
            addChannels,
            now,
          );
        }
        state.storage.sql.exec(
          `WITH RECURSIVE numbers(value) AS (
             SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<?
           ) INSERT INTO inbound_queue
             (buffer_id,channel_id,client_message_id,aad_version,direction,
              key_version,nonce,ciphertext,expires_at,created_at,revision)
           SELECT 'health-buffer-' || value,'private','client-' || value,1,
             'app_to_hermes',1,zeroblob(0),zeroblob(0),?,?,1 FROM numbers`,
          MAX_INBOUND_QUEUE - below,
          now + 60_000,
          now,
        );
        const referencedCount = MAX_REFERENCED_MEDIA_OBJECTS - below;
        const unreferencedCount = MAX_UNREFERENCED_MEDIA_OBJECTS - below;
        state.storage.sql.exec(
          `WITH RECURSIVE numbers(value) AS (
             SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<?
           ) INSERT INTO media_objects
             (media_id,media_action_id,r2_key,state,direction,plaintext_size,
              encoded_size,physical_attempt_id,envelope_key_version,r2_etag,
              created_at,expires_at,revision)
           SELECT 'referenced-' || value,'referenced-action-' || value,
             'referenced-key-' || value,'READY_REFERENCED','app_to_hermes',
             CASE WHEN value=1 THEN ?-(?-1) ELSE 1 END,1,
             'referenced-attempt-' || value,1,'etag',?,?,1 FROM numbers`,
          referencedCount,
          MAX_REFERENCED_MEDIA_BYTES - below,
          referencedCount,
          now,
          now + 60_000,
        );
        state.storage.sql.exec(
          `WITH RECURSIVE numbers(value) AS (
             SELECT 1 UNION ALL SELECT value+1 FROM numbers WHERE value<?
           ) INSERT INTO media_objects
             (media_id,media_action_id,r2_key,state,direction,plaintext_size,
              encoded_size,physical_attempt_id,envelope_key_version,r2_etag,
              created_at,expires_at,revision)
           SELECT 'unreferenced-' || value,'unreferenced-action-' || value,
             'unreferenced-key-' || value,'READY_UNREFERENCED','app_to_hermes',
             CASE WHEN value=1 THEN ?-(?-1) ELSE 1 END,1,
             'unreferenced-attempt-' || value,1,'etag',?,?,1 FROM numbers`,
          unreferencedCount,
          MAX_UNREFERENCED_MEDIA_BYTES - below,
          unreferencedCount,
          now,
          now + 60_000,
        );
        state.storage.sql.exec(
          `INSERT INTO app_prompts
           (prompt_id,channel_id,prompt_message_id,action_fingerprint_hash,
            prompt_kind,owner_nonce,owner_connection_nonce,state,owner_evidence,
            selected_option_id,aad_version,key_version,nonce,ciphertext,
            snapshot_created_at,snapshot_expires_at,snapshot_revision,
            created_at,expires_at,revision)
           VALUES ('health-byte-prompt','private','private','hash','clarify',
                   'owner','connection','open','matching',NULL,1,1,
                   zeroblob(1),zeroblob(1),?,?,1,?,?,1)`,
          now,
          now + 60_000,
          now,
          now + 60_000,
        );
        const currentBytes = state.storage.sql.exec<{bytes:number}>("SELECT active_bytes AS bytes FROM retained_totals WHERE singleton=1").one().bytes;
        // Synthetic observer fixture: active dispatch charge, separately from
        // retained message projections (which no longer consume active bytes).
        state.storage.sql.exec("INSERT INTO active_event_refs VALUES (999999,'private',?)", MAX_UNDELIVERED_BYTES-below-currentBytes);

      });
      const quotas = quotaMap(await observe(gateway));
      expect(quotas.channels.used).toBe(MAX_CHANNELS_PER_GATEWAY - below);
      expect(quotas.inbound_queue_rows.used).toBe(MAX_INBOUND_QUEUE - below);
      expect(quotas.referenced_media_objects.used).toBe(
        MAX_REFERENCED_MEDIA_OBJECTS - below,
      );
      expect(quotas.referenced_media_bytes.used).toBe(
        MAX_REFERENCED_MEDIA_BYTES - below,
      );
      expect(quotas.unreferenced_media_objects.used).toBe(
        MAX_UNREFERENCED_MEDIA_OBJECTS - below,
      );
      expect(quotas.unreferenced_media_bytes.used).toBe(
        MAX_UNREFERENCED_MEDIA_BYTES - below,
      );
      expect(quotas.undelivered_bytes.used).toBe(MAX_UNDELIVERED_BYTES - below);
    },
  );

  it.each(["version", "extra_column", "missing_column"] as const)(
    "fails closed for unsupported or non-exact schemas: %s",
    async (kind) => {
      const gateway = await enrollGateway();
      await runInDurableObject(gateway.stub, (_instance, state) => {
        if (kind === "version") {
          state.storage.sql.exec(
            "UPDATE _sql_schema_migrations SET version=99 WHERE version=19",
          );
        } else if (kind === "extra_column") {
          state.storage.sql.exec(
            "ALTER TABLE channels ADD COLUMN unexpected_health_column TEXT",
          );
        } else {
          state.storage.sql.exec("ALTER TABLE channels RENAME TO channels_saved");
          state.storage.sql.exec("CREATE TABLE channels (channel_id TEXT)");
          state.storage.sql.exec("DROP TABLE channels_saved");
        }
      });
      const result = await observe(gateway);
      expect(result).toMatchObject({
        state: "UNKNOWN",
        evidence: null,
        schemaStatus: "UNSUPPORTED",
      });
    },
  );

  it("rejects malformed input, namespace mismatch, and stored identity disagreement", async () => {
    const malformedGateway = await enrollGateway();
    expect(await observe(malformedGateway, {
      ...identity(malformedGateway),
      extra: "private",
    } as unknown as OperationIdentity)).toMatchObject({
      state: "UNKNOWN",
      identity: null,
      evidence: null,
    });
    expect(await observe(malformedGateway, {
      ...identity(malformedGateway),
      gatewayId: `gw-wrong-${crypto.randomUUID()}`,
    })).toMatchObject({ state: "UNKNOWN", identity: null, evidence: null });

    const disagreedGateway = await enrollGateway();
    await runInDurableObject(disagreedGateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE gateway_meta SET account_generation=? WHERE singleton=1",
        crypto.randomUUID(),
      );
    });
    expect(await observe(disagreedGateway)).toMatchObject({
      state: "UNKNOWN",
      identity: null,
      evidence: null,
    });
  });

  it.each(["tombstone", "media_admission", "admission", "control"] as const)(
    "fails closed on %s identity disagreement",
    async (source) => {
      const gateway = await enrollGateway();
      if (source === "media_admission") await qualifyMediaGateway(gateway);
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const wrong = {
          ...identity(gateway),
          accountGeneration: crypto.randomUUID(),
        };
        if (source === "tombstone") {
          state.storage.sql.exec(
            `INSERT INTO gateway_tombstones
             (singleton,gateway_id,gateway_generation,account_id,
              account_generation,operation_id,terminal_proof_json,tombstoned_at)
             VALUES (1,?,?,?,?,NULL,NULL,?)`,
            gateway.gatewayId,
            gateway.access.gatewayGeneration,
            gateway.accountId,
            wrong.accountGeneration,
            Date.now(),
          );
        } else if (source === "media_admission") {
          state.storage.sql.exec(
            `UPDATE media_admission_epochs SET account_generation=?
             WHERE singleton=1`,
            wrong.accountGeneration,
          );
        } else if (source === "admission") {
          state.storage.kv.put("gateway-operation-admission:v1", wrong);
        } else {
          state.storage.kv.put("operation-control:v1:object:control", {
            version: 1,
            identity: wrong,
            operationId: crypto.randomUUID(),
            targetBindingHash: "a".repeat(64),
            planHash: "b".repeat(64),
            revision: 1,
            mode: "paused",
            lastAction: "pause",
            lastExpectedRevision: 0,
          });
        }
      });
      expect(await observe(gateway)).toMatchObject({
        state: "UNKNOWN",
        identity: null,
        evidence: null,
      });
    },
  );

  it("fails closed when the source clock regresses", async () => {
    const gateway = await enrollGateway();
    await runInDurableObject(gateway.stub, async (_instance, state) => {
      const observer = new GatewayRelay(state, {
        ...env,
        RELAY_OPERATIONS_MODE: "quarantine",
      });
      const clock = vi.spyOn(Date, "now").mockReturnValueOnce(2_000)
        .mockReturnValue(1_000);
      try {
        expect(await observer.inspectOperationHealth(identity(gateway)))
          .toMatchObject({
            state: "UNKNOWN",
            sourceObservationAt: 1_000,
            evidence: null,
          });
      } finally {
        clock.mockRestore();
      }
    });
  });
});
