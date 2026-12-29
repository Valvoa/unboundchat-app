// SPDX-License-Identifier: MIT
import { fixtureAppFetch, fixtureClientIp, fixtureRpcOutcome, fixtureRpcValue } from "./stock-fixture";
import { conversationCapabilities, conversationFixture, conversationQuery } from "./conversation-fixture";
import { acquireMediaControl } from "../src/private-media";
import { downgradeRetainedHistoryFixture } from "./retained-history-legacy-fixture";
import {
  env,
  evictDurableObject,
  runDurableObjectAlarm,
  runInDurableObject,
  SELF,
} from "cloudflare:test";
import { afterEach, describe, expect, it, vi, type TestContext } from "vitest";
import {
  ABSOLUTE_MAX_RETENTION_MS,
  MAX_MEDIA_CONTROLS_PER_GATEWAY,
  MAX_MEDIA_CONTROLS_PER_ISOLATE,
  MAX_MEDIA_UNKNOWN_CONTROLS_PER_GATEWAY,
  MAX_MEDIA_UNKNOWN_CONTROLS_PER_KEY,
  MAX_UNREFERENCED_MEDIA_BYTES,
  MAX_USER_SUBMISSIONS,
} from "../src/limits";
import { mediaEnvelopeEncodedSize } from "../src/private-media-envelope";
import { qualifyMediaGateway, enrollGateway, hermesAuthToken, withControlledGatewayAlarms } from "./helpers";
import { ownedMediaFixtures, withOwnedMediaFixture, actualMediaBucket, uploadStock, StockDownloadTarget, stockDownloadTarget, threeStockDownloadTargets, stockDownload, stockGatewayDownload, installCountedStockDownload, stockDownloadProviderCounts, restoreStockDownloadBucket, incrementInstanceNumber, requiredInstanceNumber, originalInstanceFlag, installHeldStockDownload, releaseHeldStockGet, releaseHeldStockCancel, waitForInstancePromise, waitForInstanceFlag, instanceNumber, appMediaTarget, joinedFixtureValues, threeReadyAppMediaTargets, readyAppMediaTarget, uploadReadyAppMedia, cancelInput, appUploadInput, delayedCancellationBody, byteStream, heldCancel, runHeldUploadSlotFixture, startHeldRejectedUpload, waitForHeldUploadCancellation, installHeldGatewayControlBucket, joinObservedGatewayAlarms, releaseHeldGatewayControls, waitForGatewayControls, joinHeldControlOwners, gatewayControlFacts, installRejectingControlBucket, reviseMediaObject, controlFacts, heldControlFacts, waitForHeldControl, mediaLifecycleFacts, Settlement, rejectedSettlement, observeSettlement, expectRpcFailure } from './media-lifecycle-fixtures';

describe("private media lifecycle", () => {

  it("fails physical admission closed when write inventory is orphaned", async () => {
    const target = await appMediaTarget();
    await runInDurableObject(target.gateway.stub, async (instance, state) => {
      const seed = appUploadInput(target, byteStream(Uint8Array.of(2)), 1);
      expect((await instance.uploadAppMedia(seed)).status.state).toBe("ready");
      const orphanMediaId = crypto.randomUUID();
      state.storage.sql.exec(
        `INSERT INTO media_object_writes
         (write_id,media_id,r2_key,write_kind,state,condition_etag,
          result_etag,result_size,writer_may_exist,qualification_id,
          lifecycle_revision,object_revision,created_at,settled_at)
         SELECT ?,?,?, 'INITIAL_MARKER','SETTLED',NULL,'orphan-etag',1,0,
                qualification_id,lifecycle_revision,object_revision,?,?
         FROM media_object_writes WHERE media_id=(
           SELECT media_id FROM media_actions WHERE media_action_id=?
         ) LIMIT 1`,
        crypto.randomUUID(),
        orphanMediaId,
        `orphan-${crypto.randomUUID()}`,
        Date.now(),
        Date.now(),
        seed.media.mediaActionId,
      );
      let bodyPulls = 0;
      const body = new ReadableStream<Uint8Array>({
        pull(controller) {
          bodyPulls += 1;
          controller.enqueue(Uint8Array.of(2));
          controller.close();
        },
      }, { highWaterMark: 0 });
      await expectRpcFailure(
        instance.uploadAppMedia(appUploadInput(target, body, 1)),
        "media_quota_exceeded",
      );
      expect(bodyPulls).toBe(0);
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM media_actions",
      ).one().count).toBe(1);
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_object_writes
         WHERE media_id=?`,
        orphanMediaId,
      ).one().count).toBe(1);
    });
  });

  it.each(["untouched", "missing link", "mismatched link", "second write on current key"])(
    "recovers an unadmitted voice upload after restart only with an exact reservation (%s)",
    async (reservation) => {
      const { gateway, root, profile } = await conversationFixture();
      await qualifyMediaGateway(gateway);
      const mediaActionId = crypto.randomUUID();
      const clientMessageId = crypto.randomUUID();
      const conversationId = crypto.randomUUID();
      const bytes = Uint8Array.of(2);
      const declaredSha256 =
        "dbc1b4c900ffe48d575b5da5c638040125f65db0fe3e24494b76ea986457d986";
      const owner = {
        ...gateway.access,
        deviceId: profile.deviceId,
        deviceGeneration: profile.deviceGeneration,
        capabilityRevision: profile.capabilityRevision,
        acceptedCapabilities: conversationCapabilities,
      };
      const intent = {
        clientMessageId, conversationId, channelId: root.channelId,
        mediaKind: "voice", mime: "audio/ogg", filename: "voice.ogg", size: 1,
        declaredSha256,
      } as const;
      const query = conversationQuery(profile);
      const statusPath = `media-actions/${mediaActionId}?${query}`;
      const bucket = actualMediaBucket();
      const providerCalls: string[] = [];
      const countedBucket = new Proxy(bucket, {
        get(target, property) {
          const member = Reflect.get(target, property);
          if (typeof member !== "function") return member;
          return (...args: unknown[]) => {
            providerCalls.push(String(property));
            return Reflect.apply(member, target, args);
          };
        },
      });
      const snapshot = (sql: SqlStorage) => {
        const action = sql.exec("SELECT * FROM media_actions WHERE media_action_id=?", mediaActionId).one();
        const object = sql.exec("SELECT * FROM media_objects WHERE media_action_id=?", mediaActionId).one();
        const links = sql.exec("SELECT * FROM media_links WHERE media_id=? ORDER BY link_kind,link_id", object.media_id).toArray();
        const writes = sql.exec("SELECT * FROM media_object_writes ORDER BY write_id").toArray();
        return { action, object, links, writes };
      };
      const interrupted = await runInDurableObject(gateway.stub, async (instance, state) => {
        const sql = state.storage.sql;
        instance.testSetMediaBucket(countedBucket);
        let pulls = 0;
        const body = new ReadableStream<Uint8Array>({
          pull(controller) {
            pulls += 1;
            controller.enqueue(bytes);
            controller.close();
          },
        }, { highWaterMark: 0 });
        try {
          sql.exec(`CREATE TRIGGER test_interrupt_marker_admission
            BEFORE UPDATE OF state ON media_object_writes
            WHEN OLD.write_kind='INITIAL_MARKER' AND OLD.state='PREPARED' AND NEW.state='IN_PROGRESS'
            BEGIN SELECT RAISE(ABORT,'test_marker_admission_interrupted'); END`);
          sql.exec(`CREATE TRIGGER test_interrupt_marker_retryable
            BEFORE UPDATE OF state ON media_actions
            WHEN OLD.state='in_progress' AND NEW.state='retryable'
            BEGIN SELECT RAISE(ABORT,'test_marker_retryable_interrupted'); END`);
          await expect(instance.uploadConversationMedia({
            ...owner, media: { ...intent, mediaActionId }, body,
          })).rejects.toThrow("test_marker_retryable_interrupted");
          expect(providerCalls).toEqual([]);
          expect(pulls).toBe(0);
        } finally {
          sql.exec("DROP TRIGGER IF EXISTS test_interrupt_marker_retryable");
          sql.exec("DROP TRIGGER IF EXISTS test_interrupt_marker_admission");
          instance.testSetMediaBucket(null);
        }
        const first = snapshot(sql);
        expect(first.action).toMatchObject({
          media_id: first.object.media_id, state: "in_progress", submission_event_sequence: null,
          created_at: first.object.created_at, expires_at: first.object.expires_at,
          intent_fingerprint: expect.any(String), ciphertext: expect.any(ArrayBuffer),
        });
        expect(first.object).toMatchObject({ state: "PREPARING", direction: "app_to_hermes", r2_etag: null });
        expect(first.links).toEqual([{
          media_id: first.object.media_id, link_kind: "prepared_action", link_id: mediaActionId,
          expires_at: first.action.expires_at,
        }]);
        expect(first.writes).toMatchObject([{
          media_id: first.object.media_id, r2_key: first.object.r2_key,
          object_revision: first.object.revision, write_kind: "INITIAL_MARKER",
          state: "PREPARED", writer_may_exist: 0, condition_etag: null,
          result_etag: null, result_size: null, settled_at: null,
        }]);
        if (reservation === "missing link") {
          sql.exec("DELETE FROM media_links WHERE media_id=?", first.object.media_id);
        } else if (reservation === "mismatched link") {
          sql.exec("UPDATE media_links SET expires_at=expires_at+1 WHERE media_id=?", first.object.media_id);
        } else {
          const sameKey = reservation === "second write on current key";
          // A separate media ID on the current key must still block recovery.
          sql.exec(`INSERT INTO media_object_writes
            (write_id,media_id,r2_key,write_kind,state,writer_may_exist,
             qualification_id,lifecycle_revision,object_revision,created_at)
            SELECT ?,?,?,'INITIAL_MARKER','PREPARED',0,
                   qualification_id,lifecycle_revision,object_revision,created_at
            FROM media_object_writes WHERE write_id=?`,
            crypto.randomUUID(), sameKey ? crypto.randomUUID() : first.object.media_id,
            sameKey ? first.object.r2_key : `m1/${"A".repeat(43)}`, first.writes[0]!.write_id);
        }
        return snapshot(sql);
      });

      const warm = await fixtureAppFetch(gateway, statusPath);
      expect(warm.status).toBe(202);
      const originalStatus = await warm.json<Record<string, unknown>>();
      expect(originalStatus).toMatchObject({
        protocolVersion: 3, mediaActionId, mediaId: interrupted.object.media_id,
        state: "in_progress", uploadIntent: intent,
      });

      await evictDurableObject(gateway.stub);
      const eligible = reservation === "untouched";
      const expectedState = eligible ? "retryable" : "in_progress";
      for (let read = 0; read < 2; read += 1) {
        const status = await fixtureAppFetch(gateway, statusPath);
        expect(await status.json()).toEqual({ ...originalStatus, state: expectedState });
        expect(status.status).toBe(eligible ? 200 : 202);
      }
      await runInDurableObject(gateway.stub, (instance, state) => {
        expect(snapshot(state.storage.sql)).toEqual({
          ...interrupted, action: { ...interrupted.action, state: expectedState },
        });
        if (eligible) instance.testSetMediaBucket(countedBucket);
      });
      if (!eligible) return;

      const replay = await fixtureAppFetch(gateway, `media?${query}`, {
        method: "POST",
        body: bytes,
        headers: {
          "content-type": intent.mime, "content-length": String(bytes.length),
          "x-media-filename-utf8": btoa(intent.filename).replace(/=+$/, ""),
          "x-hermes-channel-id": intent.channelId, "x-hermes-conversation-id": conversationId,
          "x-client-message-id": clientMessageId, "x-media-action-id": mediaActionId,
          "x-media-kind": intent.mediaKind, "x-media-sha256": declaredSha256,
        },
      });
      expect(replay.status).toBe(200);
      expect(await replay.json()).toMatchObject({
        state: "ready", mediaActionId, mediaId: interrupted.object.media_id,
        uploadIntent: intent, verifiedSha256: declaredSha256,
      });
      expect(providerCalls).toEqual(["put", "put"]);
      await runInDurableObject(gateway.stub, (_instance, state) => {
        const ready = snapshot(state.storage.sql);
        expect(ready.action).toMatchObject({
          created_at: interrupted.action.created_at, expires_at: interrupted.action.expires_at,
        });
        expect(ready.object.r2_key).not.toBe(interrupted.object.r2_key);
        expect(ready.object.physical_attempt_id).not.toBe(interrupted.object.physical_attempt_id);
        expect(ready.writes.filter((write) => write.r2_key === ready.object.r2_key)
          .map((write) => write.write_kind).sort()).toEqual(["INITIAL_MARKER", "PAYLOAD"]);
        expect(ready.writes.filter((write) => write.r2_key !== ready.object.r2_key))
          .toEqual(interrupted.writes.filter((write) => write.r2_key !== interrupted.object.r2_key));
      });
    },
  );

  it("recovers a durably settled payload after restart before exact retry", async () => {
    const target = await appMediaTarget();
    const input = appUploadInput(target, byteStream(Uint8Array.of(2)), 1);
    const interrupted = await runInDurableObject(
      target.gateway.stub,
      async (instance, state) => {
        state.storage.sql.exec(
          `CREATE TRIGGER test_interrupt_ready_commit
           BEFORE UPDATE OF state ON media_objects
           WHEN OLD.state='PREPARING' AND NEW.state='READY_UNREFERENCED'
           BEGIN SELECT RAISE(ABORT,'test_ready_commit_boundary'); END`,
        );
        state.storage.sql.exec(
          `CREATE TRIGGER test_interrupt_ready_cleanup
           BEFORE UPDATE OF state ON media_actions
           WHEN OLD.state='in_progress' AND NEW.state='cleanup_pending'
           BEGIN SELECT RAISE(ABORT,'test_crash_progress_boundary'); END`,
        );
        try {
          await expect(instance.uploadAppMedia(input)).rejects.toThrow(
            "test_crash_progress_boundary",
          );
          return state.storage.sql.exec<{
            action_state: string;
            object_state: string;
            media_id: string;
            r2_key: string;
            physical_attempt_id: string;
            r2_etag: string | null;
            created_at: number;
            expires_at: number;
            payload_state: string;
            payload_etag: string | null;
            payload_size: number | null;
          }>(
            `SELECT action.state AS action_state,
                    object.state AS object_state,object.media_id,object.r2_key,
                    object.physical_attempt_id,object.r2_etag,
                    action.created_at,action.expires_at,
                    payload.state AS payload_state,
                    payload.result_etag AS payload_etag,
                    payload.result_size AS payload_size
             FROM media_actions AS action JOIN media_objects AS object
               ON object.media_id=action.media_id
             JOIN media_object_writes AS payload
               ON payload.media_id=object.media_id
              AND payload.r2_key=object.r2_key
              AND payload.write_kind='PAYLOAD'
              AND payload.object_revision=object.revision
             WHERE action.media_action_id=?`,
            input.media.mediaActionId,
          ).one();
        } finally {
          state.storage.sql.exec(
            "DROP TRIGGER IF EXISTS test_interrupt_ready_commit",
          );
          state.storage.sql.exec(
            "DROP TRIGGER IF EXISTS test_interrupt_ready_cleanup",
          );
        }
      },
    );
    expect(interrupted).toMatchObject({
      action_state: "in_progress",
      object_state: "PREPARING",
      r2_etag: expect.any(String),
      payload_state: "SETTLED",
      payload_etag: expect.any(String),
      payload_size: mediaEnvelopeEncodedSize(1),
    });
    expect(interrupted.payload_etag).toBe(interrupted.r2_etag);

    await evictDurableObject(target.gateway.stub);
    await runInDurableObject(target.gateway.stub, async (instance, state) => {
      expect(state.storage.sql.exec<{ state: string }>(
        "SELECT state FROM media_actions WHERE media_action_id=?",
        input.media.mediaActionId,
      ).one().state).toBe("cleanup_pending");
      const alarm = await state.storage.getAlarm();
      expect(alarm).not.toBeNull();
      expect(alarm!).toBeGreaterThanOrEqual(Date.now());
      expect(alarm!).toBeLessThanOrEqual(Date.now() + 1_100);

      const actual = actualMediaBucket();
      let deleteCalls = 0;
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "delete") {
            return (...args: Parameters<R2Bucket["delete"]>) => {
              deleteCalls += 1;
              return bucket.delete(...args);
            };
          }
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
      const retried = await instance.uploadAppMedia({
        ...input,
        body: byteStream(Uint8Array.of(2)),
      });
      expect(retried).toMatchObject({
        first: false,
        status: {
          mediaActionId: input.media.mediaActionId,
          mediaId: interrupted.media_id,
          state: "ready",
        },
      });
      const recovered = state.storage.sql.exec<{
        created_at: number;
        expires_at: number;
        r2_key: string;
        physical_attempt_id: string;
      }>(
        `SELECT action.created_at,action.expires_at,object.r2_key,
                object.physical_attempt_id
         FROM media_actions AS action JOIN media_objects AS object
           ON object.media_id=action.media_id
         WHERE action.media_action_id=?`,
        input.media.mediaActionId,
      ).one();
      expect(recovered).toMatchObject({
        created_at: interrupted.created_at,
        expires_at: interrupted.expires_at,
      });
      expect(recovered.r2_key).not.toBe(interrupted.r2_key);
      expect(recovered.physical_attempt_id)
        .not.toBe(interrupted.physical_attempt_id);
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(DISTINCT r2_key) AS count FROM media_object_writes
         WHERE media_id=?`,
        interrupted.media_id,
      ).one().count).toBe(2);
      expect(deleteCalls).toBe(0);
    });
  });

  it("does not recover an interrupted unknown writer into a duplicate attempt", async () => {
    const target = await appMediaTarget();
    const input = appUploadInput(target, byteStream(Uint8Array.of(2)), 1);
    const interrupted = await runInDurableObject(
      target.gateway.stub,
      async (instance, state) => {
        const actual = actualMediaBucket();
        state.storage.sql.exec(
          `CREATE TRIGGER test_interrupt_unknown_transition
           BEFORE UPDATE OF state ON media_actions
           WHEN OLD.state='in_progress' AND NEW.state='outcome_unknown'
           BEGIN SELECT RAISE(ABORT,'test_unknown_crash_boundary'); END`,
        );
        instance.testSetMediaBucket(new Proxy(actual, {
          get(bucket, property) {
            if (property === "put") {
              return async (
                key: string,
                value: ReadableStream<Uint8Array> | Uint8Array,
                options?: R2PutOptions,
              ) => {
                if (!(value instanceof Uint8Array)) {
                  await bucket.put(key, value, options);
                  throw new Error("unknown_payload_result");
                }
                return bucket.put(key, value, options);
              };
            }
            const member = Reflect.get(bucket, property);
            return typeof member === "function" ? member.bind(bucket) : member;
          },
        }));
        try {
          await expect(instance.uploadAppMedia(input)).rejects.toThrow(
            "test_unknown_crash_boundary",
          );
          return state.storage.sql.exec<{
            action_state: string;
            r2_key: string;
            write_state: string;
            writer_may_exist: number;
            initial_settled: number;
          }>(
            `SELECT action.state AS action_state,object.r2_key,
                    write.state AS write_state,write.writer_may_exist,
                    (SELECT COUNT(*) FROM media_object_writes AS initial
                     WHERE initial.media_id=object.media_id
                       AND initial.r2_key=object.r2_key
                       AND initial.write_kind='INITIAL_MARKER'
                       AND initial.state='SETTLED'
                       AND initial.result_etag=object.r2_etag)
                      AS initial_settled
             FROM media_actions AS action JOIN media_objects AS object
               ON object.media_id=action.media_id
             JOIN media_object_writes AS write
               ON write.media_id=object.media_id AND write.r2_key=object.r2_key
              AND write.write_kind='PAYLOAD'
             WHERE action.media_action_id=?`,
            input.media.mediaActionId,
          ).one();
        } finally {
          state.storage.sql.exec(
            "DROP TRIGGER IF EXISTS test_interrupt_unknown_transition",
          );
        }
      },
    );
    expect(interrupted).toEqual({
      action_state: "in_progress",
      r2_key: interrupted.r2_key,
      write_state: "WRITE_UNKNOWN",
      writer_may_exist: 1,
      initial_settled: 1,
    });

    await evictDurableObject(target.gateway.stub);
    await runInDurableObject(target.gateway.stub, async (instance, state) => {
      const actual = actualMediaBucket();
      let puts = 0;
      let deletes = 0;
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "put") {
            return (...args: Parameters<R2Bucket["put"]>) => {
              puts += 1;
              return bucket.put(...args);
            };
          }
          if (property === "delete") {
            return (...args: Parameters<R2Bucket["delete"]>) => {
              deletes += 1;
              return bucket.delete(...args);
            };
          }
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
      let pulls = 0;
      const freshBody = new ReadableStream<Uint8Array>({
        pull(controller) {
          pulls += 1;
          controller.enqueue(Uint8Array.of(2));
          controller.close();
        },
      }, { highWaterMark: 0 });
      const pullsBefore = pulls;
      const replay = await instance.uploadAppMedia({ ...input, body: freshBody });
      expect(replay).toMatchObject({
        first: false,
        status: { mediaActionId: input.media.mediaActionId },
      });
      expect(state.storage.sql.exec<{
        action_state: string;
        r2_key: string;
        write_state: string;
        writer_may_exist: number;
        initial_settled: number;
      }>(
        `SELECT action.state AS action_state,object.r2_key,
                write.state AS write_state,write.writer_may_exist,
                (SELECT COUNT(*) FROM media_object_writes AS initial
                 WHERE initial.media_id=object.media_id
                   AND initial.r2_key=object.r2_key
                   AND initial.write_kind='INITIAL_MARKER'
                   AND initial.state='SETTLED'
                   AND initial.result_etag=object.r2_etag)
                  AS initial_settled
         FROM media_actions AS action JOIN media_objects AS object
           ON object.media_id=action.media_id
         JOIN media_object_writes AS write
           ON write.media_id=object.media_id AND write.r2_key=object.r2_key
          AND write.write_kind='PAYLOAD'
         WHERE action.media_action_id=?`,
        input.media.mediaActionId,
      ).one()).toEqual(interrupted);
      expect(pulls).toBe(pullsBefore);
      expect(puts).toBe(0);
      expect(deletes).toBe(0);

      const staleAt = Date.now() - ABSOLUTE_MAX_RETENTION_MS - 1_000;
      state.storage.sql.exec(
        `UPDATE media_actions SET created_at=?,expires_at=?
         WHERE media_action_id=?`,
        staleAt,
        staleAt,
        input.media.mediaActionId,
      );
      state.storage.sql.exec(
        `UPDATE media_objects SET created_at=?,expires_at=?
         WHERE media_action_id=?`,
        staleAt,
        staleAt,
        input.media.mediaActionId,
      );
      await instance.alarm();
      const nextAlarm = await state.storage.getAlarm();
      expect(nextAlarm).not.toBeNull();
      expect(nextAlarm!).toBeGreaterThan(Date.now());
      expect(state.storage.sql.exec<{
        action_state: string;
        r2_key: string;
        write_state: string;
        writer_may_exist: number;
      }>(
        `SELECT action.state AS action_state,object.r2_key,
                write.state AS write_state,write.writer_may_exist
         FROM media_actions AS action JOIN media_objects AS object
           ON object.media_id=action.media_id
         JOIN media_object_writes AS write
           ON write.media_id=object.media_id AND write.r2_key=object.r2_key
          AND write.write_kind='PAYLOAD'
         WHERE action.media_action_id=?`,
        input.media.mediaActionId,
      ).one()).toEqual({
        action_state: "in_progress",
        r2_key: interrupted.r2_key,
        write_state: "WRITE_UNKNOWN",
        writer_may_exist: 1,
      });
      expect(puts).toBe(0);
      expect(deletes).toBe(0);
    });
  });

  it("joins held input before surfacing a fulfilled payload journal failure", async () => {
    const target = await appMediaTarget();
    await runInDurableObject(target.gateway.stub, async (instance, state) => {
      const source = delayedCancellationBody(Uint8Array.of(2));
      const actual = actualMediaBucket();
      state.storage.sql.exec(
        `CREATE TRIGGER test_fail_payload_journal
         BEFORE UPDATE OF state ON media_object_writes
         WHEN OLD.write_kind='PAYLOAD' AND NEW.state='SETTLED'
         BEGIN SELECT RAISE(ABORT,'test_payload_journal_failure'); END`,
      );
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "put") {
            return (
              key: string,
              value: ReadableStream<Uint8Array> | Uint8Array,
              options?: R2PutOptions,
            ) => {
              if (!(value instanceof Uint8Array)) {
                return Promise.resolve({
                  key,
                  etag: "known-payload-etag",
                  size: mediaEnvelopeEncodedSize(1),
                } as R2Object);
              }
              return bucket.put(key, value, options);
            };
          }
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
      const result = instance.uploadAppMedia(
        appUploadInput(target, source.stream, 1),
      );
      void result.catch(() => undefined);
      try {
        await source.cancelRequested;
        expect(source.cancelCount()).toBe(1);
        expect(await observeSettlement(result, () => ({
          ...mediaLifecycleFacts(state.storage.sql),
          cancelCount: source.cancelCount(),
          readCount: source.readCount(),
        }))).toEqual({ status: "unsettled" });
        expect(state.storage.sql.exec<{
          state: string;
          writer_may_exist: number;
        }>(
          `SELECT state,writer_may_exist FROM media_object_writes
           WHERE write_kind='PAYLOAD' ORDER BY created_at DESC LIMIT 1`,
        ).one()).toEqual({ state: "IN_PROGRESS", writer_may_exist: 1 });

        source.finishCancel();
        await expect(result).rejects.toThrow("test_payload_journal_failure");
        expect(source.cancelCount()).toBe(1);
        expect(state.storage.sql.exec<{ state: string }>(
          "SELECT state FROM media_actions ORDER BY created_at DESC LIMIT 1",
        ).one().state).toBe("outcome_unknown");
      } finally {
        source.finishCancel();
        await result.catch(() => undefined);
        state.storage.sql.exec("DROP TRIGGER IF EXISTS test_fail_payload_journal");
      }
    });
  });

  it.each(["cancel", "expire"] as const)(
    "%s retires a known never-owned collision without touching R2",
    async (transition) => {
      const target = await appMediaTarget();
      await runInDurableObject(target.gateway.stub, async (instance, state) => {
        const actual = actualMediaBucket();
        let markerPuts = 0;
        let deleteCalls = 0;
        instance.testSetMediaBucket(new Proxy(actual, {
          get(bucket, property) {
            if (property === "put") {
              return (
                key: string,
                value: ReadableStream<Uint8Array> | Uint8Array,
                options?: R2PutOptions,
              ) => {
                if (value instanceof Uint8Array) {
                  markerPuts += 1;
                  return Promise.resolve(null);
                }
                return bucket.put(key, value, options);
              };
            }
            if (property === "delete") {
              return (...args: Parameters<R2Bucket["delete"]>) => {
                deleteCalls += 1;
                return bucket.delete(...args);
              };
            }
            const member = Reflect.get(bucket, property);
            return typeof member === "function" ? member.bind(bucket) : member;
          },
        }));
        const input = appUploadInput(target, byteStream(Uint8Array.of(2)), 1);
        await expectRpcFailure(
          instance.uploadAppMedia(input),
          "media_outcome_unknown",
        );
        expect(await state.storage.getAlarm()).not.toBeNull();

        if (transition === "cancel") {
          expect(await instance.cancelMediaAction(cancelInput({
            ...target,
            mediaActionId: input.media.mediaActionId,
          }))).toBe("cancelled");
        } else {
          const expiredAt = Date.now() - 1;
          state.storage.sql.exec(
            "UPDATE media_actions SET expires_at=? WHERE media_action_id=?",
            expiredAt,
            input.media.mediaActionId,
          );
          state.storage.sql.exec(
            `UPDATE media_objects SET expires_at=? WHERE media_action_id=?`,
            expiredAt,
            input.media.mediaActionId,
          );
          await instance.alarm();
        }

        const facts = state.storage.sql.exec<{
          action_state: string;
          object_state: string;
          r2_etag: string | null;
          writes: number;
          links: number;
        }>(
          `SELECT action.state AS action_state,object.state AS object_state,
                  object.r2_etag,
                  (SELECT COUNT(*) FROM media_object_writes AS write
                   WHERE write.media_id=object.media_id) AS writes,
                  (SELECT COUNT(*) FROM media_links AS link
                   WHERE link.media_id=object.media_id) AS links
           FROM media_actions AS action JOIN media_objects AS object
             ON object.media_id=action.media_id
           WHERE action.media_action_id=?`,
          input.media.mediaActionId,
        ).one();
        expect(facts).toEqual({
          action_state: "cancelled",
          object_state: "FENCED",
          r2_etag: null,
          writes: 0,
          links: 0,
        });
        expect(markerPuts).toBe(1);
        expect(deleteCalls).toBe(0);

        let bodyPulls = 0;
        const lateBody = new ReadableStream<Uint8Array>({
          pull(controller) {
            bodyPulls += 1;
            controller.enqueue(Uint8Array.of(2));
            controller.close();
          },
        }, { highWaterMark: 0 });
        if (transition === "cancel") {
          await expect(instance.uploadAppMedia({ ...input, body: lateBody }))
            .resolves.toMatchObject({ status: { state: "cancelled" } });
        } else {
          await expectRpcFailure(
            instance.uploadAppMedia({ ...input, body: lateBody }),
            "media_action_expired",
          );
        }
        expect(bodyPulls).toBe(0);
        expect(markerPuts).toBe(1);
        expect(deleteCalls).toBe(0);
      });
    },
  );

  it("resumes a settled terminal fence after commit failure and eviction", async () => {
    const target = await appMediaTarget();
    const input = appUploadInput(target, byteStream(Uint8Array.of(2)), 1);
    const interrupted = await runInDurableObject(
      target.gateway.stub,
      async (instance, state) => {
        const actual = actualMediaBucket();
        let payloadCalls = 0;
        state.storage.sql.exec(
          `CREATE TRIGGER test_fail_fence_commit
           BEFORE UPDATE OF state ON media_objects
           WHEN NEW.state='FENCED'
           BEGIN SELECT RAISE(ABORT,'test_fence_commit_failure'); END`,
        );
        instance.testSetMediaBucket(new Proxy(actual, {
          get(bucket, property) {
            if (property === "put") {
              return (
                key: string,
                value: ReadableStream<Uint8Array> | Uint8Array,
                options?: R2PutOptions,
              ) => {
                if (!(value instanceof Uint8Array)) {
                  payloadCalls += 1;
                  return Promise.resolve(null);
                }
                return bucket.put(key, value, options);
              };
            }
            const member = Reflect.get(bucket, property);
            return typeof member === "function" ? member.bind(bucket) : member;
          },
        }));
        try {
          await expectRpcFailure(
            instance.uploadAppMedia(input),
            "media_outcome_unknown",
          );
          const alarm = await state.storage.getAlarm();
          return {
            payloadCalls,
            alarm,
            now: Date.now(),
            actionState: state.storage.sql.exec<{ state: string }>(
              "SELECT state FROM media_actions WHERE media_action_id=?",
              input.media.mediaActionId,
            ).one().state,
            objectState: state.storage.sql.exec<{ state: string }>(
              "SELECT state FROM media_objects WHERE media_action_id=?",
              input.media.mediaActionId,
            ).one().state,
            terminal: state.storage.sql.exec<{
              count: number;
              state: string;
              condition_etag: string | null;
              result_etag: string | null;
            }>(
              `SELECT COUNT(*) AS count,state,condition_etag,result_etag
               FROM media_object_writes WHERE write_kind='TERMINAL_MARKER'
                 AND condition_etag IS NOT NULL`,
            ).one(),
          };
        } finally {
          state.storage.sql.exec("DROP TRIGGER IF EXISTS test_fail_fence_commit");
        }
      },
    );
    expect(interrupted).toMatchObject({
      payloadCalls: 1,
      actionState: "cleanup_pending",
      objectState: "DELETE_PENDING",
      terminal: {
        count: 1,
        state: "SETTLED",
        condition_etag: expect.any(String),
        result_etag: expect.any(String),
      },
    });
    expect(interrupted.alarm).not.toBeNull();
    expect(interrupted.alarm!).toBeGreaterThanOrEqual(interrupted.now);
    expect(interrupted.alarm!).toBeLessThanOrEqual(interrupted.now + 1_100);

    await evictDurableObject(target.gateway.stub);
    await runInDurableObject(target.gateway.stub, async (instance, state) => {
      const actual = actualMediaBucket();
      let puts = 0;
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "put") {
            return (...args: Parameters<R2Bucket["put"]>) => {
              puts += 1;
              return bucket.put(...args);
            };
          }
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
      expect(await state.storage.getAlarm()).not.toBeNull();
      await instance.alarm();
      expect(puts).toBe(0);
      expect(state.storage.sql.exec<{ state: string }>(
        "SELECT state FROM media_actions WHERE media_action_id=?",
        input.media.mediaActionId,
      ).one().state).toBe("retryable");
      expect(state.storage.sql.exec<{ state: string }>(
        "SELECT state FROM media_objects WHERE media_action_id=?",
        input.media.mediaActionId,
      ).one().state).toBe("FENCED");
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_object_writes
         WHERE write_kind='TERMINAL_MARKER' AND condition_etag IS NOT NULL`,
      ).one().count).toBe(1);
    });
  });

  it("fails closed on a foreign settled terminal fence without a busy loop", async () => {
    const target = await readyAppMediaTarget();
    await runInDurableObject(target.gateway.stub, async (instance, state) => {
      const object = state.storage.sql.exec<{
        media_id: string;
        r2_key: string;
        r2_etag: string;
        revision: number;
      }>(
        `SELECT media_id,r2_key,r2_etag,revision FROM media_objects
         WHERE media_action_id=?`,
        target.mediaActionId,
      ).one();
      state.storage.sql.exec(
        `INSERT INTO media_object_writes
         (write_id,media_id,r2_key,write_kind,state,condition_etag,
          result_etag,result_size,writer_may_exist,qualification_id,
          lifecycle_revision,object_revision,created_at,settled_at)
         SELECT ?,?,?, 'TERMINAL_MARKER','SETTLED',?,?,1,0,
                'foreign-qualification',revision,?,?,?
         FROM gateway_meta WHERE singleton=1`,
        crypto.randomUUID(),
        object.media_id,
        object.r2_key,
        object.r2_etag,
        "foreign-terminal-etag",
        object.revision,
        Date.now(),
        Date.now(),
      );
      const actual = actualMediaBucket();
      let puts = 0;
      let deletes = 0;
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "put") {
            return (...args: Parameters<R2Bucket["put"]>) => {
              puts += 1;
              return bucket.put(...args);
            };
          }
          if (property === "delete") {
            return (...args: Parameters<R2Bucket["delete"]>) => {
              deletes += 1;
              return bucket.delete(...args);
            };
          }
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));

      expect(await instance.cancelMediaAction(cancelInput(target)))
        .toBe("pending");
      const firstAlarm = await state.storage.getAlarm();
      expect(firstAlarm).not.toBeNull();
      expect(firstAlarm!).toBeGreaterThanOrEqual(Date.now());
      expect(firstAlarm!).toBeGreaterThan(Date.now() + 1_100);
      await instance.alarm();
      const secondAlarm = await state.storage.getAlarm();
      expect(secondAlarm).not.toBeNull();
      expect(secondAlarm!).toBeGreaterThanOrEqual(Date.now());
      expect(secondAlarm).toBe(firstAlarm);
      expect(puts).toBe(0);
      expect(deletes).toBe(0);
      expect(state.storage.sql.exec<{
        action_state: string;
        object_state: string;
        terminal_rows: number;
      }>(
        `SELECT action.state AS action_state,object.state AS object_state,
                (SELECT COUNT(*) FROM media_object_writes AS terminal
                 WHERE terminal.media_id=object.media_id
                   AND terminal.r2_key=object.r2_key
                   AND terminal.write_kind='TERMINAL_MARKER'
                   AND terminal.condition_etag IS NOT NULL) AS terminal_rows
         FROM media_actions AS action JOIN media_objects AS object
           ON object.media_id=action.media_id
         WHERE action.media_action_id=?`,
        target.mediaActionId,
      ).one()).toEqual({
        action_state: "cancel_pending",
        object_state: "READY_UNREFERENCED",
        terminal_rows: 1,
      });
    });
  });
});
