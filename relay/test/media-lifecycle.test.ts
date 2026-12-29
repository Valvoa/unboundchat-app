// SPDX-License-Identifier: MIT
import { fixtureClientIp, fixtureRpcOutcome, fixtureRpcValue } from "./stock-fixture";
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
  it.each(["app_origin", "forged_stock_origin"] as const)(
    "refuses %s before native reads without submitted custody",
    async (mode) => {
      const target = await readyAppMediaTarget();
      await runInDurableObject(target.gateway.stub, async (instance, state) => {
        const object = state.storage.sql.exec<{ media_id: string }>(
          "SELECT media_id FROM media_objects WHERE media_action_id=?",
          target.mediaActionId,
        ).one();
        let reads = 0;
        const actual = actualMediaBucket();
        instance.testSetMediaBucket(new Proxy(actual, {
          get(bucket, property) {
            if (property === "get") return (...args: Parameters<R2Bucket["get"]>) => {
              reads += 1;
              return Reflect.apply(bucket.get, bucket, args);
            };
            const member = Reflect.get(bucket, property);
            return typeof member === "function" ? member.bind(bucket) : member;
          },
        }));
        try {
          if (mode === "forged_stock_origin") {
            // Row flags cannot forge the authenticated upload-intent origin.
            state.storage.sql.exec("UPDATE media_objects SET direction='hermes_to_app' WHERE media_id=?", object.media_id);
            state.storage.sql.exec("UPDATE media_actions SET device_id='stock',device_generation=? WHERE media_id=?",
              target.gateway.access.gatewayGeneration, object.media_id);
          }
          await expectRpcFailure(instance.downloadStockMedia({
            ...target.gateway.access, mediaId: object.media_id, rangeRequested: false,
          }), "media_not_found");
          expect(reads).toBe(0);
        } finally {
          instance.testSetMediaBucket(actual);
        }
      });
    },
  );

  it.each(["changed", "disabled"] as const)(
    "reclaims saved qualified media when deployment authority is %s",
    async (mode) => {
      const target = await readyAppMediaTarget();
      await runInDurableObject(target.gateway.stub, async (instance, state) => {
        const instanceEnv = Reflect.get(instance, "env");
        const object = state.storage.sql.exec<{ r2_key: string }>(
          "SELECT r2_key FROM media_objects",
        ).one();
        const savedQualification = state.storage.sql.exec<{ qualification_id: string }>(
          "SELECT qualification_id FROM media_admission_epochs",
        ).one().qualification_id;
        Reflect.set(instance, "env", { ...instanceEnv,
          HERMES_MEDIA_QUALIFICATION_ID: mode === "changed" ? "next-qualification" : "",
          HERMES_PRIVATE_MEDIA_ENABLED: mode === "disabled" ? "false" : "true",
        });
        try {
          await expectRpcFailure(instance.uploadAppMedia(appUploadInput(
            target, byteStream(Uint8Array.of(2)), 1,
          )), "media_unavailable");
          state.storage.sql.exec("UPDATE media_objects SET expires_at=?", Date.now() - 1);
          await instance.alarm();
          expect(await actualMediaBucket().head(object.r2_key)).toBeNull();
          expect(state.storage.sql.exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM media_object_writes WHERE qualification_id!=?",
            savedQualification,
          ).one().count).toBe(0);
          expect(state.storage.sql.exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM media_objects",
          ).one().count).toBe(0);
        } finally {
          Reflect.set(instance, "env", instanceEnv);
        }
      });
    },
  );

  it.each(["revoked", "downgraded", "expired"] as const)(
    "rejects media status when authority becomes %s during decryption",
    async (change) => {
      const target = await readyAppMediaTarget();
      await target.gateway.stub.testArmCryptoBarrier("decrypt");
      const pending = Promise.resolve(target.gateway.stub.getMediaActionStatus(cancelInput(target)));
      void pending.catch(() => undefined);
      let clock: ReturnType<typeof vi.spyOn> | undefined;
      try {
        await target.gateway.stub.testWaitForCryptoBarrier();
        if (change === "revoked") {
          await target.gateway.stub.deleteDevice({ ...target.gateway.access, deviceId: target.deviceId });
        } else if (change === "downgraded") {
          await target.gateway.stub.putCapabilityProfile({
            ...target.gateway.access, deviceId: target.deviceId,
            deviceGeneration: target.deviceGeneration,
            expectedRevision: target.capabilityRevision, capabilities: [],
          });
        } else {
          const expiresAt = await runInDurableObject(target.gateway.stub, (_instance, state) =>
            state.storage.sql.exec<{ expires_at: number }>(
              "SELECT expires_at FROM media_actions WHERE media_action_id=?",
              target.mediaActionId,
            ).one().expires_at);
          // Keep the device live so this isolates action receipt expiry.
          await runInDurableObject(target.gateway.stub, (_instance, state) => {
            state.storage.sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?",
              expiresAt + 60_000, target.deviceId);
          });
          clock = vi.spyOn(Date, "now").mockReturnValue(expiresAt + 1);
        }
        await target.gateway.stub.testReleaseCryptoBarrier();
        const expectedError = change === "revoked" ? "device_not_found"
          : change === "downgraded" ? "stale_capability_profile" : "media_action_expired";
        await expect(pending).rejects.toThrow(expectedError);
      } finally {
        clock?.mockRestore();
        await target.gateway.stub.testReleaseCryptoBarrier();
        await pending.catch(() => undefined);
      }
    },
  );

  it("keeps a first upload owned when ordinary reset races its initial PUT", async () => {
    const target = await appMediaTarget();
    await runInDurableObject(target.gateway.stub, async (instance, state) => {
      const actual = actualMediaBucket();
      let enter = () => {};
      let release = () => {};
      const entered = new Promise<void>((resolve) => { enter = resolve; });
      const held = new Promise<void>((resolve) => { release = resolve; });
      let calls = 0;
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "put") return async (key: string,
            body: ReadableStream<Uint8Array> | Uint8Array, options?: R2PutOptions) => {
            if (++calls === 1) { enter(); await held; }
            return bucket.put(key, body, options);
          };
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
      const upload = instance.uploadAppMedia(appUploadInput(target, byteStream(Uint8Array.of(2)), 1));
      void upload.catch(() => undefined);
      try {
        await entered;
        const before = state.storage.sql.exec("SELECT * FROM media_object_writes").toArray();
        const account = env.RELAY_ACCOUNT.getByName(target.gateway.accountId);
        await account.beginDeletion(target.gateway.accountId, target.gateway.access.accountGeneration);
        expect(await instance.purge(target.gateway.access)).toBe(false);
        expect(state.storage.sql.exec("SELECT * FROM media_object_writes").toArray()).toEqual(before);
        expect(await account.finishDeletion({ accountId: target.gateway.accountId,
          accountGeneration: target.gateway.access.accountGeneration }).catch(() => false)).toBe(false);
      } finally { release(); }
      await upload.catch(() => undefined);
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM media_objects").one().count).toBe(1);
      expect(await instance.purge(target.gateway.access)).toBe(false);
      instance.testSetMediaBucket(actual);
    });
  });

  it("retries closed chains with the same logical IDs and bounded saved history", async () => {
    const target = await appMediaTarget();
    await runInDurableObject(target.gateway.stub, async (instance, state) => {
      const actual = actualMediaBucket();
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "put") return (
            key: string, body: ReadableStream<Uint8Array> | Uint8Array, options?: R2PutOptions,
          ) => body instanceof Uint8Array ? bucket.put(key, body, options) : Promise.resolve(null);
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
      const input = appUploadInput(target, byteStream(Uint8Array.of(2)), 1);
      const keys = new Set<string>();
      let identity: Record<string, unknown> | null = null;
      for (let attempt = 0; attempt < 5; attempt++) {
        await expectRpcFailure(instance.uploadAppMedia({
          ...input, body: byteStream(Uint8Array.of(2)),
        }), "media_outcome_unknown");
        const object = state.storage.sql.exec<{ r2_key: string }>(
          "SELECT r2_key FROM media_objects",
        ).one();
        expect(keys.has(object.r2_key)).toBe(false);
        keys.add(object.r2_key);
        await instance.alarm();
        expect(await actual.head(object.r2_key)).toBeNull();
        expect(Reflect.get(instance, "mediaPhysicalInventory").call(instance))
          .toMatchObject({ unreferenced_count: 0, unreferenced_bytes: 0 });
        expect(state.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM media_object_writes",
        ).one().count).toBeLessThanOrEqual(4);
        const current = state.storage.sql.exec(
          "SELECT media_action_id,media_id,created_at,expires_at FROM media_actions",
        ).one();
        if (identity === null) identity = current;
        expect(current).toEqual(identity);
      }
      instance.testSetMediaBucket(actual);
      expect(await instance.uploadAppMedia({ ...input, body: byteStream(Uint8Array.of(2)) }))
        .toMatchObject({ first: false, status: { state: "ready", mediaActionId: input.media.mediaActionId } });
      expect(Reflect.get(instance, "mediaPhysicalInventory").call(instance))
        .toMatchObject({ unreferenced_count: 1, unreferenced_bytes: 1 });
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(DISTINCT r2_key) AS count FROM media_object_writes",
      ).one().count).toBe(1);
    });
  });

  it("keeps an unknown DELETE owned even when the object is absent", async () => {
    const target = await readyAppMediaTarget();
    await target.gateway.stub.cancelMediaAction(cancelInput(target));
    await runInDurableObject(target.gateway.stub, async (instance, state) => {
      const actual = actualMediaBucket();
      let deletes = 0;
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "delete") return async (key: string) => {
            deletes++;
            await bucket.delete(key);
            throw new Error("lost_delete_response");
          };
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
      await instance.alarm();
      const before = state.storage.sql.exec(
        "SELECT * FROM media_object_writes WHERE write_kind='DELETE'",
      ).one();
      expect(before).toMatchObject({ state: "WRITE_UNKNOWN", result_etag: null, result_size: null });
      expect(await actual.head(String(before.r2_key))).toBeNull();
      await instance.alarm();
      expect(deletes).toBe(1);
      expect(state.storage.sql.exec(
        "SELECT * FROM media_object_writes WHERE write_kind='DELETE'",
      ).one()).toEqual(before);
      expect(Reflect.get(instance, "mediaPhysicalInventory").call(instance))
        .toMatchObject({ unreferenced_count: 1, unreferenced_bytes: 1 });
      const next = await state.storage.getAlarm();
      expect(next === null || next > Date.now() + 1_000).toBe(true);
    });
    await evictDurableObject(target.gateway.stub);
    await runInDurableObject(target.gateway.stub, async (instance, state) => {
      await instance.alarm();
      expect(state.storage.sql.exec<{ state: string }>(
        "SELECT state FROM media_object_writes WHERE write_kind='DELETE'",
      ).one().state).toBe("WRITE_UNKNOWN");
    });
  });

  it.each(["settled", "initial unknown", "delete unknown", "wrong-key etag", "orphan"])(
    "checks both physical attempts before terminal completion: %s", async (fault) => {
      const target = await appMediaTarget();
      const operationId = crypto.randomUUID();
      await runInDurableObject(target.gateway.stub, async (instance, state) => {
        const actual = actualMediaBucket();
        instance.testSetMediaBucket(new Proxy(actual, {
          get(bucket, property) {
            if (property === "put") return (
              key: string, body: ReadableStream<Uint8Array> | Uint8Array, options?: R2PutOptions,
            ) => body instanceof Uint8Array ? bucket.put(key, body, options) : Promise.resolve(null);
            const member = Reflect.get(bucket, property);
            return typeof member === "function" ? member.bind(bucket) : member;
          },
        }));
        const input = appUploadInput(target, byteStream(Uint8Array.of(2)), 1);
        await expectRpcFailure(instance.uploadAppMedia(input), "media_outcome_unknown");
        const first = state.storage.sql.exec<{ media_id: string; r2_key: string }>(
          "SELECT media_id,r2_key FROM media_objects",
        ).one();
        const lifecycle = Reflect.get(instance, "meta").call(instance);
        expect(await Reflect.get(instance, "fenceMediaObject").call(
          instance, lifecycle, first.media_id, input.media.mediaActionId, "retryable",
        )).toBe(true);
        instance.testSetMediaBucket(actual);
        await instance.uploadAppMedia({ ...input, body: byteStream(Uint8Array.of(2)) });
        const current = state.storage.sql.exec<{ r2_key: string; r2_etag: string }>(
          "SELECT r2_key,r2_etag FROM media_objects",
        ).one();
        expect(current.r2_key).not.toBe(first.r2_key);
        expect(await actual.head(first.r2_key)).not.toBeNull();
        expect(state.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(DISTINCT r2_key) AS count FROM media_object_writes",
        ).one().count).toBe(2);
        if (fault === "initial unknown") {
          state.storage.sql.exec(`UPDATE media_object_writes SET state='WRITE_UNKNOWN',
            writer_may_exist=1,result_etag=NULL,result_size=NULL,settled_at=NULL
            WHERE r2_key=? AND write_kind='INITIAL_MARKER'`, first.r2_key);
        } else if (fault === "delete unknown") {
          state.storage.sql.exec(`INSERT INTO media_object_writes
            (write_id,media_id,r2_key,write_kind,state,condition_etag,result_etag,
             result_size,writer_may_exist,qualification_id,lifecycle_revision,
             object_revision,created_at,settled_at)
            SELECT ?,media_id,r2_key,'DELETE','WRITE_UNKNOWN',result_etag,NULL,NULL,0,
              qualification_id,lifecycle_revision,object_revision,created_at,NULL
            FROM media_object_writes WHERE r2_key=? AND write_kind='TERMINAL_MARKER'`,
            crypto.randomUUID(), first.r2_key);
          // Even a real absent HEAD cannot settle the lost DELETE reply.
          await actual.delete(first.r2_key);
          expect(await actual.head(first.r2_key)).toBeNull();
        } else if (fault === "wrong-key etag") {
          state.storage.sql.exec(`UPDATE media_object_writes SET condition_etag=?
            WHERE r2_key=? AND write_kind='TERMINAL_MARKER'`, current.r2_etag, first.r2_key);
        } else if (fault === "orphan") {
          state.storage.sql.exec("UPDATE media_object_writes SET media_id=? WHERE r2_key=?",
            crypto.randomUUID(), first.r2_key);
        }
        expect(await instance.purge(target.gateway.access)).toBe(false);
        const retained = state.storage.sql.exec(
          "SELECT * FROM media_object_writes WHERE r2_key=? ORDER BY write_id", first.r2_key,
        ).toArray();
        const proof = await instance.purgeTerminal({ ...target.gateway.access,
          operationId, deadlineAt: Date.now() + 5_000 });
        expect(proof.outcome).toBe(fault === "settled" ? "VERIFIED" : "UNQUALIFIED");
        if (fault === "settled") {
          expect(proof.mediaAbsence).toMatchObject({ retainedMarkerCount: 2, matchedMarkerCount: 2 });
        } else {
          expect(proof.payloadAbsent).toBe(false);
          expect(state.storage.sql.exec(
            "SELECT * FROM media_object_writes WHERE r2_key=? ORDER BY write_id", first.r2_key,
          ).toArray()).toEqual(retained);
        }
      });
      await evictDurableObject(target.gateway.stub);
      const replay = await target.gateway.stub.purgeTerminal({ ...target.gateway.access,
        operationId, deadlineAt: Date.now() + 5_000 });
      expect(replay.outcome).toBe(fault === "settled" ? "VERIFIED" : "UNQUALIFIED");
    },
  );

  it("limits reclamation to eight actionable chains without blocked-key starvation", async () => {
    const target = await appMediaTarget();
    // Fences await R2 work and arm cleanup; keep those turns under test control.
    await withControlledGatewayAlarms(target.gateway, async (alarm) => {
      for (let index = 0; index < 10; index++) {
        const input = appUploadInput(target, byteStream(Uint8Array.of(2)), 1);
        const uploaded = await target.gateway.stub.uploadAppMedia(input);
        await target.gateway.stub.submitUserMedia({
          ...target.gateway.access, deviceId: target.deviceId,
          deviceGeneration: target.deviceGeneration, capabilityRevision: target.capabilityRevision,
          acceptedCapabilities: input.acceptedCapabilities,
          action: { type: "send_media", channelId: target.channelId,
            clientMessageId: input.media.clientMessageId, mediaActionId: input.media.mediaActionId,
            mediaId: uploaded.status.mediaId!, mediaKind: "document", caption: "" },
        });
      }
      await runInDurableObject(target.gateway.stub, async (instance, state) => {
        // Expire real referenced uploads, then drive their actual conditional fences.
        state.storage.sql.exec("UPDATE media_objects SET expires_at=?", Date.now() - 1);
        state.storage.sql.exec("UPDATE media_links SET expires_at=?", Date.now() - 1);
        const lifecycle = Reflect.get(instance, "meta").call(instance);
        const fencedAt = Date.now();
        for (const row of state.storage.sql.exec<{ media_id: string; media_action_id: string }>(
          "SELECT media_id,media_action_id FROM media_objects",
        ).toArray()) {
          await Reflect.get(instance, "fenceMediaObject").call(
            instance, lifecycle, row.media_id, row.media_action_id, "cancelled",
          );
        }
        const blocked = state.storage.sql.exec<{ media_id: string; r2_key: string }>(
          "SELECT media_id,r2_key FROM media_objects ORDER BY media_id,r2_key LIMIT 1",
        ).one();
        state.storage.sql.exec(
          "UPDATE media_object_writes SET qualification_id='foreign' WHERE media_id=?",
          blocked.media_id,
        );
        const actual = actualMediaBucket();
        let deletes = 0;
        instance.testSetMediaBucket(new Proxy(actual, {
          get(bucket, property) {
            if (property === "delete") return async (key: string) => {
              expect(key).not.toBe(blocked.r2_key);
              deletes++;
              await bucket.delete(key);
            };
            const member = Reflect.get(bucket, property);
            return typeof member === "function" ? member.bind(bucket) : member;
          },
        }));
        await alarm();
        expect(deletes).toBe(8);
        // The ninth chain's immediate due was outstanding since the fences and is
        // retained rather than slid forward by an early callback.
        expect(await state.storage.getAlarm()).toBeGreaterThanOrEqual(fencedAt + 1_000);
        await alarm();
        expect(deletes).toBe(9);
        expect(await actual.head(blocked.r2_key)).not.toBeNull();
        const next = await state.storage.getAlarm();
        expect(next === null || next > Date.now() + 1_000).toBe(true);
      });
    });
  });

  it("reclaims a settled cancelled key and keeps the cancellation receipt", async () => {
    const target = await readyAppMediaTarget();
    const key = await runInDurableObject(target.gateway.stub, (_instance, state) =>
      state.storage.sql.exec<{ r2_key: string }>(
        "SELECT r2_key FROM media_objects WHERE media_action_id=?", target.mediaActionId,
      ).one().r2_key);
    expect(await target.gateway.stub.cancelMediaAction(cancelInput(target))).toBe("cancelled");
    await runInDurableObject(target.gateway.stub, async (instance, state) => {
      await instance.alarm();
      expect(await actualMediaBucket().head(key)).toBeNull();
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM media_object_writes WHERE r2_key=?", key,
      ).one().count).toBe(0);
      expect(state.storage.sql.exec<{ state: string }>(
        "SELECT state FROM media_actions WHERE media_action_id=?", target.mediaActionId,
      ).one().state).toBe("cancelled");
    });
  });

  it.each(["unknown shape", "failed copy"])(
    "preserves the write inventory on %s migration",
    async (failure) => {
      const target = await readyAppMediaTarget();
      await runInDurableObject(target.gateway.stub, (instance, state) => {
        const sql = state.storage.sql;
        const definition = sql.exec<{ sql: string }>(
          "SELECT sql FROM sqlite_master WHERE name='media_object_writes'",
        ).one().sql;
        sql.exec("ALTER TABLE media_object_writes RENAME TO saved_writes");
        sql.exec(definition.replace(",'HEAD','DELETE'", ""));
        sql.exec("INSERT INTO media_object_writes SELECT * FROM saved_writes");
        sql.exec("DROP TABLE saved_writes");
        sql.exec("CREATE INDEX media_writes_key_state ON media_object_writes(r2_key,state)");
        if (failure === "unknown shape") {
          sql.exec("ALTER TABLE media_object_writes ADD COLUMN unexpected TEXT");
        } else {
          sql.exec("CREATE TABLE media_object_writes_upgrade (blocked INTEGER)");
        }
        const before = sql.exec("SELECT * FROM media_object_writes ORDER BY write_id").toArray();
        const beforeDefinition = sql.exec(
          "SELECT sql FROM sqlite_master WHERE name='media_object_writes'",
        ).toArray();
        const migrate = Reflect.get(instance, "migrateMediaWrites");
        expect(() => migrate.call(instance)).toThrow();
        expect(sql.exec("SELECT * FROM media_object_writes ORDER BY write_id").toArray())
          .toEqual(before);
        expect(sql.exec("SELECT sql FROM sqlite_master WHERE name='media_object_writes'").toArray())
          .toEqual(beforeDefinition);
        expect(sql.exec("PRAGMA index_info(media_writes_key_state)").toArray()
          .map((row) => row.name)).toEqual(["r2_key", "state"]);
      });
    },
  );

  it("upgrades legacy HEAD records without changing their evidence", async () => {
    const target = await readyAppMediaTarget();
    const before = await runInDurableObject(target.gateway.stub, (_instance, state) => {
      const sql = state.storage.sql;
      downgradeRetainedHistoryFixture(sql);
      const definition = sql.exec<{ sql: string }>(
        "SELECT sql FROM sqlite_master WHERE name='media_object_writes'",
      ).one().sql;
      sql.exec("ALTER TABLE media_object_writes RENAME TO saved_writes");
      sql.exec(definition.replace(", 'HEAD', 'DELETE'", "").replace(",'HEAD','DELETE'", ""));
      sql.exec("INSERT INTO media_object_writes SELECT * FROM saved_writes");
      sql.exec("DROP TABLE saved_writes");
      sql.exec("CREATE INDEX media_writes_key_state ON media_object_writes(r2_key,state)");
      sql.exec(`INSERT INTO media_object_writes
        SELECT ?,media_id,r2_key,'TERMINAL_MARKER','WRITE_UNKNOWN',NULL,
          NULL,NULL,0,qualification_id,lifecycle_revision,object_revision,123,NULL
        FROM media_object_writes WHERE write_kind='INITIAL_MARKER' LIMIT 1`,
      crypto.randomUUID());
      return sql.exec("SELECT * FROM media_object_writes ORDER BY write_id").toArray();
    });
    const expected = before.map((row) => ({
      ...row,
      write_kind: row.write_kind === "TERMINAL_MARKER" && row.condition_etag === null
        ? "HEAD" : row.write_kind,
    }));
    for (let restart = 0; restart < 2; restart++) {
      await evictDurableObject(target.gateway.stub);
      await runInDurableObject(target.gateway.stub, (_instance, state) => {
        expect(state.storage.sql.exec(
          "SELECT * FROM media_object_writes ORDER BY write_id",
        ).toArray()).toEqual(expected);
        expect(state.storage.sql.exec(
          "PRAGMA index_info(media_writes_key_state)",
        ).toArray().map((row) => row.name)).toEqual(["r2_key", "state"]);
      });
    }
  });

  it.each([
    ["throws synchronously", "throw", "WRITE_UNKNOWN", 1, "outcome_unknown"],
    ["rejects immediately", "reject", "WRITE_UNKNOWN", 1, "outcome_unknown"],
    ["returns null immediately", "null", "CONDITION_FAILED", 0, "retryable"],
  ] as const)(
    "cancels an unread payload when R2 %s",
    async (_name, outcome, writeState, writerMayExist, actionState) => {
      const target = await appMediaTarget();
      await runInDurableObject(target.gateway.stub, async (instance, state) => {
        let payloadCalls = 0;
        const source = delayedCancellationBody(Uint8Array.of(7));
        const actual = actualMediaBucket();
        const wrapped = new Proxy(actual, {
          get(bucket, property) {
            if (property === "put") {
              return (
                key: string,
                value: ReadableStream<Uint8Array> | Uint8Array,
                options?: R2PutOptions,
              ) => {
                if (!(value instanceof Uint8Array)) {
                  payloadCalls += 1;
                  if (outcome === "throw") {
                    throw new Error("early_payload_rejection");
                  }
                  return outcome === "reject"
                    ? Promise.reject(new Error("early_payload_rejection"))
                    : Promise.resolve(null);
                }
                return bucket.put(key, value, options);
              };
            }
            const member = Reflect.get(bucket, property);
            return typeof member === "function" ? member.bind(bucket) : member;
          },
        });
        instance.testSetMediaBucket(wrapped);
        const result = instance.uploadAppMedia(
          appUploadInput(target, source.stream, 2),
        );
        void result.catch(() => undefined);
        try {
          await source.cancelRequested;
          const readsAtCancel = source.readCount();
          expect(payloadCalls).toBe(1);
          expect(source.cancelCount()).toBe(1);
          expect(await observeSettlement(result, () => ({
            ...mediaLifecycleFacts(state.storage.sql),
            payloadCalls,
            cancelCount: source.cancelCount(),
            readCount: source.readCount(),
          }))).toEqual({ status: "unsettled" });

          source.finishCancel();
          await expectRpcFailure(result, "media_outcome_unknown");
          expect(source.cancelCount()).toBe(1);
          expect(source.readCount()).toBe(readsAtCancel);
          expect(state.storage.sql.exec<{
            state: string;
            writer_may_exist: number;
          }>(
            `SELECT state,writer_may_exist FROM media_object_writes
             WHERE write_kind='PAYLOAD' ORDER BY created_at DESC LIMIT 1`,
          ).one()).toEqual({
            state: writeState,
            writer_may_exist: writerMayExist,
          });
          expect(state.storage.sql.exec<{ state: string }>(
            "SELECT state FROM media_actions ORDER BY created_at DESC LIMIT 1",
          ).one().state).toBe(actionState);
        } finally {
          source.finishCancel();
          await result.catch(() => undefined);
        }
      });
    },
  );

  it.each([
    ["rejects", "reject", "WRITE_UNKNOWN", 1, "outcome_unknown"],
    ["returns null", "null", "CONDITION_FAILED", 0, "retryable"],
  ] as const)(
    "joins its provider-owned body reader when R2 %s after the header",
    async (_name, outcome, writeState, writerMayExist, actionState) => {
      const target = await appMediaTarget();
      await runInDurableObject(target.gateway.stub, async (instance, state) => {
        const source = delayedCancellationBody(Uint8Array.of(7));
        const actual = actualMediaBucket();
        instance.testSetMediaBucket(new Proxy(actual, {
          get(bucket, property) {
            if (property === "put") {
              return (
                key: string,
                value: ReadableStream<Uint8Array> | Uint8Array,
                options?: R2PutOptions,
              ) => {
                if (value instanceof Uint8Array) {
                  return bucket.put(key, value, options);
                }
                return (async () => {
                  const reader = value.getReader();
                  try {
                    const header = await reader.read();
                    if (header.done || header.value.byteLength !== 64) {
                      throw new Error("media_header_missing");
                    }
                    const pending = reader.read();
                    await source.readPending;
                    const reason = new Error("settled_provider_failure");
                    await reader.cancel(reason);
                    await Promise.allSettled([pending]);
                    if (outcome === "reject") throw reason;
                    return null;
                  } finally {
                    reader.releaseLock();
                  }
                })();
              };
            }
            const member = Reflect.get(bucket, property);
            return typeof member === "function" ? member.bind(bucket) : member;
          },
        }));
        const result = instance.uploadAppMedia(
          appUploadInput(target, source.stream, 2),
        );
        void result.catch(() => undefined);
        try {
          await source.cancelRequested;
          const readsAtCancel = source.readCount();
          expect(source.cancelCount()).toBe(1);
          expect(await observeSettlement(result, () => ({
            ...mediaLifecycleFacts(state.storage.sql),
            cancelCount: source.cancelCount(),
            readCount: source.readCount(),
          }))).toEqual({ status: "unsettled" });

          source.finishCancel();
          await expectRpcFailure(result, "media_outcome_unknown");
          expect(source.cancelCount()).toBe(1);
          expect(source.readCount()).toBe(readsAtCancel);
          expect(state.storage.sql.exec<{
            state: string;
            writer_may_exist: number;
          }>(
            `SELECT state,writer_may_exist FROM media_object_writes
             WHERE write_kind='PAYLOAD' ORDER BY created_at DESC LIMIT 1`,
          ).one()).toEqual({
            state: writeState,
            writer_may_exist: writerMayExist,
          });
          expect(state.storage.sql.exec<{ state: string }>(
            "SELECT state FROM media_actions ORDER BY created_at DESC LIMIT 1",
          ).one().state).toBe(actionState);
        } finally {
          source.finishCancel();
          await result.catch(() => undefined);
        }
      });
    },
  );

  it("retries an exact upload after a known initial-marker collision", async () => {
    const target = await appMediaTarget();
    await runInDurableObject(target.gateway.stub, async (instance, state) => {
      state.storage.sql.exec(
        `WITH RECURSIVE numbers(value) AS (
           SELECT 1 UNION ALL SELECT value + 1 FROM numbers WHERE value < ?
         ) INSERT INTO user_submissions
           (channel_id,client_message_id,content_hash,buffer_id,event_id,
            event_sequence,expires_at)
         SELECT ?,'retry-quota-' || value,'hash','buffer-' || value,
                'event-' || value,-value,? FROM numbers`,
        MAX_USER_SUBMISSIONS - 1,
        target.channelId,
        Date.now() + 60_000,
      );
      const actual = actualMediaBucket();
      const markerKeys: string[] = [];
      const knownCollisions = 6;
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
                markerKeys.push(key);
                if (markerKeys.length <= knownCollisions) {
                  return Promise.resolve(null);
                }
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
      const failed = state.storage.sql.exec<{
        media_id: string;
        created_at: number;
        expires_at: number;
        r2_key: string;
        physical_attempt_id: string;
      }>(
        `SELECT action.media_id,action.created_at,action.expires_at,
                object.r2_key,object.physical_attempt_id
         FROM media_actions AS action JOIN media_objects AS object
           ON object.media_id=action.media_id
         WHERE action.media_action_id=?`,
        input.media.mediaActionId,
      ).one();

      for (let collision = 1; collision < knownCollisions; collision += 1) {
        await expectRpcFailure(instance.uploadAppMedia({
          ...input,
          body: byteStream(Uint8Array.of(2)),
        }), "media_outcome_unknown");
      }

      const retried = await instance.uploadAppMedia({
        ...input,
        body: byteStream(Uint8Array.of(2)),
      });

      expect(retried).toMatchObject({
        first: false,
        status: {
          mediaActionId: input.media.mediaActionId,
          mediaId: failed.media_id,
          state: "ready",
        },
      });
      expect(markerKeys).toHaveLength(knownCollisions + 1);
      expect(new Set(markerKeys).size).toBe(markerKeys.length);
      expect(deleteCalls).toBe(0);
      const successfulKey = markerKeys[markerKeys.length - 1]!;
      const successful = state.storage.sql.exec<{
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
      expect(successful).toMatchObject({
        created_at: failed.created_at,
        expires_at: failed.expires_at,
        r2_key: successfulKey,
      });
      expect(successful.physical_attempt_id)
        .not.toBe(failed.physical_attempt_id);
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM media_actions WHERE media_action_id=?",
        input.media.mediaActionId,
      ).one().count).toBe(1);
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM user_submissions",
      ).one().count).toBe(MAX_USER_SUBMISSIONS - 1);
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(DISTINCT r2_key) AS count FROM media_object_writes
         WHERE media_id=?`,
        failed.media_id,
      ).one().count).toBe(1);
    });
  });

  it("records a fulfilled marker before rejecting a lifecycle change", async () => {
    const target = await appMediaTarget();
    await runInDurableObject(target.gateway.stub, async (instance, state) => {
      const actual = actualMediaBucket();
      let markEntered: () => void = () => undefined;
      let releasePut: () => void = () => undefined;
      const entered = new Promise<void>((resolve) => {
        markEntered = resolve;
      });
      const held = new Promise<void>((resolve) => {
        releasePut = resolve;
      });
      let putCalls = 0;
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "put") {
            return async (
              key: string,
              value: ReadableStream<Uint8Array> | Uint8Array,
              options?: R2PutOptions,
            ) => {
              putCalls += 1;
              if (value instanceof Uint8Array) {
                markEntered();
                await held;
                return {
                  key,
                  etag: "known-marker-after-lifecycle-change",
                  size: value.byteLength,
                } as R2Object;
              }
              return bucket.put(key, value, options);
            };
          }
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
      const input = appUploadInput(target, byteStream(Uint8Array.of(2)), 1);
      const result = instance.uploadAppMedia(input);
      let originalSettled = false;
      void result.then(
        () => {
          originalSettled = true;
        },
        () => {
          originalSettled = true;
        },
      );
      void result.catch(() => undefined);
      try {
        await entered;
        const heldFacts = state.storage.sql.exec<{
          action_state: string;
          object_state: string;
          r2_key: string;
          write_state: string;
          writer_may_exist: number;
        }>(
          `SELECT action.state AS action_state,object.state AS object_state,
                  object.r2_key,write.state AS write_state,
                  write.writer_may_exist
           FROM media_actions AS action JOIN media_objects AS object
             ON object.media_id=action.media_id
           JOIN media_object_writes AS write
             ON write.media_id=object.media_id AND write.r2_key=object.r2_key
            AND write.write_kind='INITIAL_MARKER'
           WHERE action.media_action_id=?`,
          input.media.mediaActionId,
        ).one();
        expect(heldFacts).toEqual({
          action_state: "in_progress",
          object_state: "PREPARING",
          r2_key: expect.any(String),
          write_state: "IN_PROGRESS",
          writer_may_exist: 1,
        });

        let replayPulls = 0;
        const replayBody = new ReadableStream<Uint8Array>({
          pull(controller) {
            replayPulls += 1;
            controller.enqueue(Uint8Array.of(2));
            controller.close();
          },
        }, { highWaterMark: 0 });
        const replay = await instance.uploadAppMedia({
          ...input,
          body: replayBody,
        });
        expect(replay).toMatchObject({
          first: false,
          status: {
            mediaActionId: input.media.mediaActionId,
            state: "in_progress",
          },
        });
        expect(replayPulls).toBe(0);
        expect(putCalls).toBe(1);
        expect(originalSettled).toBe(false);
        expect(state.storage.sql.exec<{
          action_state: string;
          object_state: string;
          r2_key: string;
          write_state: string;
          writer_may_exist: number;
        }>(
          `SELECT action.state AS action_state,object.state AS object_state,
                  object.r2_key,write.state AS write_state,
                  write.writer_may_exist
           FROM media_actions AS action JOIN media_objects AS object
             ON object.media_id=action.media_id
           JOIN media_object_writes AS write
             ON write.media_id=object.media_id AND write.r2_key=object.r2_key
            AND write.write_kind='INITIAL_MARKER'
           WHERE action.media_action_id=?`,
          input.media.mediaActionId,
        ).one()).toEqual(heldFacts);

        state.storage.sql.exec(
          "UPDATE gateway_meta SET revision=revision+1 WHERE singleton=1",
        );
        releasePut();
        await expectRpcFailure(result, "account_access_denied");
      } finally {
        releasePut();
        await result.catch(() => undefined);
      }
      expect(putCalls).toBe(1);

      expect(state.storage.sql.exec<{
        action_state: string;
        object_state: string;
        r2_etag: string | null;
        write_state: string;
        result_etag: string | null;
        result_size: number | null;
        writer_may_exist: number;
        payload_writes: number;
      }>(
        `SELECT action.state AS action_state,object.state AS object_state,
                object.r2_etag,write.state AS write_state,
                write.result_etag,write.result_size,write.writer_may_exist,
                (SELECT COUNT(*) FROM media_object_writes AS payload
                 WHERE payload.media_id=object.media_id
                   AND payload.write_kind='PAYLOAD') AS payload_writes
         FROM media_actions AS action JOIN media_objects AS object
           ON object.media_id=action.media_id
         JOIN media_object_writes AS write
           ON write.media_id=object.media_id AND write.r2_key=object.r2_key
          AND write.write_kind='INITIAL_MARKER'
         WHERE action.media_action_id=?`,
        input.media.mediaActionId,
      ).one()).toEqual({
        action_state: "cleanup_pending",
        object_state: "PREPARING",
        r2_etag: "known-marker-after-lifecycle-change",
        write_state: "SETTLED",
        result_etag: "known-marker-after-lifecycle-change",
        result_size: expect.any(Number),
        writer_may_exist: 0,
        payload_writes: 0,
      });
    });
  });

  it("retries exact bytes after a known owned-payload collision", async () => {
    const target = await appMediaTarget();
    await runInDurableObject(target.gateway.stub, async (instance, state) => {
      const actual = actualMediaBucket();
      const publishingKeys: string[] = [];
      let payloadCalls = 0;
      let deleteCalls = 0;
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
                publishingKeys.push(key);
                if (payloadCalls === 1) return Promise.resolve(null);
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
      const failed = state.storage.sql.exec<{
        action_state: string;
        object_state: string;
        created_at: number;
        expires_at: number;
        r2_key: string;
        physical_attempt_id: string;
      }>(
        `SELECT action.state AS action_state,object.state AS object_state,
                action.created_at,action.expires_at,object.r2_key,
                object.physical_attempt_id
         FROM media_actions AS action JOIN media_objects AS object
           ON object.media_id=action.media_id
         WHERE action.media_action_id=?`,
        input.media.mediaActionId,
      ).one();
      expect(failed).toMatchObject({
        action_state: "retryable",
        object_state: "FENCED",
      });
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_links
         WHERE media_id=(SELECT media_id FROM media_actions
           WHERE media_action_id=?) AND link_kind='prepared_action'`,
        input.media.mediaActionId,
      ).one().count).toBe(1);

      let rejectedBodyPulls = 0;
      const rejectedBody = new ReadableStream<Uint8Array>({
        pull(controller) {
          rejectedBodyPulls += 1;
          controller.enqueue(Uint8Array.of(2));
          controller.close();
        },
      }, { highWaterMark: 0 });
      await expectRpcFailure(instance.uploadAppMedia({
        ...input,
        media: { ...input.media, filename: "different.bin" },
        body: rejectedBody,
      }), "media_action_conflict");
      expect(rejectedBodyPulls).toBe(0);

      const retried = await instance.uploadAppMedia({
        ...input,
        body: byteStream(Uint8Array.of(2)),
      });
      expect(retried).toMatchObject({
        first: false,
        status: {
          mediaActionId: input.media.mediaActionId,
          state: "ready",
        },
      });
      expect(payloadCalls).toBe(2);
      expect(publishingKeys).toHaveLength(2);
      expect(publishingKeys[1]).not.toBe(publishingKeys[0]);
      expect(deleteCalls).toBe(0);

      const current = state.storage.sql.exec<{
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
      expect(current).toMatchObject({
        created_at: failed.created_at,
        expires_at: failed.expires_at,
        r2_key: publishingKeys[1],
      });
      expect(current.physical_attempt_id)
        .not.toBe(failed.physical_attempt_id);
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(DISTINCT r2_key) AS count FROM media_object_writes
         WHERE media_id=(SELECT media_id FROM media_actions
           WHERE media_action_id=?)`,
        input.media.mediaActionId,
      ).one().count).toBe(2);
    });
  });

  it.each([
    ["count", 1, 3],
    ["bytes", Math.floor(MAX_UNREFERENCED_MEDIA_BYTES / 3) + 1, 1],
  ] as const)(
    "charges retired marker-only chains against unreferenced %s admission",
    async (_limit, plaintextSize, retiredKeys) => {
      const target = await appMediaTarget();
      await runInDurableObject(target.gateway.stub, async (instance, state) => {
        const bytes = new Uint8Array(plaintextSize);
        bytes.fill(2);
        const digest = Array.from(new Uint8Array(await crypto.subtle.digest(
          "SHA-256",
          bytes,
        )), (value) => value.toString(16).padStart(2, "0")).join("");
        const baseInput = appUploadInput(
          target,
          byteStream(bytes),
          plaintextSize,
        );
        const seedInput = {
          ...baseInput,
          media: { ...baseInput.media, declaredSha256: digest },
        };
        const uploaded = await instance.uploadAppMedia(seedInput);
        expect(uploaded.status.state).toBe("ready");
        const object = state.storage.sql.exec<{
          media_id: string;
          r2_key: string;
        }>(
          "SELECT media_id,r2_key FROM media_objects WHERE media_action_id=?",
          seedInput.media.mediaActionId,
        ).one();
        for (let index = 0; index < retiredKeys; index += 1) {
          state.storage.sql.exec(
            `INSERT INTO media_object_writes
             (write_id,media_id,r2_key,write_kind,state,condition_etag,
              result_etag,result_size,writer_may_exist,qualification_id,
              lifecycle_revision,object_revision,created_at,settled_at)
             SELECT ?,?,?, 'INITIAL_MARKER','SETTLED',NULL,?,1,0,
                    qualification_id,lifecycle_revision,object_revision,?,?
             FROM media_object_writes WHERE media_id=? LIMIT 1`,
            crypto.randomUUID(),
            object.media_id,
            `retired-owned-${index}-${crypto.randomUUID()}`,
            `retired-etag-${index}`,
            Date.now(),
            Date.now(),
            object.media_id,
          );
        }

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
        let bodyPulls = 0;
        const rejectedBody = new ReadableStream<Uint8Array>({
          pull(controller) {
            bodyPulls += 1;
            controller.enqueue(bytes);
            controller.close();
          },
        }, { highWaterMark: 0 });
        const rejectedBase = appUploadInput(
          target,
          rejectedBody,
          plaintextSize,
        );
        await expectRpcFailure(instance.uploadAppMedia({
          ...rejectedBase,
          media: { ...rejectedBase.media, declaredSha256: digest },
        }), "media_quota_exceeded");
        expect(bodyPulls).toBe(0);
        expect(puts).toBe(0);
        expect(deletes).toBe(0);
        expect(state.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM media_actions",
        ).one().count).toBe(1);
        expect(state.storage.sql.exec<{ count: number }>(
          `SELECT COUNT(DISTINCT r2_key) AS count FROM media_object_writes
           WHERE media_id=?`,
          object.media_id,
        ).one().count).toBe(retiredKeys + 1);
      });
    },
    20_000,
  );
});


describe("media settlement diagnostics", () => {
  it.each([
    ["resolved pending", () => Promise.resolve("pending"), {
      status: "fulfilled", value: "pending",
    }],
    ["rejected with a code", () => Promise.reject(Object.assign(
      new TypeError("control admission failed"), { code: "media_admission_busy" },
    )), {
      status: "rejected",
      reason: { name: "TypeError", code: "media_admission_busy", message: "control admission failed" },
    }],
    ["rejected with a message code", () => Promise.reject(new Error("media_outcome_unknown")), {
      status: "rejected",
      reason: { name: "Error", code: null, message: "media_outcome_unknown" },
    }],
  ] as const)("fails with outcome and state for %s", async (_name, promise, settlement) => {
    const state = { backlog: 1, headCalls: 0, controlsInProgress: 2 };
    await expect(async () => {
      expect(await observeSettlement(promise(), () => ({ ...state })))
        .toEqual({ status: "unsettled" });
    }).rejects.toMatchObject({
      actual: { ...settlement, state },
      expected: { status: "unsettled" },
    });
  });

  it("does not snapshot an unsettled promise or its later settlement", async () => {
    let release: () => void = () => undefined;
    const original = new Promise<void>((resolve) => { release = resolve; });
    const snapshot = vi.fn();
    try {
      expect(await observeSettlement(original, snapshot)).toEqual({ status: "unsettled" });
      expect(snapshot).not.toHaveBeenCalled();
    } finally {
      release();
      await original;
    }
    expect(snapshot).not.toHaveBeenCalled();
    expect(vi.isFakeTimers()).toBe(false);
  });

  it.each(["throw", "reject"])("preserves the settlement if its snapshot fails via %s", async (mode) => {
    const failure = new Error("snapshot_unavailable");
    expect(await observeSettlement(Promise.resolve("pending"), () => {
      if (mode === "throw") throw failure;
      return Promise.reject(failure);
    })).toEqual({
      status: "fulfilled",
      value: "pending",
      snapshotFailure: {
        status: "rejected",
        reason: { name: "Error", code: null, message: "snapshot_unavailable" },
      },
    });
  });
});