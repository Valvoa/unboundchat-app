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
import { afterEach, beforeEach, describe, expect, it, vi, type TestContext } from "vitest";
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

  it("keeps a backlog after eight controls while payload writers are full", async () => {
    const target = await appMediaTarget();
    const mediaActionIds: string[] = [];
    for (let index = 0; index < 4; index += 1) {
      mediaActionIds.push(await uploadReadyAppMedia(target));
    }

    await runInDurableObject(target.gateway.stub, (instance, state) => {
      state.storage.sql.exec(
        `UPDATE media_object_writes
         SET state='WRITE_UNKNOWN',writer_may_exist=1,result_etag=NULL,
             result_size=NULL,settled_at=NULL
         WHERE write_kind='INITIAL_MARKER'`,
      );
      state.storage.sql.exec(
        `UPDATE media_object_writes
         SET state='WRITE_UNKNOWN',writer_may_exist=1,result_etag=NULL,
             result_size=NULL,settled_at=NULL
         WHERE write_kind='PAYLOAD'`,
      );
      Reflect.set(instance, "testControlObservations", []);
      const actual = actualMediaBucket();
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "put") {
            return async () => {
              const observations = Reflect.get(
                instance,
                "testControlObservations",
              );
              if (!Array.isArray(observations)) {
                throw new Error("control_observations_missing");
              }
              observations.push(state.storage.sql.exec<{ count: number }>(
                `SELECT COUNT(*) AS count FROM media_object_writes
                 WHERE write_kind IN ('INITIAL_MARKER','TERMINAL_MARKER')
                   AND state IN ('IN_PROGRESS','WRITE_UNKNOWN')`,
              ).one().count);
              throw new Error("unknown_control_result");
            };
          }
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
    });

    const cancellations = [];
    for (const mediaActionId of mediaActionIds) {
      cancellations.push(await target.gateway.stub.cancelMediaAction(
        cancelInput({ ...target, mediaActionId }),
      ));
    }
    await runInDurableObject(target.gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE media_objects
         SET r2_etag='recorded-next-etag',revision=revision+1
         WHERE media_action_id=?`,
        mediaActionIds[0]!,
      );
    });
    const exhausted = await target.gateway.stub.cancelMediaAction(
      cancelInput({ ...target, mediaActionId: mediaActionIds[0]! }),
    );
    const exhaustedReplay = await target.gateway.stub.cancelMediaAction(
      cancelInput({ ...target, mediaActionId: mediaActionIds[0]! }),
    );
    const facts = await runInDurableObject(
      target.gateway.stub,
      (instance, state) => ({
        observations: [
          ...(Reflect.get(instance, "testControlObservations") as number[]),
        ],
        unknown: state.storage.sql.exec<{ count: number }>(
          `SELECT COUNT(*) AS count FROM media_object_writes
           WHERE write_kind IN ('INITIAL_MARKER','TERMINAL_MARKER')
             AND state='WRITE_UNKNOWN'
             AND writer_may_exist=1`,
        ).one().count,
        backlog: state.storage.sql.exec<{ count: number }>(
          `SELECT COUNT(*) AS count FROM media_object_writes
           WHERE write_kind='TERMINAL_MARKER' AND state='PREPARED'
             AND writer_may_exist=0`,
        ).one().count,
        unknownWriters: state.storage.sql.exec<{ count: number }>(
          `SELECT COUNT(*) AS count FROM media_object_writes
           WHERE write_kind='PAYLOAD' AND state='WRITE_UNKNOWN'
             AND writer_may_exist=1`,
        ).one().count,
      }),
    );
    expect(cancellations).toEqual(["pending", "pending", "pending", "pending"]);
    expect(exhausted).toBe("pending");
    expect(exhaustedReplay).toBe("pending");
    expect(facts.observations).toEqual([5, 6, 7, 8]);
    expect(facts.unknown).toBe(8);
    expect(facts.backlog).toBe(1);
    expect(facts.unknownWriters).toBe(4);
  });

  it("starts at most two unknown controls for one physical object key", async () => {
    const target = await readyAppMediaTarget();
    await installRejectingControlBucket(target);

    const first = await target.gateway.stub.cancelMediaAction(cancelInput(target));
    await reviseMediaObject(target, "second-recorded-etag");
    const second = await target.gateway.stub.cancelMediaAction(cancelInput(target));
    await reviseMediaObject(target, "third-recorded-etag");
    const third = await target.gateway.stub.cancelMediaAction(cancelInput(target));
    const replay = await target.gateway.stub.cancelMediaAction(cancelInput(target));
    const facts = await controlFacts(target);

    expect([first, second, third, replay]).toEqual([
      "pending",
      "pending",
      "pending",
      "pending",
    ]);
    expect(facts.observations).toEqual([1, 2]);
    expect(facts.unknown).toBe(2);
    expect(facts.backlog).toBe(1);
    expect(facts.total).toBe(3);
  });

  it("shares two actual control calls across gateways and keeps backlog idle", async (ctx) => withOwnedMediaFixture(ctx, async () => {
    const targets = await threeReadyAppMediaTargets(ctx.signal);
    const owners: Awaited<ReturnType<typeof heldCancel>>[] = [];
    const ownedOutcomes: Promise<PromiseSettledResult<unknown>[]>[] = [];
    const primaryFailures: unknown[] = [];
    try {
      for (const target of targets.slice(0, 2)) {
        const owner = await heldCancel(target, ctx.signal);
        owners.push(owner);
        ownedOutcomes.push(owner.outcomes);
        ctx.signal.throwIfAborted();
      }
      const first = owners[0]!;
      const second = owners[1]!;
      await Promise.all([
        waitForHeldControl(targets[0]!, first.result),
        waitForHeldControl(targets[1]!, second.result),
      ]);
      ctx.signal.throwIfAborted();
      const firstReplay = await targets[0]!.gateway.stub.cancelMediaAction(
        cancelInput(targets[0]!),
      );
      const rejected = await targets[2]!.gateway.stub.cancelMediaAction(
        cancelInput(targets[2]!),
      );
      const rejectedReplay = await targets[2]!.gateway.stub.cancelMediaAction(
        cancelInput(targets[2]!),
      );
      ctx.signal.throwIfAborted();
      const firstFacts = await heldControlFacts(targets[0]!);
      const rejectedFacts = await controlFacts(targets[2]!);
      expect(firstReplay).toBe("pending");
      expect(rejected).toBe("pending");
      expect(rejectedReplay).toBe("pending");
      expect(await observeSettlement(first.result, () => Promise.all(
        targets.map((target) => runInDurableObject(
          target.gateway.stub,
          (instance, state) => ({
            ...mediaLifecycleFacts(state.storage.sql),
            controlCalls: Reflect.get(instance, "testHeldMediaControlCalls"),
          }),
        )),
      ))).toEqual({ status: "unsettled" });
      expect(firstFacts).toEqual({ calls: 1, inProgress: 1, total: 1 });
      expect(rejectedFacts).toMatchObject({
        observations: [],
        unknown: 0,
        backlog: 1,
        total: 1,
      });

      await first.release();
      await first.result;
      expect(await targets[2]!.gateway.stub.cancelMediaAction(
        cancelInput(targets[2]!),
      )).toBe("cancelled");
    } catch (error) {
      primaryFailures.push(error);
      throw error;
    } finally {
      await joinHeldControlOwners(
        owners.map((owner) => owner.release),
        ownedOutcomes,
        primaryFailures,
      );
    }
    const terminal = await runInDurableObject(
      targets[2]!.gateway.stub,
      (_instance, state) =>
        state.storage.sql.exec<{ count: number; state: string }>(
          `SELECT COUNT(*) AS count,state FROM media_object_writes
           WHERE write_kind='TERMINAL_MARKER'`,
        ).one(),
    );
    expect(terminal).toEqual({ count: 1, state: "SETTLED" });
  }));

  it("runs only two actual controls inside one gateway", async () => {
    const target = await appMediaTarget();
    const mediaActionIds = [
      await uploadReadyAppMedia(target),
      await uploadReadyAppMedia(target),
      await uploadReadyAppMedia(target),
    ];
    await installHeldGatewayControlBucket(target);
    const ownedOutcomes: Promise<PromiseSettledResult<unknown>[]>[] = [];
    const primaryFailures: unknown[] = [];
    try {
      const first = Promise.resolve(target.gateway.stub.cancelMediaAction(cancelInput({
        ...target,
        mediaActionId: mediaActionIds[0]!,
      })));
      ownedOutcomes.push(Promise.allSettled([first]));
      const second = Promise.resolve(target.gateway.stub.cancelMediaAction(cancelInput({
        ...target,
        mediaActionId: mediaActionIds[1]!,
      })));
      ownedOutcomes.push(Promise.allSettled([second]));
      await waitForGatewayControls(target, 2, [first, second]);
      const third = await target.gateway.stub.cancelMediaAction(cancelInput({
        ...target,
        mediaActionId: mediaActionIds[2]!,
      }));
      const replay = await target.gateway.stub.cancelMediaAction(cancelInput({
        ...target,
        mediaActionId: mediaActionIds[2]!,
      }));
      const held = await gatewayControlFacts(target);
      expect(third).toBe("pending");
      expect(replay).toBe("pending");
      expect(held).toEqual({
        calls: 2,
        inProgress: 2,
        backlog: 1,
        total: 3,
      });

      await releaseHeldGatewayControls(target);
      expect(await first).toBe("cancelled");
      expect(await second).toBe("cancelled");
      expect(await target.gateway.stub.cancelMediaAction(cancelInput({
        ...target,
        mediaActionId: mediaActionIds[2]!,
      }))).toBe("cancelled");
    } catch (error) {
      primaryFailures.push(error);
      throw error;
    } finally {
      await joinHeldControlOwners(
        [() => releaseHeldGatewayControls(target)],
        ownedOutcomes,
        primaryFailures,
      );
    }
    expect(await gatewayControlFacts(target)).toEqual({
      calls: 3,
      inProgress: 0,
      backlog: 0,
      total: 3,
    });
  });

  it("reports control admission settlement instead of waiting for bucket entry", async (ctx) => withOwnedMediaFixture(ctx, async () => {
    const targets = await threeReadyAppMediaTargets(ctx.signal);
    const owners: Awaited<ReturnType<typeof heldCancel>>[] = [];
    const ownedOutcomes: Promise<PromiseSettledResult<unknown>[]>[] = [];
    const primaryFailures: unknown[] = [];
    let refusalBucketInstalled = false;
    let refusalStarted = false;
    try {
      for (const target of targets.slice(0, 2)) {
        const owner = await heldCancel(target, ctx.signal);
        owners.push(owner);
        ownedOutcomes.push(owner.outcomes);
        ctx.signal.throwIfAborted();
      }
      await Promise.all([
        waitForHeldControl(targets[0]!, owners[0]!.result),
        waitForHeldControl(targets[1]!, owners[1]!.result),
      ]);
      ctx.signal.throwIfAborted();
      await installHeldGatewayControlBucket(targets[2]!, true);
      refusalBucketInstalled = true;
      ctx.signal.throwIfAborted();
      const refused = Promise.resolve(targets[2]!.gateway.stub.cancelMediaAction(
        cancelInput(targets[2]!),
      ));
      ownedOutcomes.push(Promise.allSettled([refused]));
      refusalStarted = true;
      const refusal = await refused;
      ctx.signal.throwIfAborted();
      expect(refusal).toBe("pending");
      await expect(waitForGatewayControls(targets[2]!, 2, [refused]))
        .rejects.toThrow("held_gateway_controls_settled_before_start");
      expect(await gatewayControlFacts(targets[2]!)).toEqual({
        calls: 0,
        inProgress: 0,
        backlog: 1,
        total: 1,
      });
    } catch (error) {
      primaryFailures.push(error);
      throw error;
    } finally {
      // The refused RPC owns durable cancel debt. Its alarm may enter the
      // third bucket as soon as the other owners free an isolate slot.
      const thirdReleaseOutcomes = refusalBucketInstalled
        ? await Promise.allSettled([releaseHeldGatewayControls(targets[2]!)])
        : [];
      await joinHeldControlOwners(
        owners.map((owner) => owner.release),
        ownedOutcomes,
        primaryFailures,
        thirdReleaseOutcomes,
        refusalBucketInstalled ? async () => {
          if (!refusalStarted) {
            await joinObservedGatewayAlarms(targets[2]!, false);
            await runInDurableObject(targets[2]!.gateway.stub, (instance) => {
              instance.testSetMediaBucket(actualMediaBucket());
            });
            return;
          }
          await runDurableObjectAlarm(targets[2]!.gateway.stub);
          await joinObservedGatewayAlarms(targets[2]!);
          expect(await gatewayControlFacts(targets[2]!)).toEqual({
            calls: 1,
            inProgress: 0,
            backlog: 0,
            total: 1,
          });
          expect(await runInDurableObject(targets[2]!.gateway.stub, (_instance, state) => ({
            action: state.storage.sql.exec<{ state: string }>(
              "SELECT state FROM media_actions WHERE media_action_id=?",
              targets[2]!.mediaActionId,
            ).one().state,
            terminal: state.storage.sql.exec<{ state: string; writer_may_exist: number }>(
              "SELECT state,writer_may_exist FROM media_object_writes WHERE write_kind='TERMINAL_MARKER'",
            ).one(),
          }))).toEqual({
            action: "cancelled",
            terminal: { state: "SETTLED", writer_may_exist: 0 },
          });
        } : undefined,
      );
    }
  }));

  describe("unstarted HEAD backlog", () => {
    let target: Awaited<ReturnType<typeof appMediaTarget>>;
    let holderTargets: Awaited<ReturnType<typeof readyAppMediaTarget>>[];
    beforeEach(async (ctx) => withOwnedMediaFixture(ctx, async () => {
      // Enrollment and uploads must be ready before timing the held-control race.
      // Each setup keeps its own public enrollment and authority. Only the two
      // ready targets upload, fitting the original two stream/control slots.
      // Observe and join all originals before any unknown write or held control.
      const setups = await Promise.allSettled([
        appMediaTarget(),
        readyAppMediaTarget(),
        readyAppMediaTarget(),
      ] as const);
      const [targetSetup, firstHolderSetup, secondHolderSetup] = setups;
      if (targetSetup.status === "rejected" ||
          firstHolderSetup.status === "rejected" ||
          secondHolderSetup.status === "rejected") {
        throw new AggregateError(setups.flatMap((outcome) =>
          outcome.status === "rejected" ? [outcome.reason] : []),
        "head_fixture_independent_setup_failure");
      }
      target = targetSetup.value;
      holderTargets = [firstHolderSetup.value, secondHolderSetup.value];
    }));

    it("reuses an unstarted HEAD backlog after control capacity is available", async (ctx) => withOwnedMediaFixture(ctx, async () => {
      const startedAt = performance.now();
      const phases: Record<string, number> = {};
      let phase = "unknown_create";
      const markPhase = (next: string) => {
        phases[phase] = Math.round(performance.now() - startedAt);
        phase = next;
      };
      const reportAbort = () => console.log(JSON.stringify({
        code: "test.headRetry.aborted",
        phase,
        elapsedMs: Math.round(performance.now() - startedAt),
        phases,
      }));
      ctx.signal.addEventListener("abort", reportAbort, { once: true });
      ctx.onTestFinished(() => ctx.signal.removeEventListener("abort", reportAbort));
      const input = appUploadInput(target, byteStream(Uint8Array.of(2)), 1);
      const prepared = await runInDurableObject(
        target.gateway.stub,
        async (instance, state) => {
          const actual = actualMediaBucket();
          Reflect.set(instance, "testInitialCreateCalls", 0);
          Reflect.set(instance, "testUnstartedHeadCalls", 0);
          instance.testSetMediaBucket(new Proxy(actual, {
            get(bucket, property) {
              if (property === "put") {
                return async (
                  key: string,
                  value: ReadableStream<Uint8Array> | Uint8Array,
                  options?: R2PutOptions,
                ) => {
                  const calls = Reflect.get(instance, "testInitialCreateCalls");
                  if (typeof calls !== "number") {
                    throw new Error("initial_create_calls_missing");
                  }
                  Reflect.set(instance, "testInitialCreateCalls", calls + 1);
                  await bucket.put(key, value, options);
                  throw new Error("unknown_initial_create_result");
                };
              }
              if (property === "head") {
                return async (key: string) => {
                  const calls = Reflect.get(instance, "testUnstartedHeadCalls");
                  if (typeof calls !== "number") {
                    throw new Error("unstarted_head_calls_missing");
                  }
                  Reflect.set(instance, "testUnstartedHeadCalls", calls + 1);
                  return bucket.head(key);
                };
              }
              const member = Reflect.get(bucket, property);
              return typeof member === "function" ? member.bind(bucket) : member;
            },
          }));
          let errorMessage: string | null = null;
          try {
            await instance.uploadAppMedia(input);
          } catch (error) {
            errorMessage = error instanceof Error ? error.message : String(error);
          }
          return {
            errorMessage,
            calls: Reflect.get(instance, "testInitialCreateCalls"),
            actionState: state.storage.sql.exec<{ state: string }>(
              "SELECT state FROM media_actions WHERE media_action_id=?",
              input.media.mediaActionId,
            ).one().state,
            objectEtag: state.storage.sql.exec<{ r2_etag: string | null }>(
              "SELECT r2_etag FROM media_objects WHERE media_action_id=?",
              input.media.mediaActionId,
            ).one().r2_etag,
            initial: state.storage.sql.exec<{
              state: string;
              writer_may_exist: number;
            }>(
              `SELECT state,writer_may_exist FROM media_object_writes
               WHERE write_kind='INITIAL_MARKER'`,
            ).one(),
          };
        },
      );
      ctx.signal.throwIfAborted();
      expect(prepared).toEqual({
        errorMessage: "unknown_initial_create_result",
        calls: 1,
        actionState: "outcome_unknown",
        objectEtag: null,
        initial: { state: "WRITE_UNKNOWN", writer_may_exist: 1 },
      });
      const unknownTarget = {
        ...target,
        mediaActionId: input.media.mediaActionId,
      };

      const holders: Awaited<ReturnType<typeof heldCancel>>[] = [];
      const holderSettlements: Settlement[] = [];
      const ownedOutcomes: Promise<PromiseSettledResult<unknown>[]>[] = [];
      const primaryFailures: unknown[] = [];
      // Keep this ledger outside either DO instance so real eviction cannot lose
      // original alarm promises from the pre-eviction instance.
      const alarmOutcomes: Promise<PromiseSettledResult<void>[]>[] = [];
      const restoreAlarmObservers: (() => void)[] = [];
      const observeAlarm = (instance: { alarm(): Promise<void> }) => {
        const originalAlarm = instance.alarm;
        const forwardedAlarm = () => {
          const original = originalAlarm.call(instance);
          alarmOutcomes.push(Promise.allSettled([original]));
          return original;
        };
        restoreAlarmObservers.push(() => {
          if (Reflect.get(instance, "alarm") !== forwardedAlarm) {
            throw new Error("head_fixture_alarm_observer_changed");
          }
          Reflect.set(instance, "alarm", originalAlarm);
        });
        Reflect.set(instance, "alarm", forwardedAlarm);
      };
      let headInstalled = false;
      let retried: Promise<"cancelled" | "pending"> | null = null;
      try {
        markPhase("hold_controls");
        // Admit and retain the genuine observers before starting either hold.
        for (const originalTarget of [target, ...holderTargets]) {
          await runInDurableObject(originalTarget.gateway.stub, observeAlarm);
          ctx.signal.throwIfAborted();
        }
        for (const holderTarget of holderTargets) {
          const owner = await heldCancel(holderTarget);
          holders.push(owner);
          const index = holderSettlements.push({ status: "unsettled" }) - 1;
          void Promise.resolve(owner.result).then(
            (value) => { holderSettlements[index] = { status: "fulfilled", value }; },
            (reason) => { holderSettlements[index] = rejectedSettlement(reason); },
          );
          ownedOutcomes.push(Promise.allSettled([owner.result]));
          ctx.signal.throwIfAborted();
        }
        await Promise.all([
          waitForHeldControl(holderTargets[0]!, holders[0]!.result),
          waitForHeldControl(holderTargets[1]!, holders[1]!.result),
        ]);
        expect(await target.gateway.stub.cancelMediaAction(
          cancelInput(unknownTarget),
        )).toBe("pending");
        expect(await target.gateway.stub.cancelMediaAction(
          cancelInput(unknownTarget),
        )).toBe("pending");
        const beforeEviction = await runInDurableObject(
          target.gateway.stub,
          (instance, state) => ({
            headCalls: Reflect.get(instance, "testUnstartedHeadCalls"),
            head: state.storage.sql.exec<{
              write_id: string;
              state: string;
              writer_may_exist: number;
            }>(
              `SELECT write_id,state,writer_may_exist
               FROM media_object_writes WHERE write_kind='HEAD'
                 AND condition_etag IS NULL`,
            ).one(),
            headCount: state.storage.sql.exec<{ count: number }>(
              `SELECT COUNT(*) AS count FROM media_object_writes
               WHERE write_kind='HEAD'
                 AND condition_etag IS NULL`,
            ).one().count,
          }),
        );
        expect(beforeEviction).toMatchObject({
          headCalls: 0,
          head: { state: "PREPARED", writer_may_exist: 0 },
          headCount: 1,
        });

        markPhase("eviction");
        ctx.signal.throwIfAborted();
        await evictDurableObject(target.gateway.stub);
        ctx.signal.throwIfAborted();
        await runInDurableObject(target.gateway.stub, async (instance, state) => {
          observeAlarm(instance);
          const actual = actualMediaBucket();
          let release: () => void = () => undefined;
          const held = new Promise<void>((resolve) => {
            release = resolve;
          });
          let enterHead: () => void = () => undefined;
          const headStarted = new Promise<void>((resolve) => {
            enterHead = resolve;
          });
          Reflect.set(instance, "testReleaseHeldHead", release);
          Reflect.set(instance, "testRetriedHeadStarted", headStarted);
          Reflect.set(instance, "testRetriedHeadCalls", 0);
          Reflect.set(instance, "testRetriedPutConditions", []);
          instance.testSetMediaBucket(new Proxy(actual, {
            get(bucket, property) {
              if (property === "head") {
                return async (key: string) => {
                  const calls = Reflect.get(instance, "testRetriedHeadCalls");
                  if (typeof calls !== "number") {
                    throw new Error("retried_head_calls_missing");
                  }
                  Reflect.set(instance, "testRetriedHeadCalls", calls + 1);
                  if (calls + 1 === 1) enterHead();
                  await held;
                  const object = await bucket.head(key);
                  Reflect.set(instance, "testRetriedHeadEtag", object?.etag);
                  return object;
                };
              }
              if (property === "put") {
                return async (
                  key: string,
                  value: ReadableStream<Uint8Array> | Uint8Array,
                  options?: R2PutOptions,
                ) => {
                  const conditions = Reflect.get(
                    instance,
                    "testRetriedPutConditions",
                  );
                  if (!Array.isArray(conditions)) {
                    throw new Error("retried_put_conditions_missing");
                  }
                  conditions.push(options?.onlyIf);
                  Reflect.set(instance, "testHeadStateAtExactPut", state.storage.sql
                    .exec<{ state: string; result_etag: string | null }>(
                      `SELECT state,result_etag FROM media_object_writes
                       WHERE write_kind='HEAD'
                         AND condition_etag IS NULL`,
                    ).one());
                  return bucket.put(key, value, options);
                };
              }
              const member = Reflect.get(bucket, property);
              return typeof member === "function" ? member.bind(bucket) : member;
            },
          }));
          // Register the installed hold before any subsequent await can fail.
          headInstalled = true;
          ctx.signal.throwIfAborted();

          expect(await instance.cancelMediaAction(
            cancelInput(unknownTarget),
          )).toBe("pending");
          const afterEviction = {
            headCalls: Reflect.get(instance, "testRetriedHeadCalls"),
            head: state.storage.sql.exec<{
              write_id: string;
              state: string;
              writer_may_exist: number;
            }>(
              `SELECT write_id,state,writer_may_exist
               FROM media_object_writes WHERE write_kind='HEAD'
                 AND condition_etag IS NULL`,
            ).one(),
            headCount: state.storage.sql.exec<{ count: number }>(
              `SELECT COUNT(*) AS count FROM media_object_writes
               WHERE write_kind='HEAD'
                 AND condition_etag IS NULL`,
            ).one().count,
          };
          expect(afterEviction).toEqual({
            headCalls: 0,
            head: beforeEviction.head,
            headCount: 1,
          });

        });

        // Release the foreign gateway from its original test context, outside
        // either target callback; its stub cannot perform I/O in the target DO.
        markPhase("release_control");
        await holders[0]!.release();
        expect(await holders[0]!.result).toBe("cancelled");
        ctx.signal.throwIfAborted();
        await runInDurableObject(target.gateway.stub, async (instance, state) => {
          const headStarted = Reflect.get(instance, "testRetriedHeadStarted");
          if (!(headStarted instanceof Promise)) {
            throw new Error("retried_head_started_missing");
          }
          const release = Reflect.get(instance, "testReleaseHeldHead");
          if (typeof release !== "function") {
            throw new Error("held_head_release_missing");
          }
          // Returning one owner's result does not reserve its isolate-wide
          // credit across DO turns. Check real admission and start the HEAD in
          // the same synchronous turn, before another owner can take the slot.
          markPhase("admission");
          while (true) {
            ctx.signal.throwIfAborted();
            const releaseCapacity = acquireMediaControl(target.gateway.access.gatewayGeneration);
            if (releaseCapacity !== null) {
              releaseCapacity();
              retried = Promise.resolve(instance.cancelMediaAction(
                cancelInput(unknownTarget),
              ));
              break;
            }
            await new Promise<void>((resolve) => setTimeout(resolve, 0));
          }
          ownedOutcomes.push(Promise.allSettled([retried]));
          let settlement: Settlement = { status: "unsettled" };
          void retried.then(
            (value) => { settlement = { status: "fulfilled", value }; },
            (reason) => { settlement = rejectedSettlement(reason); },
          );
          ctx.signal.throwIfAborted();
          await Promise.race([
            headStarted,
            retried.then(() => {
              throw new Error("retried_head_settled_before_start");
            }),
          ]);
          ctx.signal.throwIfAborted();
          // The observed R2 entry is held until release, so this checks a causal
          // boundary rather than inferring ownership from an elapsed window.
          markPhase("held_head");
          expect(settlement).toEqual({ status: "unsettled" });
          const whileInProgress = {
            calls: Reflect.get(instance, "testRetriedHeadCalls") as number,
            inProgress: state.storage.sql.exec<{ count: number }>(
              `SELECT COUNT(*) AS count FROM media_object_writes
               WHERE write_kind='HEAD'
                 AND condition_etag IS NULL AND state='IN_PROGRESS'`,
            ).one().count,
          };
          expect(whileInProgress).toEqual({ calls: 1, inProgress: 1 });
          expect(await instance.cancelMediaAction(
            cancelInput(unknownTarget),
          )).toBe("pending");
          expect(Reflect.get(instance, "testRetriedHeadCalls")).toBe(1);

          release();
          expect(await retried).toBe("cancelled");
          expect(await instance.cancelMediaAction(
            cancelInput(unknownTarget),
          )).toBe("cancelled");
          const final = {
            headCalls: Reflect.get(instance, "testRetriedHeadCalls"),
            headEtag: Reflect.get(instance, "testRetriedHeadEtag"),
            putConditions: Reflect.get(instance, "testRetriedPutConditions"),
            headStateAtExactPut: Reflect.get(instance, "testHeadStateAtExactPut"),
            head: state.storage.sql.exec<{
              write_id: string;
              state: string;
              writer_may_exist: number;
              result_etag: string | null;
            }>(
              `SELECT write_id,state,writer_may_exist,result_etag
               FROM media_object_writes WHERE write_kind='HEAD'
                 AND condition_etag IS NULL`,
            ).one(),
            initial: state.storage.sql.exec<{
              count: number;
              state: string;
              writer_may_exist: number;
            }>(
              `SELECT COUNT(*) AS count,state,writer_may_exist
               FROM media_object_writes WHERE write_kind='INITIAL_MARKER'`,
            ).one(),
            cleanupControlCount: state.storage.sql.exec<{ count: number }>(
              `SELECT COUNT(*) AS count FROM media_object_writes
               WHERE write_kind IN ('HEAD','TERMINAL_MARKER')`,
            ).one().count,
            actionState: state.storage.sql.exec<{ state: string }>(
              "SELECT state FROM media_actions WHERE media_action_id=?",
              input.media.mediaActionId,
            ).one().state,
          };
          expect(final).toMatchObject({
            headCalls: 1,
            headEtag: expect.any(String),
            putConditions: [{ etagMatches: final.headEtag }],
            headStateAtExactPut: {
              state: "SETTLED",
              result_etag: final.headEtag,
            },
            head: {
              write_id: beforeEviction.head.write_id,
              state: "SETTLED",
              writer_may_exist: 0,
              result_etag: final.headEtag,
            },
            initial: {
              count: 1,
              state: "WRITE_UNKNOWN",
              writer_may_exist: 1,
            },
            cleanupControlCount: 2,
            actionState: "cancelled",
          });
        });
      } catch (error) {
        primaryFailures.push(error);
        throw error;
      } finally {
        markPhase("cleanup");
        const headReleaseOutcomes = headInstalled
          ? await Promise.allSettled([runInDurableObject(target.gateway.stub, (instance) => {
            const release = Reflect.get(instance, "testReleaseHeldHead");
            if (typeof release !== "function") {
              throw new Error("held_head_release_missing");
            }
            release();
          })]) : [];
        await joinHeldControlOwners(
          holders.map((holder) => holder.release),
          ownedOutcomes,
          primaryFailures,
          headReleaseOutcomes,
          async () => {
            const alarmFailures: unknown[] = [];
            let joined = 0;
            while (joined < alarmOutcomes.length) {
              const originalOwners = alarmOutcomes.slice(joined);
              joined = alarmOutcomes.length;
              for (const outcome of (await Promise.all(originalOwners)).flat()) {
                if (outcome.status === "rejected") alarmFailures.push(outcome.reason);
              }
            }
            // All forwarded original invocations have settled before restoring
            // their actual methods. No alarm is disabled, forced or rescheduled.
            for (const restore of restoreAlarmObservers) {
              try { restore(); } catch (error) { alarmFailures.push(error); }
            }
            const drainOutcomes = await Promise.allSettled(
              [target, ...holderTargets].map((originalTarget) =>
                runInDurableObject(originalTarget.gateway.stub, (instance) => {
                  expect(instance.drainOperation({
                    kind: "gateway",
                    ...originalTarget.gateway.access,
                  })).toMatchObject({ active: 0, unknown: 0, bounded: true });
                })),
            );
            for (const outcome of drainOutcomes) {
              if (outcome.status === "rejected") alarmFailures.push(outcome.reason);
            }
            if (alarmFailures.length !== 0) {
              throw new AggregateError(alarmFailures, "head_fixture_original_alarm_owner_failure");
            }
          },
        );
      }
    }));
  });

  it("keeps an unknown create through eviction, then records HEAD before CAS", async () => {
    const target = await appMediaTarget();
    const input = appUploadInput(target, byteStream(Uint8Array.of(2)), 1);
    const initial = await runInDurableObject(
      target.gateway.stub,
      async (instance, state) => {
        const actual = actualMediaBucket();
        Reflect.set(instance, "testUnknownCreateCalls", 0);
        instance.testSetMediaBucket(new Proxy(actual, {
          get(bucket, property) {
            if (property === "put") {
              return async (
                key: string,
                value: ReadableStream<Uint8Array> | Uint8Array,
                options?: R2PutOptions,
              ) => {
                const calls = Reflect.get(instance, "testUnknownCreateCalls");
                if (typeof calls !== "number") {
                  throw new Error("unknown_create_calls_missing");
                }
                Reflect.set(instance, "testUnknownCreateCalls", calls + 1);
                await bucket.put(key, value, options);
                throw new Error("unknown_create_result");
              };
            }
            const member = Reflect.get(bucket, property);
            return typeof member === "function" ? member.bind(bucket) : member;
          },
        }));
        let errorMessage: string | null = null;
        try {
          await instance.uploadAppMedia(input);
        } catch (error) {
          errorMessage = error instanceof Error ? error.message : String(error);
        }
        return {
          errorMessage,
          calls: Reflect.get(instance, "testUnknownCreateCalls"),
          write: state.storage.sql.exec<{
            state: string;
            writer_may_exist: number;
          }>(
            `SELECT state,writer_may_exist FROM media_object_writes
             WHERE write_kind='INITIAL_MARKER'`,
          ).one(),
        };
      },
    );
    expect(initial).toEqual({
      errorMessage: "unknown_create_result",
      calls: 1,
      write: { state: "WRITE_UNKNOWN", writer_may_exist: 1 },
    });

    await evictDurableObject(target.gateway.stub);

    await runInDurableObject(target.gateway.stub, (instance, state) => {
      const actual = actualMediaBucket();
      Reflect.set(instance, "testHeadCalls", 0);
      Reflect.set(instance, "testTerminalCalls", 0);
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "head") {
            return async (key: string) => {
              const calls = Reflect.get(instance, "testHeadCalls");
              if (typeof calls !== "number") {
                throw new Error("head_calls_missing");
              }
              Reflect.set(instance, "testHeadCalls", calls + 1);
              Reflect.set(instance, "testHeadStateAtCall", state.storage.sql.exec<{
                state: string;
                writer_may_exist: number;
              }>(
                `SELECT state,writer_may_exist FROM media_object_writes
                 WHERE write_kind='HEAD' AND condition_etag IS NULL
                 ORDER BY created_at DESC LIMIT 1`,
              ).one());
              return bucket.head(key);
            };
          }
          if (property === "put") {
            return async (
              _key: string,
              _value: ReadableStream<Uint8Array> | Uint8Array,
              options?: R2PutOptions,
            ) => {
              const calls = Reflect.get(instance, "testTerminalCalls");
              if (typeof calls !== "number") {
                throw new Error("terminal_calls_missing");
              }
              Reflect.set(instance, "testTerminalCalls", calls + 1);
              Reflect.set(instance, "testTerminalCondition", options?.onlyIf);
              return null;
            };
          }
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
    });

    const cancelled = await target.gateway.stub.cancelMediaAction(cancelInput({
      ...target,
      mediaActionId: input.media.mediaActionId,
    }));
    const facts = await runInDurableObject(
      target.gateway.stub,
      (instance, state) => ({
        headCalls: Reflect.get(instance, "testHeadCalls"),
        terminalCalls: Reflect.get(instance, "testTerminalCalls"),
        headStateAtCall: Reflect.get(instance, "testHeadStateAtCall"),
        terminalCondition: Reflect.get(instance, "testTerminalCondition"),
        observed: state.storage.sql.exec<{
          state: string;
          writer_may_exist: number;
          result_etag: string | null;
        }>(
          `SELECT state,writer_may_exist,result_etag
           FROM media_object_writes WHERE write_kind='HEAD'
             AND condition_etag IS NULL`,
        ).one(),
        initial: state.storage.sql.exec<{
          state: string;
          writer_may_exist: number;
        }>(
          `SELECT state,writer_may_exist FROM media_object_writes
           WHERE write_kind='INITIAL_MARKER'`,
        ).one(),
      }),
    );
    expect(cancelled).toBe("pending");
    expect(facts.headCalls).toBe(1);
    expect(facts.terminalCalls).toBe(1);
    expect(facts.headStateAtCall).toEqual({
      state: "IN_PROGRESS",
      writer_may_exist: 0,
    });
    expect(facts.observed).toMatchObject({
      state: "SETTLED",
      writer_may_exist: 0,
      result_etag: expect.any(String),
    });
    expect(facts.terminalCondition).toEqual({
      etagMatches: facts.observed.result_etag,
    });
    expect(facts.initial).toEqual({
      state: "WRITE_UNKNOWN",
      writer_may_exist: 1,
    });
  });

  it("keeps terminal proof unqualified while a HEAD outcome is unknown", async () => {
    const target = await readyAppMediaTarget();
    await runInDurableObject(target.gateway.stub, (instance, state) => {
      Reflect.set(instance, "testUnknownHeadCalls", 0);
      state.storage.sql.exec(
        `UPDATE media_objects SET r2_etag=NULL WHERE media_action_id=?`,
        target.mediaActionId,
      );
      state.storage.sql.exec(
        `UPDATE media_object_writes
         SET state='WRITE_UNKNOWN',writer_may_exist=1,result_etag=NULL,
             result_size=NULL,settled_at=NULL
         WHERE media_id=(SELECT media_id FROM media_actions
           WHERE media_action_id=?) AND write_kind='INITIAL_MARKER'`,
        target.mediaActionId,
      );
      const actual = actualMediaBucket();
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, property) {
          if (property === "head") {
            return async () => {
              const calls = Reflect.get(instance, "testUnknownHeadCalls");
              if (typeof calls !== "number") {
                throw new Error("unknown_head_calls_missing");
              }
              Reflect.set(instance, "testUnknownHeadCalls", calls + 1);
              throw new Error("unknown_head_result");
            };
          }
          const member = Reflect.get(bucket, property);
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
    });

    const cancelled = await target.gateway.stub.cancelMediaAction(
      cancelInput(target),
    );
    const replay = await target.gateway.stub.cancelMediaAction(
      cancelInput(target),
    );
    const head = await runInDurableObject(
      target.gateway.stub,
      (instance, state) => ({
        calls: Reflect.get(instance, "testUnknownHeadCalls"),
        row: state.storage.sql.exec<{
          state: string;
          writer_may_exist: number;
        }>(
          `SELECT state,writer_may_exist FROM media_object_writes
           WHERE write_kind='HEAD' AND condition_etag IS NULL`,
        ).one(),
      }),
    );
    expect(cancelled).toBe("pending");
    expect(replay).toBe("pending");
    expect(head).toEqual({
      calls: 1,
      row: { state: "WRITE_UNKNOWN", writer_may_exist: 0 },
    });

    await runInDurableObject(target.gateway.stub, (instance, state) => {
      instance.testSetMediaBucket(actualMediaBucket());
      state.storage.sql.exec(
        `UPDATE media_object_writes
         SET state='SETTLED',writer_may_exist=0,settled_at=?
         WHERE media_id=(SELECT media_id FROM media_actions
           WHERE media_action_id=?) AND write_kind='INITIAL_MARKER'`,
        Date.now(),
        target.mediaActionId,
      );
    });
    const proof = await target.gateway.stub.purgeTerminal({
      ...target.gateway.access,
      operationId: crypto.randomUUID(),
      deadlineAt: Date.now() + 5_000,
    });
    expect(proof).toMatchObject({
      outcome: "UNQUALIFIED",
      payloadAbsent: false,
      mediaAbsence: null,
    });
  });

  it("fences a ready payload and retains matched marker evidence", async () => {
    const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
    await uploadStock(gateway, "terminal bytes");

    expect(await gateway.stub.purge(gateway.access)).toBe(false);
    const operationId = crypto.randomUUID();
    const proof = await gateway.stub.purgeTerminal({
      ...gateway.access,
      operationId,
      deadlineAt: Date.now() + 5_000,
    });
    expect(proof).toMatchObject({
      childProofVersion: 1,
      proofKind: "gateway_payload",
      outcome: "VERIFIED",
      payloadAbsent: true,
      currentOperationId: operationId,
      originalCleanupOperationId: operationId,
      mediaAbsence: {
        type: "qualified_inventory",
        payloadObjectCount: 0,
        unresolvedWriterCount: 0,
        unresolvedControlCount: 0,
        retainedMarkerCount: 1,
        matchedMarkerCount: 1,
      },
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const stored = state.storage.sql.exec<{ terminal_proof_json: string }>(
        `SELECT terminal_proof_json FROM gateway_tombstones
         WHERE singleton=1`,
      ).one();
      expect(JSON.parse(stored.terminal_proof_json)).toEqual(proof);
    });
  });

  it("keeps an unresolved payload writer inventoried and unqualified", async () => {
    const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
    await uploadStock(gateway, "unknown bytes");
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE media_object_writes
         SET state='WRITE_UNKNOWN',writer_may_exist=1,result_etag=NULL,
             result_size=NULL,settled_at=NULL
         WHERE write_kind='PAYLOAD'`,
      );
    });
    const proof = await gateway.stub.purgeTerminal({
      ...gateway.access,
      operationId: crypto.randomUUID(),
      deadlineAt: Date.now() + 5_000,
    });
    expect(proof).toMatchObject({
      outcome: "UNQUALIFIED",
      payloadAbsent: false,
      mediaAbsence: null,
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_object_writes
         WHERE state='WRITE_UNKNOWN' AND writer_may_exist=1`,
      ).one().count).toBe(1);
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM media_objects",
      ).one().count).toBe(1);
    });
  });

  it("starts no fifth payload writer chain while four are unresolved", async () => {
    const target = await appMediaTarget();
    for (let index = 0; index < 4; index += 1) {
      await uploadReadyAppMedia(target);
    }
    await runInDurableObject(target.gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE media_object_writes
         SET state='WRITE_UNKNOWN',writer_may_exist=1,result_etag=NULL,
             result_size=NULL,settled_at=NULL
         WHERE write_kind='PAYLOAD'`,
      );
      state.storage.sql.exec("UPDATE media_objects SET state='FENCED'");
    });
    const facts = await runInDurableObject(
      target.gateway.stub,
      async (instance, state) => {
        let bodyPulls = 0;
        const body = new ReadableStream<Uint8Array>({
          pull(controller) {
            bodyPulls += 1;
            controller.enqueue(Uint8Array.of(2));
            controller.close();
          },
        });
        await Promise.resolve();
        const pullsBefore = bodyPulls;
        let errorMessage: string | null = null;
        try {
          await instance.uploadAppMedia(appUploadInput(target, body, 1));
        } catch (error) {
          errorMessage = error instanceof Error ? error.message : String(error);
        }
        return {
          errorMessage,
          bodyPulls,
          pullsBefore,
          actions: state.storage.sql.exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM media_actions",
          ).one().count,
          unknownWriters: state.storage.sql.exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM media_object_writes
             WHERE write_kind='PAYLOAD' AND state='WRITE_UNKNOWN'
               AND writer_may_exist=1`,
          ).one().count,
          initialControls: state.storage.sql.exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM media_object_writes
             WHERE write_kind='INITIAL_MARKER'`,
          ).one().count,
        };
      },
    );
    expect(facts).toEqual({
      errorMessage: "media_writer_capacity_exhausted",
      bodyPulls: facts.pullsBefore,
      pullsBefore: facts.pullsBefore,
      actions: 4,
      unknownWriters: 4,
      initialControls: 4,
    });
  });

  it.each([
    ["a known condition miss", null, "CONDITION_FAILED", 0],
    ["an unknown provider rejection", "reject", "WRITE_UNKNOWN", 1],
  ] as const)(
    "keeps one terminal-control identity after %s",
    async (_outcome, providerResult, writeState, writerMayExist) => {
      const target = await readyAppMediaTarget();
      await runInDurableObject(target.gateway.stub, (instance) => {
        Reflect.set(instance, "testTerminalOutcomeCalls", 0);
        const actual = actualMediaBucket();
        instance.testSetMediaBucket(new Proxy(actual, {
          get(bucket, property) {
            if (property === "put") {
              return async () => {
                const calls = Reflect.get(instance, "testTerminalOutcomeCalls");
                if (typeof calls !== "number") {
                  throw new Error("terminal_outcome_calls_missing");
                }
                Reflect.set(instance, "testTerminalOutcomeCalls", calls + 1);
                if (providerResult === "reject") {
                  throw new Error("unknown_control_result");
                }
                return null;
              };
            }
            const member = Reflect.get(bucket, property);
            return typeof member === "function" ? member.bind(bucket) : member;
          },
        }));
      });

      const first = await target.gateway.stub.cancelMediaAction(
        cancelInput(target),
      );
      const beforeEviction = await runInDurableObject(
        target.gateway.stub,
        (instance, state) => ({
          calls: Reflect.get(instance, "testTerminalOutcomeCalls"),
          row: state.storage.sql.exec<{
            count: number;
            state: string;
            writer_may_exist: number;
          }>(
            `SELECT COUNT(*) AS count,state,writer_may_exist
             FROM media_object_writes WHERE write_kind='TERMINAL_MARKER'`,
          ).one(),
        }),
      );
      if (providerResult === "reject") {
        await evictDurableObject(target.gateway.stub);
      }
      const replay = await target.gateway.stub.cancelMediaAction(
        cancelInput(target),
      );
      const afterReplay = await runInDurableObject(
        target.gateway.stub,
        (_instance, state) => state.storage.sql.exec<{
          count: number;
          state: string;
          writer_may_exist: number;
        }>(
          `SELECT COUNT(*) AS count,state,writer_may_exist
           FROM media_object_writes WHERE write_kind='TERMINAL_MARKER'`,
        ).one(),
      );
      const expectedRow = {
        count: 1,
        state: writeState,
        writer_may_exist: writerMayExist,
      };
      expect(first).toBe("pending");
      expect(replay).toBe("pending");
      expect(beforeEviction).toEqual({ calls: 1, row: expectedRow });
      expect(afterReplay).toEqual(expectedRow);
    },
  );

  it("blocks weak deletion and rejects a future gateway schema", async () => {
    const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
    await uploadStock(gateway, "admitted bytes");
    await runInDurableObject(
      env.RELAY_ACCOUNT.getByName(gateway.accountId),
      (_instance, state) => {
        const admission = state.storage.sql.exec<{
          media_proof_required: number;
          media_admission_epoch: string;
          media_qualification_id: string;
        }>(
          `SELECT media_proof_required,media_admission_epoch,
                  media_qualification_id
           FROM reservations WHERE gateway_id=?`,
          gateway.gatewayId,
        ).one();
        expect(admission).toMatchObject({
          media_proof_required: 1,
          media_admission_epoch: expect.stringMatching(/^[0-9a-f-]{36}$/),
          media_qualification_id: "synthetic-workerd-r2-v1",
        });
        expect(() => state.storage.sql.exec(
          `UPDATE reservations SET terminal_gateway_verified=1
           WHERE gateway_id=?`,
          gateway.gatewayId,
        )).toThrowError("terminal_child_proof_required");
        expect(() => state.storage.sql.exec(
          "DELETE FROM reservations WHERE gateway_id=?",
          gateway.gatewayId,
        )).toThrowError("terminal_child_proof_required");
      },
    );
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(() => state.storage.sql.exec("DELETE FROM gateway_meta"))
        .toThrowError("media_terminal_proof_required");
      state.storage.sql.exec(
        `INSERT INTO _sql_schema_migrations(version,applied_at)
         VALUES (20,?)`,
        Date.now(),
      );
    });
    await evictDurableObject(gateway.stub);
    await expectRpcFailure(
      gateway.stub.getStatus(gateway.access),
      "unsupported_gateway_schema",
    );
  });
});
