// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { afterEach, expect, it, vi } from "vitest";
import { fixedBaseV2Capabilities, type AppProtocolCapability } from "../src/app-protocol";
import { MEDIA_REPLAY_READ_IDLE_MS } from "../src/limits";
import { enrollGateway, qualifyMediaGateway } from "./helpers";
import { setPaidCloudPlan } from "./cloud-grant-fixture";

afterEach(() => vi.restoreAllMocks());

it.each(["ready", "committed"] as const)("expires stalled %s upload replays and preserves idempotency", async (state) => {
  const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
  await setPaidCloudPlan(gateway.stub);
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Replay" });
  const deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const profile = await gateway.stub.putCapabilityProfile({
    ...gateway.access, deviceId, deviceGeneration: device.deviceGeneration,
    expectedRevision: 0, capabilities: ["private_media"],
  });
  const admission = {
    ...gateway.access, deviceId, deviceGeneration: device.deviceGeneration,
    capabilityRevision: profile.capabilityRevision,
    acceptedCapabilities: [...fixedBaseV2Capabilities, "private_media"] satisfies AppProtocolCapability[],
  };
  const media = {
    mediaActionId: crypto.randomUUID(), clientMessageId: crypto.randomUUID(),
    channelId: channel.channelId, mediaKind: "document" as const,
    mime: "text/plain", filename: "replay.txt", size: 2,
    declaredSha256: "a12871fee210fb8619291eaea194581cbd2531e4b23759d225f6806923f63222",
  };
  const bytes = () => new ReadableStream<Uint8Array>({
    start(controller) { controller.enqueue(Uint8Array.of(1, 2)); controller.close(); },
  });
  const first = await gateway.stub.uploadAppMedia({ ...admission, media, body: bytes() });
  if (state === "committed") {
    await gateway.stub.submitUserMedia({ ...admission, action: {
      type: "send_media", channelId: media.channelId, clientMessageId: media.clientMessageId,
      mediaActionId: media.mediaActionId, mediaId: first.status.mediaId!,
      mediaKind: "document", caption: "",
    } });
  }
  const before = await gateway.stub.getMediaActionStatus({ ...admission, mediaActionId: media.mediaActionId });
  await runInDurableObject(gateway.stub, async (instance) => {
    // Accelerate only the real replay idle deadline, preserving native RPC and
    // crypto scheduling. A bounded observation also cleans up the buggy reader.
    const nativeTimeout = globalThis.setTimeout;
    vi.spyOn(globalThis, "setTimeout").mockImplementation((callback, delay, ...args) =>
      nativeTimeout(callback, delay === MEDIA_REPLAY_READ_IDLE_MS ? 5 : delay, ...args));
    let controller!: ReadableStreamDefaultController<Uint8Array>;
    let readStarted!: () => void;
    let cancelStarted!: () => void;
    const reading = new Promise<void>((resolve) => { readStarted = resolve; });
    const cancelling = new Promise<boolean>((resolve) => { cancelStarted = () => resolve(true); });
    const cancel = vi.fn(cancelStarted);
    const source = new ReadableStream<Uint8Array>({
      start(value) { controller = value; controller.enqueue(Uint8Array.of(1)); },
      pull() { readStarted(); }, cancel,
    });
    const pending = instance.uploadAppMedia({ ...admission, media, body: source });
    const outcome = Promise.allSettled([pending]);
    let observation: ReturnType<typeof setTimeout> | undefined;
    try {
      await Promise.race([reading, pending]);
      const stopped = await Promise.race([cancelling, new Promise<boolean>((resolve) => {
        observation = nativeTimeout(() => resolve(false), 1_000);
      })]);
      expect(stopped).toBe(true);
      expect(cancel).toHaveBeenCalledOnce();
      expect(await outcome).toEqual([{ status: "rejected", reason: new Error("media_body_read_timeout") }]);
    } finally {
      clearTimeout(observation);
      if (!cancel.mock.calls.length) controller.close();
      await outcome;
      vi.restoreAllMocks();
    }
  });
  expect(await gateway.stub.getMediaActionStatus({ ...admission, mediaActionId: media.mediaActionId })).toEqual(before);
  const replay = await gateway.stub.uploadAppMedia({ ...admission, media, body: bytes() });
  expect(replay).toEqual({ first: false, status: before });
  const wrong = new ReadableStream<Uint8Array>({
    start(controller) { controller.enqueue(Uint8Array.of(1, 3)); controller.close(); },
  });
  await runInDurableObject(gateway.stub, async (instance) => {
    await expect(instance.uploadAppMedia({ ...admission, media, body: wrong })).rejects.toThrow("media_action_conflict");
  });
});
