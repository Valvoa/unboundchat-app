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
export const ownedMediaFixtures = new Set<ReturnType<typeof fixtureRpcOutcome<void>>>();
afterEach(async () => {
  // The runner invokes afterEach before onTestFinished. Observe and join the
  // original run before it restores isolated storage or starts the next case.
  await Promise.all(ownedMediaFixtures);
  ownedMediaFixtures.clear();
});

export async function withOwnedMediaFixture(ctx: TestContext, run: () => Promise<void>): Promise<void> {
  let observed: ReturnType<typeof fixtureRpcOutcome<void>>;
  ctx.onTestFinished(async () => {
    const outcome = await observed;
    if (ctx.signal.aborted) fixtureRpcValue(outcome);
  });
  observed = fixtureRpcOutcome(run());
  ownedMediaFixtures.add(observed);
  fixtureRpcValue(await observed);
}



export function actualMediaBucket(): R2Bucket {
  const bucket = Reflect.get(env, "HERMES_MEDIA_BUCKET");
  if (bucket === null || typeof bucket !== "object") {
    throw new Error("test_media_bucket_missing");
  }
  return bucket as R2Bucket;
}

export async function uploadStock(
  gateway: Awaited<ReturnType<typeof enrollGateway>>,
  text: string,
): Promise<{ id: string; size: number }> {
  const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
  const body = new TextEncoder().encode(text);
  const response = await SELF.fetch("https://relay.test/relay/media", {
    method: "POST",
    headers: {
      authorization: `Bearer ${token}`,
      "cf-connecting-ip": fixtureClientIp(gateway.accountId),
      "content-type": "application/octet-stream",
      "content-length": String(body.byteLength),
      "x-media-filename": "payload.bin",
    },
    body,
  });
  expect(response.status).toBe(201);
  return response.json();
}

export interface StockDownloadTarget {
  gateway: Awaited<ReturnType<typeof enrollGateway>>;
  mediaId: string;
  token: string;
}

export async function stockDownloadTarget(): Promise<StockDownloadTarget> {
  const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
  const uploaded = await uploadStock(
    gateway,
    "download lifecycle bytes",
  );
  return {
    gateway,
    mediaId: uploaded.id,
    token: await hermesAuthToken(gateway.gatewayId, gateway.secret),
  };
}

export async function threeStockDownloadTargets(signal: AbortSignal): Promise<StockDownloadTarget[]> {
  const setups = await Promise.allSettled([0, 1, 2].map(async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    return gateway;
  }));
  const gateways = joinedFixtureValues(setups, "held_download_fixture_setup_failure");
  signal.throwIfAborted();
  const upload = async (gateway: Awaited<ReturnType<typeof enrollGateway>>) => {
    const uploaded = await uploadStock(gateway, "download lifecycle bytes");
    return { gateway, mediaId: uploaded.id,
      token: await hermesAuthToken(gateway.gatewayId, gateway.secret) };
  };
  const firstPair = await Promise.allSettled(gateways.slice(0, 2).map(upload));
  const ready = joinedFixtureValues(firstPair, "held_download_fixture_setup_failure");
  signal.throwIfAborted();
  ready.push(await upload(gateways[2]!));
  signal.throwIfAborted();
  return ready;
}

export function stockDownload(
  target: StockDownloadTarget,
  signal?: AbortSignal,
): Promise<Response> {
  return SELF.fetch(
    `https://relay.test/relay/media/${target.mediaId}`,
    {
      headers: { authorization: `Bearer ${target.token}`,
        "cf-connecting-ip": fixtureClientIp(target.gateway.accountId) },
      signal,
    },
  );
}

export function stockGatewayDownload(
  target: StockDownloadTarget,
  signal?: AbortSignal,
): Promise<Response> {
  return runInDurableObject(target.gateway.stub, (instance) =>
    instance.fetch(new Request(
      `https://gateway.test/relay/media/${target.mediaId}`,
      {
        headers: {
          authorization: `Bearer ${target.token}`,
          "x-unbound-account-generation":
            target.gateway.access.accountGeneration,
          "x-unbound-gateway-generation":
            target.gateway.access.gatewayGeneration,
        },
        signal,
      },
    )));
}

export async function installCountedStockDownload(
  target: StockDownloadTarget,
): Promise<void> {
  await runInDurableObject(target.gateway.stub, (instance) => {
    Reflect.set(instance, "testCountedStockGets", 0);
    Reflect.set(instance, "testCountedStockReads", 0);
    const actual = actualMediaBucket();
    instance.testSetMediaBucket(new Proxy(actual, {
      get(bucket, property) {
        if (property === "get") {
          return async (...args: Parameters<R2Bucket["get"]>) => {
            incrementInstanceNumber(instance, "testCountedStockGets");
            const stored = await Reflect.apply(bucket.get, bucket, args);
            if (stored === null || !("body" in stored)) return stored;
            const body = stored.body.pipeThrough(new TransformStream({
              transform(chunk, controller) {
                incrementInstanceNumber(instance, "testCountedStockReads");
                controller.enqueue(chunk);
              },
            }));
            return new Proxy(stored, {
              get(object, bodyProperty) {
                if (bodyProperty === "body") return body;
                const member = Reflect.get(object, bodyProperty);
                return typeof member === "function"
                  ? member.bind(object)
                  : member;
              },
            });
          };
        }
        const member = Reflect.get(bucket, property);
        return typeof member === "function" ? member.bind(bucket) : member;
      },
    }));
  });
}

export async function stockDownloadProviderCounts(
  target: StockDownloadTarget,
): Promise<{ gets: number; reads: number }> {
  return runInDurableObject(target.gateway.stub, (instance) => ({
    gets: requiredInstanceNumber(instance, "testCountedStockGets"),
    reads: requiredInstanceNumber(instance, "testCountedStockReads"),
  }));
}

export async function restoreStockDownloadBucket(
  target: StockDownloadTarget,
): Promise<void> {
  await runInDurableObject(target.gateway.stub, (instance) => {
    instance.testSetMediaBucket(actualMediaBucket());
  });
}

export function incrementInstanceNumber(instance: object, property: string): void {
  Reflect.set(
    instance,
    property,
    requiredInstanceNumber(instance, property) + 1,
  );
}

export function requiredInstanceNumber(instance: object, property: string): number {
  const value = Reflect.get(instance, property);
  if (typeof value !== "number") {
    throw new Error(`instance_number_missing_${property}`);
  }
  return value;
}

export function originalInstanceFlag(instance: object, property: string): () => void {
  let entered: () => void = () => undefined;
  const original = new Promise<void>((resolve) => {
    entered = resolve;
  });
  Reflect.set(instance, property, false);
  Reflect.set(instance, `${property}Promise`, original);
  return () => {
    Reflect.set(instance, property, true);
    entered();
  };
}

export async function installHeldStockDownload(
  target: StockDownloadTarget,
  mode: "get" | "read",
): Promise<void> {
  await runInDurableObject(target.gateway.stub, (instance, state) => {
    const object = state.storage.sql.exec<{
      r2_key: string;
      r2_etag: string;
      encoded_size: number;
    }>(
      "SELECT r2_key,r2_etag,encoded_size FROM media_objects WHERE media_id=?",
      target.mediaId,
    ).one();
    let releaseGet: () => void = () => undefined;
    const getReleased = new Promise<void>((resolve) => {
      releaseGet = resolve;
    });
    Reflect.set(instance, "testReleaseDownloadGet", releaseGet);
    const cancelReleased = new Promise<void>((resolve) => {
      Reflect.set(instance, "testReleaseDownloadCancel", resolve);
    });
    const markGetStarted = originalInstanceFlag(instance, "testDownloadGetStarted");
    const markReadStarted = originalInstanceFlag(instance, "testDownloadReadStarted");
    const markCancelStarted = originalInstanceFlag(instance, "testDownloadCancelStarted");
    const markCancelFinished = originalInstanceFlag(instance, "testDownloadCancelFinished");
    Reflect.set(instance, "testDownloadCancelCount", 0);
    Reflect.set(instance, "testDownloadCancelCompletionCount", 0);
    Reflect.set(instance, "testDownloadPullFinished", false);
    Reflect.set(instance, "testDownloadPullCompletionCount", 0);
    Reflect.set(instance, "testDownloadPullResourcesReleased", false);
    instance.testSetMediaBucket({
      async get() {
        markGetStarted();
        if (mode === "get") await getReleased;
        let settlePull: (() => void) | null = null;
        let pullCompletion: Promise<void> | null = null;
        const body = new ReadableStream<Uint8Array>({
          pull() {
            if (pullCompletion !== null) {
              throw new Error("test_download_pull_reentered");
            }
            markReadStarted();
            const pending = new Promise<void>((resolve) => {
              settlePull = resolve;
            });
            pullCompletion = pending.then(() => {
              incrementInstanceNumber(
                instance,
                "testDownloadPullCompletionCount",
              );
              Reflect.set(instance, "testDownloadPullFinished", true);
            });
            return pullCompletion;
          },
          async cancel() {
            incrementInstanceNumber(
              instance,
              "testDownloadCancelCount",
            );
            markCancelStarted();
            const ownedPull = pullCompletion;
            const settleOwnedPull = settlePull;
            if (ownedPull !== null) {
              if (settleOwnedPull === null) {
                throw new Error("test_download_pull_release_missing");
              }
              settleOwnedPull();
              await ownedPull;
            }
            pullCompletion = null;
            settlePull = null;
            Reflect.set(
              instance,
              "testDownloadPullResourcesReleased",
              true,
            );
            await cancelReleased;
            incrementInstanceNumber(
              instance,
              "testDownloadCancelCompletionCount",
            );
            markCancelFinished();
          },
        }, { highWaterMark: 0 });
        return {
          key: object.r2_key,
          etag: object.r2_etag,
          size: object.encoded_size,
          body,
        } as unknown as R2ObjectBody;
      },
    } as unknown as R2Bucket);
  });
}

export async function releaseHeldStockGet(target: StockDownloadTarget): Promise<void> {
  await runInDurableObject(target.gateway.stub, (instance) => {
    const release = Reflect.get(instance, "testReleaseDownloadGet");
    if (typeof release === "function") release();
  });
}

export async function releaseHeldStockCancel(target: StockDownloadTarget): Promise<void> {
  await runInDurableObject(target.gateway.stub, (instance) => {
    const release = Reflect.get(instance, "testReleaseDownloadCancel");
    if (typeof release !== "function") {
      throw new Error("download_cancel_release_missing");
    }
    release();
  });
}

export async function waitForInstancePromise(
  target: StockDownloadTarget,
  property: string,
): Promise<void> {
  await runInDurableObject(target.gateway.stub, async (instance) => {
    const promise = Reflect.get(instance, property);
    if (!(promise instanceof Promise)) {
      throw new Error(`instance_promise_missing_${property}`);
    }
    await promise;
  });
}

export async function waitForInstanceFlag(
  target: StockDownloadTarget,
  property: string,
): Promise<void> {
  await runInDurableObject(target.gateway.stub, async (instance) => {
    const original = Reflect.get(instance, `${property}Promise`);
    if (!(original instanceof Promise)) {
      throw new Error(`instance_flag_entry_missing_${property}`);
    }
    await original;
    expect(Reflect.get(instance, property)).toBe(true);
  });
}

export async function instanceNumber(
  target: StockDownloadTarget,
  property: string,
): Promise<number> {
  return runInDurableObject(target.gateway.stub, (instance) => {
    const value = Reflect.get(instance, property);
    if (typeof value !== "number") {
      throw new Error(`instance_number_missing_${property}`);
    }
    return value;
  });
}

export async function appMediaTarget(): Promise<{
  gateway: Awaited<ReturnType<typeof enrollGateway>>;
  channelId: string;
  deviceId: string;
  deviceGeneration: string;
  capabilityRevision: number;

}> {
  const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
  const channel = await gateway.stub.createChannel({
    ...gateway.access,
    displayName: "Media lifecycle",
  });
  const deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({
    ...gateway.access,
    deviceId,
  });
  const profile = await gateway.stub.putCapabilityProfile({
    ...gateway.access,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    expectedRevision: 0,
    capabilities: ["private_media"],
  });
  return {
    gateway,
    channelId: channel.channelId,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    capabilityRevision: profile.capabilityRevision,
  };
}

export function joinedFixtureValues<T>(
  outcomes: readonly PromiseSettledResult<T>[],
  message: string,
): T[] {
  const values: T[] = [];
  const failures: unknown[] = [];
  for (const outcome of outcomes) {
    if (outcome.status === "fulfilled") values.push(outcome.value);
    else failures.push(outcome.reason);
  }
  if (failures.length !== 0) throw new AggregateError(failures, message);
  return values;
}

export async function threeReadyAppMediaTargets(signal: AbortSignal): Promise<
  (Awaited<ReturnType<typeof appMediaTarget>> & { mediaActionId: string })[]
> {
  const setups = await Promise.allSettled([
    appMediaTarget(), appMediaTarget(), appMediaTarget(),
  ]);
  const targets = joinedFixtureValues(setups, "held_control_fixture_setup_failure");
  signal.throwIfAborted();
  const firstPair = await Promise.allSettled(targets.slice(0, 2).map(async (target) => ({
    ...target, mediaActionId: await uploadReadyAppMedia(target),
  })));
  const ready = joinedFixtureValues(firstPair, "held_control_fixture_setup_failure");
  signal.throwIfAborted();
  const third = targets[2]!;
  ready.push({ ...third, mediaActionId: await uploadReadyAppMedia(third) });
  signal.throwIfAborted();
  return ready;
}

export async function readyAppMediaTarget(): Promise<
  Awaited<ReturnType<typeof appMediaTarget>> & { mediaActionId: string }
> {
  const target = await appMediaTarget();
  const input = appUploadInput(target, byteStream(Uint8Array.of(2)), 1);
  const uploaded = await target.gateway.stub.uploadAppMedia(input);
  expect(uploaded.status.state).toBe("ready");
  return { ...target, mediaActionId: input.media.mediaActionId };
}

export async function uploadReadyAppMedia(
  target: Awaited<ReturnType<typeof appMediaTarget>>,
): Promise<string> {
  const input = appUploadInput(target, byteStream(Uint8Array.of(2)), 1);
  const uploaded = await target.gateway.stub.uploadAppMedia(input);
  expect(uploaded.status.state).toBe("ready");
  return input.media.mediaActionId;
}

export function cancelInput(
  target: Awaited<ReturnType<typeof readyAppMediaTarget>>,
): Parameters<typeof target.gateway.stub.cancelMediaAction>[0] {
  return {
    ...target.gateway.access,
    deviceId: target.deviceId,
    deviceGeneration: target.deviceGeneration,
    capabilityRevision: target.capabilityRevision,
    acceptedCapabilities: [
      "typed_text_actions",
      "typed_text_events",
      "history_gaps",
      "private_media",
    ],
    mediaActionId: target.mediaActionId,
  };
}

export function appUploadInput(
  target: Awaited<ReturnType<typeof appMediaTarget>>,
  body: ReadableStream<Uint8Array>,
  size: number,
): Parameters<typeof target.gateway.stub.uploadAppMedia>[0] {
  return {
    ...target.gateway.access,
    deviceId: target.deviceId,
    deviceGeneration: target.deviceGeneration,
    capabilityRevision: target.capabilityRevision,
    acceptedCapabilities: [
      "typed_text_actions",
      "typed_text_events",
      "history_gaps",
      "private_media",
    ],
    media: {
      mediaActionId: crypto.randomUUID(),
      clientMessageId: crypto.randomUUID(),
      channelId: target.channelId,
      mediaKind: "document",
      mime: "application/octet-stream",
      filename: "payload.bin",
      size,
      declaredSha256:
        "dbc1b4c900ffe48d575b5da5c638040125f65db0fe3e24494b76ea986457d986",
    },
    body,
  };
}

export function delayedCancellationBody(prefix: Uint8Array): {
  stream: ReadableStream<Uint8Array>;
  readPending: Promise<void>;
  cancelRequested: Promise<void>;
  finishCancel: () => void;
  cancelCount: () => number;
  readCount: () => number;
} {
  let markReadPending: () => void = () => undefined;
  let markCancelRequested: () => void = () => undefined;
  let finishCancel: () => void = () => undefined;
  let cancelCount = 0;
  let reads = 0;
  const readPending = new Promise<void>((resolve) => {
    markReadPending = resolve;
  });
  const cancelRequested = new Promise<void>((resolve) => {
    markCancelRequested = resolve;
  });
  const cancelFinished = new Promise<void>((resolve) => {
    finishCancel = resolve;
  });
  return {
    stream: new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(prefix);
      },
      pull() {
        reads += 1;
        markReadPending();
      },
      async cancel() {
        cancelCount += 1;
        markCancelRequested();
        await cancelFinished;
      },
    }, { highWaterMark: 0 }),
    readPending,
    cancelRequested,
    finishCancel,
    cancelCount: () => cancelCount,
    readCount: () => reads,
  };
}

export function byteStream(value: Uint8Array): ReadableStream<Uint8Array> {
  return new ReadableStream({
    start(controller) {
      controller.enqueue(value);
      controller.close();
    },
  });
}

export async function heldCancel(
  target: Awaited<ReturnType<typeof readyAppMediaTarget>>,
  signal?: AbortSignal,
): Promise<{
  release: () => Promise<void>;
  result: Promise<"cancelled" | "pending">;
  outcomes: Promise<PromiseSettledResult<unknown>[]>;
}> {
  await runInDurableObject(target.gateway.stub, (instance) => {
    let release: () => void = () => undefined;
    const held = new Promise<void>((resolve) => {
      release = resolve;
    });
    let entered: () => void = () => undefined;
    const started = new Promise<void>((resolve) => {
      entered = resolve;
    });
    Reflect.set(instance, "testHeldMediaControlStarted", started);
    Reflect.set(instance, "testReleaseHeldMediaControl", release);
    Reflect.set(instance, "testHeldMediaControlCalls", 0);
    instance.testSetMediaBucket({
      async put(key: string) {
        const calls = Reflect.get(instance, "testHeldMediaControlCalls");
        if (typeof calls !== "number") {
          throw new Error("held_media_control_calls_missing");
        }
        Reflect.set(instance, "testHeldMediaControlCalls", calls + 1);
        if (calls + 1 === 1) entered();
        await held;
        return {
          key,
          etag: `held-${target.mediaActionId}`,
          size: 24,
        } as R2Object;
      },
    } as unknown as R2Bucket);
  });
  if (signal?.aborted) {
    const cleanup = await Promise.allSettled([runInDurableObject(target.gateway.stub, (instance) => {
      const release = Reflect.get(instance, "testReleaseHeldMediaControl");
      if (typeof release !== "function") throw new Error("held_media_control_release_missing");
      release();
      instance.testSetMediaBucket(actualMediaBucket());
    })]);
    const failures = cleanup.flatMap((outcome) =>
      outcome.status === "rejected" ? [outcome.reason] : []);
    if (failures.length !== 0) {
      throw new AggregateError([signal.reason, ...failures], "held_control_unstarted_owner_failure");
    }
    signal.throwIfAborted();
  }
  const result = Promise.resolve(
    target.gateway.stub.cancelMediaAction(cancelInput(target)),
  );
  const outcomes = Promise.allSettled([result]);
  return {
    outcomes,
    release: () => runInDurableObject(target.gateway.stub, (instance) => {
      const release = Reflect.get(instance, "testReleaseHeldMediaControl");
      if (typeof release !== "function") {
        throw new Error("held_media_control_release_missing");
      }
      release();
    }),
    result,
  };
}

export async function runHeldUploadSlotFixture(
  signal: AbortSignal,
  onHeld?: () => void,
): Promise<void> {
  const setups = await Promise.allSettled([
    appMediaTarget(), appMediaTarget(), appMediaTarget(),
  ] as const);
  const targets = joinedFixtureValues(setups, "held_upload_fixture_setup_failure");
  signal.throwIfAborted();
  const owners: Awaited<ReturnType<typeof startHeldRejectedUpload>>[] = [];
  const primaryFailures: unknown[] = [];
  try {
    for (const target of targets.slice(0, 2)) {
      const owner = await startHeldRejectedUpload(target, signal);
      owners.push(owner);
      signal.throwIfAborted();
    }
    const first = owners[0]!;
    const second = owners[1]!;
    await Promise.all([
      waitForHeldUploadCancellation(targets[0]!, first.result),
      waitForHeldUploadCancellation(targets[1]!, second.result),
    ]);
    onHeld?.();
    signal.throwIfAborted();
    const rejected = await runInDurableObject(
      targets[2]!.gateway.stub,
      async (instance) => {
        let pulls = 0;
        const body = new ReadableStream<Uint8Array>({
          pull(controller) {
            pulls += 1;
            controller.enqueue(Uint8Array.of(2));
            controller.close();
          },
        });
        await Promise.resolve();
        const pullsBefore = pulls;
        let message: string | null = null;
        try {
          await instance.uploadAppMedia(appUploadInput(targets[2]!, body, 1));
        } catch (error) {
          message = error instanceof Error ? error.message : String(error);
        }
        return { message, pulls, pullsBefore };
      },
    );
    signal.throwIfAborted();
    expect(rejected).toEqual({
      message: "media_admission_busy",
      pulls: rejected.pullsBefore,
      pullsBefore: rejected.pullsBefore,
    });
    await first.release();
    const firstResult = await first.result;
    signal.throwIfAborted();
    expect(firstResult).toMatchObject({
      message: "media_outcome_unknown", cancelCount: 1,
    });
    await expect(runInDurableObject(
      targets[2]!.gateway.stub,
      (instance) => instance.uploadAppMedia(appUploadInput(
        targets[2]!, byteStream(Uint8Array.of(2)), 1,
      )),
    )).resolves.toMatchObject({ status: { state: "ready" } });
    signal.throwIfAborted();
  } catch (error) {
    primaryFailures.push(error);
    throw error;
  } finally {
    await joinHeldControlOwners(
      owners.map((owner) => owner.release),
      owners.map((owner) => owner.outcomes),
      primaryFailures,
      [],
      async () => {
        for (const owner of owners) {
          expect(await owner.result).toMatchObject({
            message: "media_outcome_unknown", cancelCount: 1,
          });
        }
      },
    );
  }
}

export async function startHeldRejectedUpload(
  target: Awaited<ReturnType<typeof appMediaTarget>>,
  signal: AbortSignal,
): Promise<{
  release: () => Promise<void>;
  result: Promise<{ message: string | null; cancelCount: number }>;
  outcomes: Promise<PromiseSettledResult<unknown>[]>;
}> {
  // Install the original release and actual cancel-entry promise before the
  // upload starts, so cancellation during the next admission can still drain it.
  await runInDurableObject(target.gateway.stub, (instance) => {
    const source = delayedCancellationBody(Uint8Array.of(7));
    Reflect.set(instance, "testHeldUploadSource", source);
    Reflect.set(instance, "testHeldUploadCancelStarted", source.cancelRequested);
    Reflect.set(instance, "testReleaseHeldUploadCancel", source.finishCancel);
    const actual = actualMediaBucket();
    instance.testSetMediaBucket(new Proxy(actual, {
      get(bucket, property) {
        if (property === "put") {
          return (
            key: string,
            value: ReadableStream<Uint8Array> | Uint8Array,
            options?: R2PutOptions,
          ) => value instanceof Uint8Array
            ? bucket.put(key, value, options)
            : Promise.reject(new Error("early_payload_rejection"));
        }
        const member = Reflect.get(bucket, property);
        return typeof member === "function" ? member.bind(bucket) : member;
      },
    }));
  });
  if (signal.aborted) {
    const cleanup = await Promise.allSettled([runInDurableObject(
      target.gateway.stub,
      async (instance) => {
        const source = Reflect.get(instance, "testHeldUploadSource") as
          ReturnType<typeof delayedCancellationBody> | undefined;
        if (source === undefined) throw new Error("held_upload_original_source_missing");
        source.finishCancel();
        await source.stream.cancel("fixture_aborted_before_upload");
        instance.testSetMediaBucket(actualMediaBucket());
      },
    )]);
    const failures = cleanup.flatMap((outcome) =>
      outcome.status === "rejected" ? [outcome.reason] : []);
    if (failures.length !== 0) {
      throw new AggregateError([signal.reason, ...failures], "held_upload_unstarted_owner_failure");
    }
    signal.throwIfAborted();
  }
  const result = runInDurableObject(target.gateway.stub, async (instance) => {
    const source = Reflect.get(instance, "testHeldUploadSource") as
      ReturnType<typeof delayedCancellationBody> | undefined;
    if (source === undefined || !(source.stream instanceof ReadableStream) ||
        typeof source.cancelCount !== "function") {
      throw new Error("held_upload_original_source_missing");
    }
    let message: string | null = null;
    try {
      await instance.uploadAppMedia(appUploadInput(target, source.stream, 2));
    } catch (error) {
      message = error instanceof Error ? error.message : String(error);
    }
    return { message, cancelCount: source.cancelCount() };
  });
  const outcomes = Promise.allSettled([result]);
  return {
    result,
    outcomes,
    release: () => runInDurableObject(target.gateway.stub, (instance) => {
      const release = Reflect.get(instance, "testReleaseHeldUploadCancel");
      if (typeof release !== "function") {
        throw new Error("held_upload_cancel_release_missing");
      }
      release();
    }),
  };
}

export async function waitForHeldUploadCancellation(
  target: Awaited<ReturnType<typeof appMediaTarget>>,
  original: PromiseLike<unknown>,
): Promise<void> {
  await runInDurableObject(target.gateway.stub, async (instance) => {
    const started = Reflect.get(instance, "testHeldUploadCancelStarted");
    if (!(started instanceof Promise)) {
      throw new Error("held_upload_cancel_entry_missing");
    }
    await Promise.race([
      started,
      Promise.resolve(original).then(() => {
        throw new Error("held_upload_settled_before_cancel_entry");
      }),
    ]);
  });
}

export async function installHeldGatewayControlBucket(
  target: Awaited<ReturnType<typeof appMediaTarget>>,
  observeAlarms = false,
): Promise<void> {
  await runInDurableObject(target.gateway.stub, (instance) => {
    if (observeAlarms) {
      const originalAlarm = instance.alarm.bind(instance);
      const outcomes: Promise<PromiseSettledResult<void>[]>[] = [];
      Reflect.set(instance, "testOriginalHeldGatewayAlarm", originalAlarm);
      Reflect.set(instance, "testHeldGatewayAlarmOutcomes", outcomes);
      Reflect.set(instance, "alarm", () => {
        const original = originalAlarm();
        outcomes.push(Promise.allSettled([original]));
        return original;
      });
    }
    let release: () => void = () => undefined;
    const held = new Promise<void>((resolve) => {
      release = resolve;
    });
    let entered: () => void = () => undefined;
    const started = new Promise<void>((resolve) => {
      entered = resolve;
    });
    Reflect.set(instance, "testHeldGatewayControlsStarted", started);
    Reflect.set(instance, "testReleaseHeldGatewayControls", release);
    Reflect.set(instance, "testHeldGatewayControlCalls", 0);
    instance.testSetMediaBucket({
      async put(key: string) {
        const calls = Reflect.get(instance, "testHeldGatewayControlCalls");
        if (typeof calls !== "number") {
          throw new Error("held_gateway_control_calls_missing");
        }
        Reflect.set(instance, "testHeldGatewayControlCalls", calls + 1);
        if (calls + 1 === 2) entered();
        await held;
        return {
          key,
          etag: `held-gateway-${calls + 1}`,
          size: 24,
        } as R2Object;
      },
    } as unknown as R2Bucket);
  });
}

export async function joinObservedGatewayAlarms(
  target: Awaited<ReturnType<typeof readyAppMediaTarget>>,
  requireStarted = true,
): Promise<void> {
  await runInDurableObject(target.gateway.stub, async (instance) => {
    const outcomes = Reflect.get(instance, "testHeldGatewayAlarmOutcomes") as
      Promise<PromiseSettledResult<void>[]>[] | undefined;
    const originalAlarm = Reflect.get(instance, "testOriginalHeldGatewayAlarm");
    if (!Array.isArray(outcomes) || typeof originalAlarm !== "function") {
      throw new Error("held_gateway_alarm_owner_missing");
    }
    if (requireStarted) expect(outcomes.length).toBeGreaterThan(0);
    const failures: unknown[] = [];
    let joined = 0;
    while (joined < outcomes.length) {
      const originalOwners = outcomes.slice(joined);
      joined = outcomes.length;
      for (const result of (await Promise.all(originalOwners)).flat()) {
        if (result.status === "rejected") failures.push(result.reason);
      }
    }
    Reflect.set(instance, "alarm", originalAlarm);
    if (failures.length !== 0) {
      throw new AggregateError(failures, "held_gateway_alarm_owner_failure");
    }
    const access = target.gateway.access;
    expect(instance.drainOperation({
      kind: "gateway",
      accountId: access.accountId,
      accountGeneration: access.accountGeneration,
      gatewayId: access.gatewayId,
      gatewayGeneration: access.gatewayGeneration,
    })).toMatchObject({ active: 0, unknown: 0, bounded: true });
  });
}

export async function releaseHeldGatewayControls(
  target: Awaited<ReturnType<typeof appMediaTarget>>,
): Promise<void> {
  await runInDurableObject(target.gateway.stub, (instance) => {
    const release = Reflect.get(instance, "testReleaseHeldGatewayControls");
    if (typeof release !== "function") {
      throw new Error("held_gateway_control_release_missing");
    }
    release();
  });
}

export async function waitForGatewayControls(
  target: Awaited<ReturnType<typeof appMediaTarget>>,
  expected: number,
  ownedControls: readonly PromiseLike<unknown>[],
): Promise<void> {
  await runInDurableObject(target.gateway.stub, async (instance) => {
    const started = Reflect.get(instance, "testHeldGatewayControlsStarted");
    if (expected !== 2 || !(started instanceof Promise)) {
      throw new Error("held_gateway_control_entry_barrier_missing");
    }
    // Observe the native entry or its owner's settlement directly; host
    // scheduling is not part of the admission contract.
    await Promise.race([
      started,
      ...ownedControls.map((control) => Promise.resolve(control).then(() => {
        throw new Error("held_gateway_controls_settled_before_start");
      })),
    ]);
  });
}

export async function joinHeldControlOwners(
  releases: readonly (() => Promise<void>)[],
  ownedOutcomes: readonly Promise<PromiseSettledResult<unknown>[]>[],
  primaryFailures: readonly unknown[],
  priorCleanupOutcomes: readonly PromiseSettledResult<unknown>[] = [],
  afterJoin?: () => Promise<void>,
): Promise<void> {
  const releaseOutcomes = await Promise.allSettled(
    releases.map((release) => Promise.resolve().then(release)),
  );
  const controlOutcomes = (await Promise.all(ownedOutcomes)).flat();
  const afterJoinOutcomes = afterJoin === undefined
    ? [] : await Promise.allSettled([Promise.resolve().then(afterJoin)]);
  const joinedFailures = [
    ...priorCleanupOutcomes,
    ...releaseOutcomes,
    ...controlOutcomes,
    ...afterJoinOutcomes,
  ].flatMap(
    (outcome) => outcome.status === "rejected" ? [outcome.reason] : [],
  );
  if (joinedFailures.length !== 0) {
    throw new AggregateError(
      [...primaryFailures, ...joinedFailures],
      "held_gateway_control_owner_failure",
    );
  }
}

export async function gatewayControlFacts(
  target: Awaited<ReturnType<typeof appMediaTarget>>,
): Promise<{
  calls: number;
  inProgress: number;
  backlog: number;
  total: number;
}> {
  return runInDurableObject(target.gateway.stub, (instance, state) => ({
    calls: Reflect.get(instance, "testHeldGatewayControlCalls") as number,
    inProgress: state.storage.sql.exec<{ count: number }>(
      `SELECT COUNT(*) AS count FROM media_object_writes
       WHERE write_kind='TERMINAL_MARKER' AND state='IN_PROGRESS'`,
    ).one().count,
    backlog: state.storage.sql.exec<{ count: number }>(
      `SELECT COUNT(*) AS count FROM media_object_writes
       WHERE write_kind='TERMINAL_MARKER' AND state='PREPARED'`,
    ).one().count,
    total: state.storage.sql.exec<{ count: number }>(
      `SELECT COUNT(*) AS count FROM media_object_writes
       WHERE write_kind='TERMINAL_MARKER'`,
    ).one().count,
  }));
}

export async function installRejectingControlBucket(
  target: Awaited<ReturnType<typeof readyAppMediaTarget>>,
): Promise<void> {
  await runInDurableObject(target.gateway.stub, (instance, state) => {
    Reflect.set(instance, "testControlObservations", []);
    instance.testSetMediaBucket({
      async put() {
        const observations = Reflect.get(instance, "testControlObservations");
        if (!Array.isArray(observations)) {
          throw new Error("control_observations_missing");
        }
        observations.push(state.storage.sql.exec<{ count: number }>(
          `SELECT COUNT(*) AS count FROM media_object_writes
           WHERE write_kind IN ('INITIAL_MARKER','TERMINAL_MARKER')
             AND state IN ('IN_PROGRESS','WRITE_UNKNOWN')`,
        ).one().count);
        throw new Error("unknown_control_result");
      },
    } as unknown as R2Bucket);
  });
}

export async function reviseMediaObject(
  target: Awaited<ReturnType<typeof readyAppMediaTarget>>,
  etag: string,
): Promise<void> {
  await runInDurableObject(target.gateway.stub, (_instance, state) => {
    state.storage.sql.exec(
      `UPDATE media_objects SET r2_etag=?,revision=revision+1
       WHERE media_action_id=?`,
      etag,
      target.mediaActionId,
    );
  });
}

export async function controlFacts(
  target: Awaited<ReturnType<typeof readyAppMediaTarget>>,
): Promise<{
  observations: number[];
  unknown: number;
  backlog: number;
  total: number;
}> {
  return runInDurableObject(target.gateway.stub, (instance, state) => {
    const observations = Reflect.get(instance, "testControlObservations");
    return {
      observations: Array.isArray(observations) ? [...observations] : [],
      unknown: state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_object_writes
         WHERE write_kind='TERMINAL_MARKER' AND state='WRITE_UNKNOWN'`,
      ).one().count,
      backlog: state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_object_writes
         WHERE write_kind='TERMINAL_MARKER' AND state='PREPARED'`,
      ).one().count,
      total: state.storage.sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_object_writes
         WHERE write_kind='TERMINAL_MARKER'`,
      ).one().count,
    };
  });
}

export async function heldControlFacts(
  target: Awaited<ReturnType<typeof readyAppMediaTarget>>,
): Promise<{ calls: number; inProgress: number; total: number }> {
  return runInDurableObject(target.gateway.stub, (instance, state) => ({
    calls: Reflect.get(instance, "testHeldMediaControlCalls") as number,
    inProgress: state.storage.sql.exec<{ count: number }>(
      `SELECT COUNT(*) AS count FROM media_object_writes
       WHERE write_kind='TERMINAL_MARKER' AND state='IN_PROGRESS'`,
    ).one().count,
    total: state.storage.sql.exec<{ count: number }>(
      `SELECT COUNT(*) AS count FROM media_object_writes
       WHERE write_kind='TERMINAL_MARKER'`,
    ).one().count,
  }));
}

export async function waitForHeldControl(
  target: Awaited<ReturnType<typeof readyAppMediaTarget>>,
  ownedControl: PromiseLike<unknown>,
): Promise<void> {
  await runInDurableObject(target.gateway.stub, async (instance, state) => {
    const started = Reflect.get(instance, "testHeldMediaControlStarted");
    if (!(started instanceof Promise)) {
      throw new Error("held_media_control_entry_barrier_missing");
    }
    await Promise.race([
      started,
      Promise.resolve(ownedControl).then(() => {
        throw new Error("held_media_control_settled_before_start");
      }),
    ]);
    expect(state.storage.sql.exec<{ count: number }>(
      `SELECT COUNT(*) AS count FROM media_object_writes
       WHERE write_kind='TERMINAL_MARKER' AND state='IN_PROGRESS'`,
    ).one().count).toBe(1);
  });
}

export function mediaLifecycleFacts(sql: SqlStorage) {
  return {
    actions: sql.exec<{ state: string; count: number }>(
      "SELECT state,COUNT(*) AS count FROM media_actions GROUP BY state ORDER BY state",
    ).toArray(),
    writes: sql.exec<{
      write_kind: string;
      state: string;
      writer_may_exist: number;
      count: number;
    }>(
      `SELECT write_kind,state,writer_may_exist,COUNT(*) AS count
       FROM media_object_writes GROUP BY write_kind,state,writer_may_exist
       ORDER BY write_kind,state,writer_may_exist`,
    ).toArray(),
    persistedControlCapacity: {
      perKeyUsed: sql.exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM media_object_writes
         WHERE write_kind IN ('INITIAL_MARKER','TERMINAL_MARKER','HEAD','DELETE')
           AND state IN ('IN_PROGRESS','WRITE_UNKNOWN')
         GROUP BY r2_key ORDER BY count DESC`,
      ).toArray().map((row) => row.count),
      perGatewayLimit: MAX_MEDIA_UNKNOWN_CONTROLS_PER_GATEWAY,
      perKeyLimit: MAX_MEDIA_UNKNOWN_CONTROLS_PER_KEY,
    },
    liveControlLimits: {
      perIsolate: MAX_MEDIA_CONTROLS_PER_ISOLATE,
      perGateway: MAX_MEDIA_CONTROLS_PER_GATEWAY,
    },
  };
}

export type Settlement =
  | { status: "unsettled" }
  | { status: "fulfilled"; value: unknown }
  | { status: "rejected"; reason: unknown };

export function rejectedSettlement(reason: unknown): Settlement {
  const object = reason !== null && typeof reason === "object";
  return {
    status: "rejected",
    reason: object ? {
      name: Reflect.get(reason, "name") ?? null,
      code: Reflect.get(reason, "code") ?? null,
      // Relay errors commonly carry the stable code in message rather than code.
      message: Reflect.get(reason, "message") ?? null,
    } : reason,
  };
}

export async function observeSettlement(
  promise: PromiseLike<unknown>,
  snapshot: () => unknown,
): Promise<Settlement & { state?: unknown; snapshotFailure?: Settlement }> {
  // Preserve the observation window in virtual time. The held provider entry
  // has already been observed; CPU scheduling must not consume that window.
  vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
  let observing = true;
  try {
    const marker = Symbol("pending");
    const capture = (settlement: Settlement) => {
      if (!observing) return { settlement, snapshot: undefined };
      // Start the snapshot at settlement, before advancing the rest of the
      // window or releasing held providers. A slow RPC snapshot cannot lose
      // the race to the observation marker or obscure the original outcome.
      let facts: unknown;
      try {
        facts = snapshot();
      } catch (error) {
        return { settlement, snapshot: { snapshotFailure: rejectedSettlement(error) } };
      }
      return {
        settlement,
        snapshot: Promise.resolve(facts).then(
          (state) => ({ state }),
          (error) => ({ snapshotFailure: rejectedSettlement(error) }),
        ),
      };
    };
    const observed = Promise.race([
      Promise.resolve(promise).then(
        (value) => capture({
          status: "fulfilled",
          value: value instanceof Response ? { status: value.status } : value,
        }),
        (reason) => capture(rejectedSettlement(reason)),
      ),
      new Promise<typeof marker>((resolve) => {
        setTimeout(() => { observing = false; resolve(marker); }, 20);
      }),
    ]);
    await vi.advanceTimersByTimeAsync(20);
    const outcome = await observed;
    return outcome === marker
      ? { status: "unsettled" }
      : { ...outcome.settlement, ...await outcome.snapshot };
  } finally {
    observing = false;
    vi.useRealTimers();
  }
}

export async function expectRpcFailure(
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
