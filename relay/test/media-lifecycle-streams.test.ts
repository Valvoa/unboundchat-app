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

  it("keeps two upload slots held until delayed cancellation really ends", async (ctx) =>
    withOwnedMediaFixture(ctx, () => runHeldUploadSlotFixture(ctx.signal)));

  it("joins both original uploads after cancellation at their held body entries", async (ctx) =>
    withOwnedMediaFixture(ctx, async () => {
      const cutoff = new AbortController();
      const reason = new Error("held_upload_fixture_cutoff");
      const signal = AbortSignal.any([ctx.signal, cutoff.signal]);
      await expect(runHeldUploadSlotFixture(
        signal,
        () => cutoff.abort(reason),
      )).rejects.toBe(reason);
      ctx.signal.throwIfAborted();
      // Genuine HTTP upload shares the isolate's original stream admission.
      // Both held cancellations must join before this successor is admitted.
      const successor = await stockDownloadTarget();
      ctx.signal.throwIfAborted();
      const response = await stockDownload(successor);
      expect(response.status).toBe(200);
      expect(new Uint8Array(await response.arrayBuffer())).toEqual(
        new TextEncoder().encode("download lifecycle bytes"),
      );
    }));

  it.each([
    ["a mismatched stored size", "size"],
    ["envelope setup throws", "envelope"],
  ] as const)(
    "cancels and joins the R2 body when %s",
    async (_name, failure) => {
      const target = await stockDownloadTarget();
      await runInDurableObject(target.gateway.stub, (instance, state) => {
        const object = state.storage.sql.exec<{
          r2_key: string;
          r2_etag: string;
          encoded_size: number;
        }>(
          "SELECT r2_key,r2_etag,encoded_size FROM media_objects WHERE media_id=?",
          target.mediaId,
        ).one();
        const returnedSize = object.encoded_size + 1;
        if (failure === "envelope") {
          state.storage.sql.exec(
            "UPDATE media_objects SET encoded_size=? WHERE media_id=?",
            returnedSize,
            target.mediaId,
          );
        }
        let finishCancel: () => void = () => undefined;
        let markCancel: () => void = () => undefined;
        const cancelRequested = new Promise<void>((resolve) => {
          markCancel = resolve;
        });
        const cancelFinished = new Promise<void>((resolve) => {
          finishCancel = resolve;
        });
        Reflect.set(instance, "testDownloadSetupCancelRequested", cancelRequested);
        Reflect.set(instance, "testFinishDownloadSetupCancel", finishCancel);
        Reflect.set(instance, "testDownloadSetupCancelCount", 0);
        instance.testSetMediaBucket({
          async get() {
            const body = new ReadableStream<Uint8Array>({
              async cancel() {
                const count = Reflect.get(
                  instance,
                  "testDownloadSetupCancelCount",
                );
                Reflect.set(
                  instance,
                  "testDownloadSetupCancelCount",
                  typeof count === "number" ? count + 1 : 1,
                );
                markCancel();
                await cancelFinished;
              },
            });
            return {
              key: object.r2_key,
              etag: object.r2_etag,
              size: returnedSize,
              body,
            } as unknown as R2ObjectBody;
          },
        } as unknown as R2Bucket);
      });
      const pending = stockDownload(target);
      try {
        await waitForInstancePromise(
          target,
          "testDownloadSetupCancelRequested",
        );
        expect(await observeSettlement(pending, () => runInDurableObject(
          target.gateway.stub,
          (instance, state) => ({
            ...mediaLifecycleFacts(state.storage.sql),
            cancelCount: Reflect.get(instance, "testDownloadSetupCancelCount"),
          }),
        ))).toEqual({ status: "unsettled" });
        expect(await instanceNumber(
          target,
          "testDownloadSetupCancelCount",
        )).toBe(1);
        await runInDurableObject(target.gateway.stub, (instance) => {
          const finish = Reflect.get(instance, "testFinishDownloadSetupCancel");
          if (typeof finish !== "function") {
            throw new Error("download_setup_cancel_release_missing");
          }
          finish();
        });
        expect((await pending).status).toBe(failure === "envelope" ? 422 : 404);
        expect(await instanceNumber(
          target,
          "testDownloadSetupCancelCount",
        )).toBe(1);
      } finally {
        await runInDurableObject(target.gateway.stub, (instance, state) => {
          const finish = Reflect.get(instance, "testFinishDownloadSetupCancel");
          if (typeof finish === "function") finish();
          if (failure === "envelope") {
            state.storage.sql.exec(
              "UPDATE media_objects SET encoded_size=encoded_size-1 WHERE media_id=?",
              target.mediaId,
            );
          }
          instance.testSetMediaBucket(actualMediaBucket());
        });
        await pending.catch(() => undefined);
      }
      const retry = await stockDownload(target);
      expect(retry.status).toBe(200);
      await retry.body?.cancel();
    },
  );

  it.each([
    ["throws", "throw"],
    ["returns no body", "bodyless"],
  ] as const)("releases its download slot when R2 %s", async (_name, mode) => {
    const target = await stockDownloadTarget();
    await runInDurableObject(target.gateway.stub, (instance, state) => {
      const object = state.storage.sql.exec<{
        r2_key: string;
        r2_etag: string;
        encoded_size: number;
      }>(
        "SELECT r2_key,r2_etag,encoded_size FROM media_objects WHERE media_id=?",
        target.mediaId,
      ).one();
      instance.testSetMediaBucket({
        async get() {
          if (mode === "throw") throw new Error("r2_get_failed");
          return {
            key: object.r2_key,
            etag: object.r2_etag,
            size: object.encoded_size,
          } as R2Object;
        },
      } as unknown as R2Bucket);
    });
    const failed = await stockDownload(target);
    expect(failed.status).toBe(mode === "bodyless" ? 404 : 503);
    await runInDurableObject(target.gateway.stub, (instance) => {
      instance.testSetMediaBucket(actualMediaBucket());
    });
    const retries = await Promise.all([
      stockDownload(target),
      stockDownload(target),
    ]);
    expect(retries.map((response) => response.status)).toEqual([200, 200]);
    await Promise.all(retries.map((response) => response.body?.cancel()));
  });

  it("rejects a pre-aborted download before any R2 work", async () => {
    const target = await stockDownloadTarget();
    await installCountedStockDownload(target);
    try {
      const controller = new AbortController();
      controller.abort("test_pre_abort");
      const response = await stockGatewayDownload(target, controller.signal);
      expect(response.status).toBe(404);
      expect(await response.json()).toEqual({ error: "media_not_found" });
      expect(await stockDownloadProviderCounts(target)).toEqual({
        gets: 0,
        reads: 0,
      });

      const normal = await stockGatewayDownload(target);
      expect(normal.status).toBe(200);
      expect(new Uint8Array(await normal.arrayBuffer())).toEqual(
        new TextEncoder().encode("download lifecycle bytes"),
      );
      const counts = await stockDownloadProviderCounts(target);
      expect(counts.gets).toBe(1);
      expect(counts.reads).toBeGreaterThan(0);
    } finally {
      await restoreStockDownloadBucket(target);
    }
  });

  it("rejects an abort held at metadata before any R2 work", async () => {
    const target = await stockDownloadTarget();
    await installCountedStockDownload(target);
    const controller = new AbortController();
    await target.gateway.stub.testArmCryptoBarrier("decrypt");
    const pending = stockGatewayDownload(target, controller.signal);
    void pending.catch(() => undefined);
    try {
      await target.gateway.stub.testWaitForCryptoBarrier();
      controller.abort("test_metadata_abort");
      await target.gateway.stub.testReleaseCryptoBarrier();
      const response = await pending;
      expect(response.status).toBe(404);
      expect(await response.json()).toEqual({ error: "media_not_found" });
      expect(await stockDownloadProviderCounts(target)).toEqual({
        gets: 0,
        reads: 0,
      });

      const normal = await stockGatewayDownload(target);
      expect(normal.status).toBe(200);
      expect(new Uint8Array(await normal.arrayBuffer())).toEqual(
        new TextEncoder().encode("download lifecycle bytes"),
      );
      const counts = await stockDownloadProviderCounts(target);
      expect(counts.gets).toBe(1);
      expect(counts.reads).toBeGreaterThan(0);
    } finally {
      controller.abort("test_cleanup");
      await target.gateway.stub.testReleaseCryptoBarrier();
      await pending.catch(() => undefined);
      await restoreStockDownloadBucket(target);
    }
  });

  it.for(["get", "read"] as const)(
    "keeps download slots through an aborted pending R2 %s and slow cancel",
    async (mode, ctx) => withOwnedMediaFixture(ctx, async () => {
      const targets = await threeStockDownloadTargets(ctx.signal);
      joinedFixtureValues(await Promise.allSettled(targets.slice(0, 2).map((target) =>
        installHeldStockDownload(target, mode))), "held_download_installation_failure");
      ctx.signal.throwIfAborted();
      const controllers = [new AbortController(), new AbortController()];
      const pending = targets.slice(0, 2).map((target, index) =>
        stockDownload(target, controllers[index]!.signal));
      const ownedOutcomes = pending.map((request) => Promise.allSettled([request]));
      const primaryFailures: unknown[] = [];
      try {
        await Promise.all(targets.slice(0, 2).map((target) =>
          waitForInstanceFlag(
            target,
            mode === "get" ? "testDownloadGetStarted" : "testDownloadReadStarted",
          )));
        ctx.signal.throwIfAborted();
        controllers.forEach((controller) => controller.abort("test_reset"));
        expect((await stockDownload(targets[2]!)).status).toBe(429);
        ctx.signal.throwIfAborted();
        if (mode === "get") {
          await Promise.all(targets.slice(0, 2).map(releaseHeldStockGet));
        }
        await Promise.all(targets.slice(0, 2).map((target) =>
          waitForInstanceFlag(target, "testDownloadCancelStarted")));
        expect((await stockDownload(targets[2]!)).status).toBe(429);
        ctx.signal.throwIfAborted();
        await Promise.all(targets.slice(0, 2).map(releaseHeldStockCancel));
        await Promise.all(targets.slice(0, 2).map((target) =>
          waitForInstanceFlag(target, "testDownloadCancelFinished")));
        // Join the actual downloads after provider cancellation, before asking
        // for a new admission slot.
        await Promise.all(ownedOutcomes);
        ctx.signal.throwIfAborted();
        const cleanup = await Promise.all(targets.slice(0, 2).map((target) =>
          runInDurableObject(target.gateway.stub, (instance) => ({
            cancelCount: requiredInstanceNumber(
              instance,
              "testDownloadCancelCount",
            ),
            cancelCompletionCount: requiredInstanceNumber(
              instance,
              "testDownloadCancelCompletionCount",
            ),
            pullCompletionCount: requiredInstanceNumber(
              instance,
              "testDownloadPullCompletionCount",
            ),
            pullFinished: Reflect.get(
              instance,
              "testDownloadPullFinished",
            ),
            pullResourcesReleased: Reflect.get(
              instance,
              "testDownloadPullResourcesReleased",
            ),
            cancelFinished: Reflect.get(
              instance,
              "testDownloadCancelFinished",
            ),
          }))));
        expect(cleanup).toEqual([0, 1].map(() => ({
          cancelCount: 1,
          cancelCompletionCount: 1,
          pullCompletionCount: mode === "read" ? 1 : 0,
          pullFinished: mode === "read",
          pullResourcesReleased: true,
          cancelFinished: true,
        })));
        ctx.signal.throwIfAborted();
        const accepted = await stockDownload(targets[2]!);
        expect(accepted.status).toBe(200);
        await accepted.body?.cancel();
      } catch (error) {
        primaryFailures.push(error);
        throw error;
      } finally {
        controllers.forEach((controller) => controller.abort("test_cleanup"));
        await joinHeldControlOwners(
          targets.slice(0, 2).flatMap((target) => [
            () => releaseHeldStockGet(target),
            () => releaseHeldStockCancel(target),
          ]),
          [],
          primaryFailures,
          [],
          async () => {
            const flagOutcomes = await Promise.allSettled(targets.slice(0, 2).map((target) =>
              waitForInstanceFlag(target, "testDownloadCancelFinished")));
            const responses = (await Promise.all(ownedOutcomes)).flat();
            const requestChecks = await Promise.allSettled(responses.map((result, index) =>
              Promise.resolve().then(() => {
                if (result.status === "rejected") {
                  try {
                    expect(controllers[index]!.signal.reason).toBe("test_reset");
                    if (mode === "get") {
                      expect(result.reason).toBeInstanceOf(Error);
                      expect(result.reason).toMatchObject({ name: "Error", message: "test_reset" });
                    } else {
                      expect(result.reason).toBe("test_reset");
                    }
                  } catch (error) {
                    throw new AggregateError([result.reason, error], "held_download_abort_request_mismatch");
                  }
                } else {
                  expect(mode).toBe("read");
                  expect(result.value.status).toBe(200);
                }
              })));
            const cleanup = await Promise.allSettled(responses.map((result) =>
              result.status === "fulfilled" && result.value.body !== null
                ? result.value.body.cancel()
                : Promise.resolve()));
            const bodyChecks = await Promise.allSettled(cleanup.map((result, index) =>
              Promise.resolve().then(() => {
                if (result.status === "rejected") {
                  if (result.reason !== "test_reset") throw result.reason;
                  expect(controllers[index]!.signal.reason).toBe("test_reset");
                }
              })));
            const failures = [...flagOutcomes, ...requestChecks, ...bodyChecks].flatMap((outcome) =>
              outcome.status === "rejected" ? [outcome.reason] : []);
            if (failures.length !== 0) {
              throw new AggregateError(failures, "held_download_body_owner_failure");
            }
          },
        );
      }
    }),
  );

  it.each(["object", "action"] as const)(
    "rejects an expired %s before R2 without waiting for its alarm",
    async (expired) => {
      const target = await stockDownloadTarget();
      await runInDurableObject(target.gateway.stub, (instance, state) => {
        Reflect.set(instance, "testExpiredMediaGets", 0);
        state.storage.sql.exec(
          `UPDATE ${expired === "object" ? "media_objects" : "media_actions"}
           SET expires_at=? WHERE media_id=?`,
          Date.now() - 1,
          target.mediaId,
        );
        instance.testSetMediaBucket({
          async get() {
            const count = Reflect.get(instance, "testExpiredMediaGets");
            Reflect.set(
              instance,
              "testExpiredMediaGets",
              typeof count === "number" ? count + 1 : 1,
            );
            return null;
          },
        } as unknown as R2Bucket);
      });
      expect((await stockDownload(target)).status).toBe(404);
      expect(await instanceNumber(target, "testExpiredMediaGets")).toBe(0);
    },
  );

  it.each([
    ["a cancelled action", "action"],
    ["a terminal object", "object"],
  ] as const)("rejects %s before R2", async (_name, terminal) => {
    const target = await stockDownloadTarget();
    await runInDurableObject(target.gateway.stub, (instance, state) => {
      Reflect.set(instance, "testTerminalMediaGets", 0);
      if (terminal === "action") {
        state.storage.sql.exec(
          "UPDATE media_actions SET state='cancelled' WHERE media_id=?",
          target.mediaId,
        );
      } else {
        state.storage.sql.exec(
          "UPDATE media_objects SET state='DELETE_PENDING' WHERE media_id=?",
          target.mediaId,
        );
      }
      instance.testSetMediaBucket({
        async get() {
          const count = Reflect.get(instance, "testTerminalMediaGets");
          Reflect.set(
            instance,
            "testTerminalMediaGets",
            typeof count === "number" ? count + 1 : 1,
          );
          return null;
        },
      } as unknown as R2Bucket);
    });
    expect((await stockDownload(target)).status).toBe(404);
    expect(await instanceNumber(target, "testTerminalMediaGets")).toBe(0);
  });

  it.each([
    ["keeps streaming after an unreferenced object becomes referenced", "safe"],
    ["stops after the stored object identity is replaced", "replaced"],
  ] as const)("%s", async (_name, transition) => {
    const target = await stockDownloadTarget();
    await runInDurableObject(target.gateway.stub, (instance) => {
      const actual = actualMediaBucket();
      let release: () => void = () => undefined;
      const held = new Promise<void>((resolve) => {
        release = resolve;
      });
      Reflect.set(instance, "testReleaseStockTransitionGet", release);
      const markGetStarted = originalInstanceFlag(instance, "testStockTransitionGetStarted");
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "get") {
            return async (...args: Parameters<R2Bucket["get"]>) => {
              markGetStarted();
              await held;
              return Reflect.apply(bucket.get, bucket, args);
            };
          }
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
    });
    const pending = stockDownload(target);
    void pending.catch(() => undefined);
    try {
      await waitForInstanceFlag(target, "testStockTransitionGetStarted");
      await runInDurableObject(target.gateway.stub, (_instance, state) => {
        if (transition === "safe") {
          state.storage.sql.exec(
            `UPDATE media_objects SET state='READY_REFERENCED',revision=revision+1
             WHERE media_id=?`,
            target.mediaId,
          );
        } else {
          state.storage.sql.exec(
            `UPDATE media_objects SET physical_attempt_id=?,revision=revision+1
             WHERE media_id=?`,
            crypto.randomUUID(),
            target.mediaId,
          );
        }
      });
      await runInDurableObject(target.gateway.stub, (instance) => {
        const release = Reflect.get(instance, "testReleaseStockTransitionGet");
        if (typeof release === "function") release();
      });
      const response = await pending;
      if (transition === "safe") {
        expect(response.status).toBe(200);
        expect(new Uint8Array(await response.arrayBuffer())).toEqual(
          new TextEncoder().encode("download lifecycle bytes"),
        );
      } else {
        expect(response.status).toBe(404);
      }
    } finally {
      await runInDurableObject(target.gateway.stub, (instance) => {
        const release = Reflect.get(instance, "testReleaseStockTransitionGet");
        if (typeof release === "function") release();
      });
      await pending.catch(() => undefined);
    }
  });
});
